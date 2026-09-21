# raku-pm — 一个教学用 Raku 包管理器

[English](README.en.md) | 简体中文

仿照 Raku 官方包管理器 [zef](https://github.com/ugexe/zef) 的分层可插拔架构，
用约 3700 行 Raku（19 个模块 + 1 个 CLI，不含空行与注释）实现了一个最小可用
（MVP）的包管理器，用于理解包管理器的核心原理。

> 仓库地址：<https://gitee.com/skyter10086/raku-pm>

## 安装本项目

raku-pm 自己也是个标准的 Raku 发行版，根目录带 `META6.json`，所以能被 zef 安装：

```bash
git clone https://gitee.com/skyter10086/raku-pm.git
cd raku-pm
zef install .          # 先 --dry 干跑也行
```

装完会多出一个 `raku-pm` 命令（Windows 下 zef 生成 `raku-pm.exe`，在 `site/bin` 里）：

```bash
raku-pm                            # 无参数：打印帮助，退出码 0
raku-pm help                       # 同上（推荐）
raku-pm install Web::App           # 按模块名装（从本地仓库）
RAKUPM_REPO=repo raku-pm install Web::App   # 显式指定仓库根
raku-pm install https://github.com/raku-community-modules/File-Temp.git
                                   # 从 git 仓库装（含依赖，与仓库安装同流程）
zef uninstall RakuPM               # 卸载
```

> **小坑**：`raku-pm --help` 在 PowerShell 下会被 zef wrapper 拦截成"Usage: ..."的默认提示（wrapper 用 `*%` 命名参数吃掉了 `--help`），所以推荐用 `raku-pm help` 或直接 `raku-pm` 看完整帮助。

### 推荐：直接跑源码，不用 zef 装

```bash
raku bin/raku-pm.raku list
```

**这条路实际上比 `zef install .` 更稳**，建议在下面这些情况优先用它：

- 机器上装了多个 raku（rakubrew / rakubrew 之类管多版本的）
- 装完包但运行时报 `Missing or wrong version of dependency ...`

原因是：直接跑源码时，预编译写在项目本地的 `lib/.precomp`，用的就是**当前这个 raku**，
天然自洽；而 `zef install` 会把包装进 site/，预编译由 zef 当时用的那个 raku 来编 ——
如果 zef 和运行时不是同一个 raku（多版本环境下很常见），指纹就对不上。

想要 `raku-pm` 这个命令，自己写个 wrapper 即可，不必惊动 zef：

```bash
cat > ~/.local/bin/raku-pm <<'EOF'
#!/usr/bin/env bash
exec raku "$HOME/raku-pm/bin/raku-pm.raku" "$@"
EOF
chmod +x ~/.local/bin/raku-pm
```

（把 `$HOME/raku-pm` 换成你实际 clone 的路径。）

两个环境变量控制路径，不设就用默认值：

| 变量 | 作用 | 默认值 |
| --- | --- | --- |
| `RAKUPM_REPO` | 本地仓库根（扫描其下 `META6.json`） | 当前目录 `.` |
| `RAKUPM_TARGET` | 安装目标根（store / site / git-cache / 锁文件） | `~/.raku-pm` |

### 从 git URL 安装

raku-pm 可以直接从 git 仓库装一个发行版，**并且会递归解析它的依赖**，
走的是与仓库安装完全相同的一套流程。

```bash
raku-pm install https://github.com/raku-community-modules/File-Temp.git
```

输出：
```
==> 克隆到本地缓存：.../git-cache/github.com/raku-community-modules/File-Temp.git
将安装 2 个发行版（自底向上，依赖优先）：
  · File::Directory::Tree:ver<0.2>:auth<zef:raku-community-modules>
  · File::Temp:ver<0.0.0-ad3445e>:auth<git:github.com>   ← git: https://github.com/...
==> 下载源码包 [zef]：https://360.zef.pm/F/IL/FILE_DIRECTORY_TREE/8f155b8a....tar.gz
==> 存入存储：File::Directory::Tree 0.2 (24be1140)
==> 已激活 File::Directory::Tree 0.2
==> 存入存储：File::Temp 0.0.0-ad3445e (be25c423)
==> 已激活 File::Temp 0.0.0-ad3445e
```

两条安装路径的差异只有一处：**目标包的源码从哪来**。

| | 仓库安装 | git 安装 |
| --- | --- | --- |
| 目标包从哪找 | 各生态索引 | `git clone` 出来的目录 |
| 依赖从哪找 | 各生态索引 | 各生态索引（同一套 Resolver） |
| 依赖解析 | 递归 + 拓扑排序 | **完全相同** |
| 逐包动作 | 构建 → 入 store → 跑测试 → 激活 | **完全相同** |
| 写锁 | 整条链 | 整条链 |

实现上就是这么对齐的：`Client` 把「逐包落地」抽成了 `!install-chain`，
接受一个 `%source-override`（键 `"<name>\0<version>"`）来指明
「这个包的源码目录不在仓库里，用我给的这份」。git 模式只是往里塞了
clone 目录这一项。

三个细节：

- **依赖是一组根，不是一个根**。所以给 `Resolver` 加了 `resolve-all(@specs)`：
  整批共享同一份已选表，因此同一模块只装一份、跨依赖的版本冲突能被检出
  （A 要 `Foo>=2` 而 B 要 `Foo<2` 会报冲突）；逐个调 `resolve` 再拼起来做不到这点。
- **目标包自己提供的模块不算外部依赖**。有些包的 META6 会把自己提供的模块
  也写进 `depends`；反过来，若依赖树里冒出另一个提供同名模块的发行版，
  以 git 上这份为准（用户明确指定了要装它）。
- **目标包必然排最后**——它依赖前面那些，它自己又不在任何仓库里，Resolver 看不见它。

要点：

- 仓库会被 `git clone --depth 1` 到 `$RAKUPM_TARGET/git-cache/<host>/<repo>.git/`，**下次装同一仓库走 `git pull --ff-only`**，不重新下载。
- 版本号固定用 `0.0.0-<git-sha7>`，auth 用 `git:<host>`——因为我们不解析 git tag 当版本，纯粹拿 HEAD。
- 解析 `META6.json`（Raku 标准格式）；0.37.0 起只认 `META6.json`，不再回退我们自己的简化版 `META.json`（store 内部仍保留 `META.json` 作反向还原用）。
- 依赖同样受 `--dry` / `--no-test` / `--locked` / `--no-native-check` 控制，锁文件记录整条链。
- 仓库必须带 `META6.json` 才认；缺这个文件会报错。
- **`depends` 里写裸 git URL 也认**（zef 同款非标准写法）。Draku 的 META6.json 就依赖
  `git://github.com/jkramer/p6-Text-Wrap.git` —— URL 本身就是依赖，不能当模块名去仓库解析。
  raku-pm 会把这类串收进 `git-deps`，在轮到声明它的包之前先 `clone` 下来、
  当普通发行版走完整安装链（`git://` / `git@…` / `https://…/xxx.git` 都认）。
  ※ clone 时 `git://` 会自动升级成 `https://`：GitHub 已于 2022-01 关闭 git 协议
  （9418 端口），Draku 这类老写法直接 clone 必失败，升级后语义等价（公开仓库）。

### META6.json 里写了什么

`META6.json` 就是 Raku 世界的"身份证"——zef 靠它知道这个发行版叫什么、有哪些模块、依赖什么。本项目声明了：

- `name/version/auth/api` → 组成 Identity `RakuPM:ver<0.72.0>:auth<gitee:skyter10086>:api<1>`，这是包管理器的主键
- `provides` → 模块名到文件的映射，zef 安装时据此把 `.rakumod` 放进模块搜索路径
- `depends.runtime` → `JSON::Fast`、`HTTP::Tinyish`（走系统 curl）、`HTTP::Tiny`（纯 Raku 兜底）、`URI`（MD5 指纹由内置的纯 Raku `RakuPM::MD5` 提供，零生态依赖）
- `bin` → `bin/raku-pm.raku`，装完软链（或复制）到 `<target>/bin/raku-pm`，把 `bin/` 加进 `PATH` 就能直接敲 `raku-pm`
- `test-depends` → `Test`，所以 `zef install` 会先跑 `t/` 下的测试，挂了就不装

## 架构总览

```
bin/raku-pm.raku          CLI 入口（解析命令行）
        │
        ▼
RakuPM::Client            编排器（仿 Zef::Client，只负责协调）
        │
        ├── RakuPM::Repositories    仓库【列表】：配置持久化 + 别名 + 环境变量
        │       │                   （repositories.json，决定挂哪几个索引）
        │       ▼
        ├── RakuPM::Resolver       依赖解析器（递归解析 + 冲突检测 + 拓扑排序）
        │       │                  先按「该版本是否真的提供此模块」筛，再择优
        │       │
        │       ├── RakuPM::Repository (role)   仓库抽象（可插拔）
        │       │       │                    └ 混合 Repository::Matching：
        │       │       │                      「关键词↔发行版」匹配的唯一实现处
        │       │       │                      （search/store/installed/install 共用）
        │       │       ├── Repository::Local        本地目录仓库
        │       │       └── Repository::Ecosystem    远程 JSON 生态（zef/rea/cpan…）
        │       │
        │       ├── RakuPM::Version     语义化版本 + 约束匹配
        │       │
        │       └── RakuPM::Spec        安装规格串解析（Foo:ver<1.2.3> / Foo@1.2.3）
        │                               零依赖轻量模块：install 与查询命令共用
        │
        ├── RakuPM::Store           包存储（多版本共存 + 内容指纹）
        │
        ├── RakuPM::Installer       安装器（store → CUR::Installation 的 site/）
        │                           + 事务/世代 + bin wrapper
        │   ├── RakuPM::InstallOptions  安装链的选项载体（把 7+ 个布尔开关收成一个对象）
        │   ├── RakuPM::Ledger          账本（installed.json）的唯一读写入口
        │   ├── RakuPM::Fs              递归删除 / 复制 / 遍历 / 体积（单一实现处）
        │   ├── RakuPM::Installer::Generations      generations/ 目录的格式与生命周期
        │   │                           （id 分配 / before / meta / manifest / current / 裁剪）
        │   └── RakuPM::Installer::ShellTemplates   bin wrapper 的三段平台 shell 模板
        │                                （bash / cmd .bat / PowerShell .ps1，纯字符串函数）
        │
        ├── RakuPM::Prefix          安装前缀的【唯一】出处
        │                           默认前缀 / 前缀解析 / 「是不是默认前缀」/
        │                           promote 默认值。零依赖 —— CLI 要在
        │                           require Client 之前就知道前缀（冷启动）
        │
        ├── RakuPM::Platform        平台差异的【唯一】出处（H9）
        │                           系统判别 / 路径分隔符 / 可执行后缀 / MSYS 路径 /
        │                           强杀进程 / 库搜索路径 / md5 命令与输出格式
        │                           一律在调用时读 $*DISTRO，故测试能用
        │                           `my $*DISTRO = Distro.new(:name('linux'))`
        │                           遮蔽，在任意机器上把三个平台的分支真跑一遍
        │
        ├── RakuPM::NativeLib       系统本地库（:from<native>）探测
        │                           逻辑名 → 各系统文件名 + 搜索路径 + 安装命令
        │                           （平台知识全部委托给 RakuPM::Platform）
        │
        ├── RakuPM::FileLock        跨进程文件锁（flock）：写命令串行化
        │                           可重入、超时报错、进程被杀自动释放
        │
        ├── RakuPM::Cleaner         缓存回收（clean / gc）：判定哪些版本还在被用
        │                           默认只试算，--yes 才真删
        │
        └── RakuPM::Lock            锁文件（精确版本 + 指纹 + native-libs，
                                    保证可复现）

（下面这个不在 Client 树里 —— CLI 直接调用它，与安装目标无关）
RakuPM::Author            生产侧（作者侧）：面向【一个发行版目录】
        └── refresh               以磁盘为准重建 META6.json 的 provides
```

> `RakuPM::Client` 本身再按职责拆成 4 个 role（`SelfManager` / `Tester` / `Git` /
> `Reporter`），通过 `does` 混入同一个类，避免「编排器」膨胀成上千行的上帝类；
> 拆分后对外行为完全不变。

## HTTP 层：双后端（curl 优先 + 纯 Raku 兜底）

网络请求全部走 `RakuPM::HTTP` 门面，后端实现 `RakuPM::HTTP::Backend` 这个 role：

| 后端 | 底层 | 位置 | 说明 |
|---|---|---|---|
| `tinyish` | HTTP::Tinyish（系统 curl） | 默认第一 | TLS / 代理（含 HTTPS 走代理的 CONNECT）最稳，`timeout` 会变成 curl 的 `--max-time` |
| `httptiny` | HTTP::Tiny（纯 Raku） | 兜底 | 无外部进程；**客户端自身没有可用超时**（它的 `timeout` 选项从未被读取），由本后端在调用侧自己加闸 |

顺序可用 `RAKUPM_HTTP_BACKEND`（逗号串）覆盖，也可以
`RakuPM::HTTP.register-backend('myclient', MyClient)` 注册自己的实现。
**某个后端加载不了会自动回落到下一个** —— 源码直跑而机器上没装 HTTP::Tinyish 时靠这条兜住。

写新后端时两个已经踩过的坑，务必避开：

- **请求头要传给 `.get()`，不能塞进 `.new()`**。两个客户端的构造选项都叫
  `default-headers`，`.new(headers => …)` 会被静默丢弃 —— 曾经因此 `If-None-Match`
  从未真正发出，索引的 ETag / 304 增量更新（TTL 过期后的条件 GET）完全空转，
  每次都全量重下 10~18MB。
- **超时选项名**：Tinyish 是 `timeout`（不是 `max-time`）。写错等于没设超时，
  链路一停流就无限挂（Windows 与 WSL 表现一致，与平台无关）。
- **HTTP::Tiny 没有超时，得自己加闸**：`HTTPTiny` 把每个请求丢进线程、轮询等待，
  超过 `max-time` 就抛错让门面重试 / 回落。被放弃的那个线程杀不掉（卡在 socket
  读上，Raku 没有线程取消），会挂到进程退出 —— 实测不影响进程正常退出，但写测试
  时要注意：留一个永不响应的连接会让**测试进程**在退出时挂住，所以相关用例用的是
  「响应很慢」而不是「永不响应」的假服务器。

## 安装流程（五阶段）

```
解析 resolve → 抓取 fetch → 构建 build → 入存储 store → 测试 test → 激活 install → 写锁 lock
```

1. **resolve**：在各仓库里查找能提供目标模块的发行版，按约束挑最高版本，
   递归展开依赖成一棵树，再做拓扑排序得到「依赖优先」的自底向上顺序。
2. **fetch**：本地仓库直接指向目录；生态仓库按索引里的 `path` 拼 URL，
   用 HTTP 下载 tar 包并解压到 `cache/dist/<发行版>/<版本>/`。
3. **build**：包里有 `Build.pm`（约定 `class Build` 的 `build` 方法）或 META6
   写了 `"builder"` 字段（如 `Distribution::Builder::MakeFromJSON`）时，
   在发行版根目录起 raku 子进程执行构建，返回真才算成功；`build-depends`
   （builder 类通常是生态里的独立包）会在构建前自动解析安装；
   `--no-build` 可整段跳过。native 包常用这一步编译 C 源生成
   `resources/libraries/*.so`。
4. **store**：源码目录入库（内容指纹 MD5），一次下载可反复部署。
   Build 生成的资源此刻随包复制进 store，装完后 `%?RESOURCES` 才取得到。
5. **test**：在源码目录上跑 `t/*.t` 与 `t/*.rakutest`（`-I lib -I inst#<target>/site`，
   依赖此时已装进 CUR::Installation）。任一用例失败即中止安装，`--no-test` 可跳过。
6. **install**：交给 `CompUnit::Repository::Installation` 装进 `target/site/`。
   它默认 `:precompile`，预编译由 Rakudo 自己管 —— 早期那套「跑 `raku -M<mod>`
   把模块预编译进平铺 lib/」的做法已删除（既慢又缺版本元数据）。
7. **lock**：写入精确版本 + 指纹。
8. **世代（原子安装）**：上面第 3~7 步整体包在一个**事务**里 —— 任何一个包失败，
   target 会被恢复成本次操作前的样子；全部成功才落一个**世代**，可随时
   `raku-pm rollback` 退回。详见下面《原子安装与世代回滚》。

**git 安装走同一条流水线**，只是第 1、2 步的「目标包」换成 git clone 出来的目录：
`resolve` 时用 `META6.json` 里的 `depends` 当**一组根**递归解析（见下节），
`fetch` 时目标包跳过下载、直接用 clone 目录，其余步骤逐字相同。

## 原子安装与世代回滚

一次 `install` 要么**完全生效**、要么**完全不生效**，不留「装了一半」的坏状态：

```
raku-pm install A          # A 依赖 B → 顺序 [B, A]
  B 装进 CUR ✓
  A 测试失败 ✗
  → 回滚：把 B 也摘掉，target 回到执行前
```

```bash
raku-pm generations     # 列出所有世代
raku-pm rollback        # 退回上一世代
raku-pm rollback 000003 # 退回指定世代
```

**为什么世代这么便宜**：`CompUnit::Repository::Installation` 天然支持多版本并存，
装新版本不会抹掉旧版本。所以「回滚」= 把本次装进去的版本从 CUR 摘掉 + 把
账本 `installed.json` 恢复成事务前那份，旧版本本来就还在 CUR 里 —— 世代因此
只是一份几 KB 的 JSON，**不需要复制几百 MB 的 `site/`**。

布局：

```
target/
├── site/                    当前生效的 CUR::Installation
├── installed.json           当前账本（世代的 manifest 就是它的快照）
└── generations/
    ├── current              当前世代 id
    ├── 000001/
    │   ├── before.json      事务前的账本快照（回滚的真值来源）
    │   ├── manifest.json    提交后的账本（= 这个世代长什么样）
    │   └── meta.json        时间、本次装了什么
    └── 000002/…
```

保留最近 10 个世代，当前世代永不裁剪。

**边界（诚实声明）**：

- `build` / `test` 发生在源码目录，不碰 target，本来就是原子的；事务保护的是
  「激活进 target CUR + 写账本 + 放 bin」这一段。
- 回滚到某个世代时，若对应版本的源码已被 `raku-pm clean` 从 store 清掉，
  会警告并跳过（装不回来）。所以别在需要回滚前激进 gc。
- 同版本 `--force` 重装被回滚时，CUR 里那份会被摘掉，此时若 store 里还有该
  版本会自动装回，不会出现「账本说装了、实际加载不到」。

## 反向依赖与依赖回收

依赖声明写的是**模块名**（`"depends": { "Foo::Bar" => "1.0" }`），而账本记的是
**发行版名**，两者靠 `provides` 打通，于是得到一张依赖图；反向依赖就是它的反向边。

```bash
raku-pm rdepends Foo          # 反查谁依赖了 Foo（也可写它提供的模块名）
raku-pm uninstall Foo         # 还有包依赖它时【拒绝】卸载
raku-pm uninstall Foo --recursive   # 把依赖它的包也一并卸掉
raku-pm uninstall Foo --force       # 强卸（会留下坏掉的依赖，自己负责）
raku-pm autoremove            # 回收不再被依赖的包
raku-pm autoremove --dry      # 只看不动
```

`uninstall` 之后会顺带提示「以下包不再被任何已装包依赖」，例如卸掉 `Top` 之后：

```
以下 1 个包不再被任何已装包依赖（当初是作为依赖装进来的）：
  · Mid 1.0
  raku-pm autoremove        可以把它们一起清掉
```

**为什么不会乱删**：账本给每个包记了 `reason` ——

| reason | 含义 | 会被 autoremove 回收吗 |
|---|---|---|
| `explicit` | 用户点名装的（`@order` 里最后一个，即本次目标包） | **永远不回收** |
| `dependency` | 作为依赖被拉进来的 | 没人再依赖它时回收 |

老账本没有 `reason` 字段时按 `explicit` 处理——**宁可不回收，也不能把用户自己装的东西
悄悄删掉**。这是 apt 的 auto/manual 标记同款用意：没有这个区分，「自动回收」就变成「乱删」。

`autoremove` 会循环到收敛：卸掉 `Mid` 可能让只被 `Mid` 依赖的 `Leaf` 变成新孤儿，
一并處理。

## 校验：内容完整性 + 安装一致性

```bash
raku-pm verify              # 两段都跑
raku-pm verify --content    # 只看内容完整性（旧行为）
raku-pm verify --fix        # 顺便修能修的
```

**① 内容完整性** —— store 里的源码有没有被改动（覆盖 `versions[]` 全部版本，
不是只查激活版本）。

**② 安装一致性** —— 账本 / CUR / store / resources 四者对不对得上。这一段是后来
加的：只做 ① 会给人虚假安全感——GDBM 那次 CUR 已经半残（`site/dist/<id>` 丢了），
而 store 副本完好无损，① 照样报「全部正常」。

| 问题 | 含义 | 能自动修吗 |
|---|---|---|
| 账本有、CUR 没有 | dist 条目损坏那类半截状态 | 否，需重装 |
| 账本有、store 没有 | 回滚/重装装不回来 | 否，需重装 |
| CUR 有、账本没记 | 影响 `installed` / 依赖回收 / 世代回滚 | ✅ 补记账本 |
| 声明过的资源文件没了 | 构建产物被删 | 否，需重装 |
| **构建后资源仍没生成** | 构建没跑成功（0.44.0 起可查） | 否，需重装 |
| **声明了 builder 却没有构建痕迹** | 旧版 raku-pm 装的，无从确认 | 否，需重装 |
| **用 `--no-build` 装进去的** | 主动跳过了构建，但包声明了 builder | 否，需重装 |
| **构建失败却仍被入库** | 不应发生 | 否，需重装 |

### 构建痕迹：`build.json` 旁车（0.44.0 起）

store 每个条目多一个 `build.json`，记下构建阶段到底发生了什么：`mode`
（`built` / `skipped-no-build` / `not-needed` / `not-recorded`）、成功与否、
用的哪个 raku（编译器发行版号，便于排查预编译/ABI 不一致）、以及
**声明过却没生成的那些资源**。

它补的正是下面这条原本的诚实边界：只声明磁盘上真实存在的资源是 `Store` 的必然
取舍（声明了却找不到会让 `CUR::Installation` 装不上），于是「构建没跑成功 →
资源没生成」在 store 的 `META6.json` 里被**静默剔除**，事后看那份元数据干干净净，
查无可查。`build.json` 把「被剔掉的是哪些」原样记下来，`verify` 才第一次能报出来。

它刻意**不计入内容指纹**（`!fingerprint` 里与 `.digest` 同级跳过）：它是「条目
怎么产出的」的记录，不是发行版内容；带时间戳，计入指纹会让每次重算都漂移、
误报「内容已被修改」。

仍然查不出来的一类：**资源压根没在任何 META6 里声明过**（上游打包就没声明）——
那种情况连「该有什么」都不知道，不假装能查。

## 仓库：可配置的数组

Raku 世界不止一个生态索引，而且**收录范围差别很大**（2026-09 实测）：

| 别名 | 索引 URL | 记录数 | 唯一发行版 | 特点 |
|---|---|---:|---:|---|
| `zef` | <https://360.zef.pm> | 7971 | 1617 | 当前版本，官方生态 |
| `rea` | `…/Raku/REA/main/META.json` | 15054 | 2538 | 生态存档，**含历史版本与已下架包** |
| `cpan` | `…/Perl6-ecosystems/master/cpan1.json` | 1916 | — | CPAN 上的 Perl6 模块 |
| `p6c` | `…/Perl6-ecosystems/master/p6c1.json` | — | — | 旧生态存档 |

**有 922 个发行版只在 REA 里有、zef 索引里没有**，所以单个索引装不全所有包——
仓库必须是数组。

配置来源优先级（高 → 低）：

1. `$RAKUPM_TARGET/repositories.json`（`repos add/remove` 维护，持久化）
2. `RAKUPM_ECOSYSTEM` 环境变量，支持逗号/分号分隔多个，每项可以是 URL 或上表别名
3. 默认：`zef` 索引 + 本地 `$RAKUPM_REPO` 目录

**一个容易踩的坑**：`RAKUPM_REPO` 是**调用级**设置（相当于"这次在哪个目录找本地包"），
即使配置文件里已经存了 `local` 的路径，命令行显式指定时也会覆盖它。而
`RAKUPM_ECOSYSTEM` 是**持久配置**的兜底，只有配置文件不存在时才生效。
（否则 `RAKUPM_REPO=./vendor raku-pm install Foo` 会静默用回上次存下的路径，
表现为"明明把包放进去了却找不到"。）

```bash
raku -Ilib bin/raku-pm.raku repos                 # 列出已配置的仓库
raku -Ilib bin/raku-pm.raku repos add rea          # 加生态存档（别名）
raku -Ilib bin/raku-pm.raku repos add https://example.com/eco.json   # 或完整 URL
raku -Ilib bin/raku-pm.raku repos remove rea

# 也可以不落盘，临时指定多个索引
RAKUPM_ECOSYSTEM='https://360.zef.pm,rea' raku -Ilib bin/raku-pm.raku install ADT
```

### 本地目录仓库（不需要任何索引文件）

一个目录下挂多个「发行版子目录」，每个子目录里放 `META6.json` + `lib/` 即被收录：

```
~/my-dists/
├── HTTP-Client/{META6.json, lib/...}
└── Web-App/{META6.json, lib/...}
```

```bash
# 给的是目录 → 自动识别为本地仓库（名字默认取目录名，可用 --name= 指定，存绝对路径）
raku -Ilib bin/raku-pm.raku repos add ~/my-dists
# 往里填内容：取源码（只下载不安装），或自己把包目录放/软链进去
raku -Ilib bin/raku-pm.raku fetch HTTP::Client --to=~/my-dists
raku -Ilib bin/raku-pm.raku repos remove ~/my-dists      # 按目录/名字都能删
```

之后 `install` / `search` / 依赖解析都会认这个仓库里的包。

两点要分清：
- 本地仓库是**源码来源**，不是已安装的包 —— 已装的在 `$RAKUPM_TARGET/site/`；
- 单个正在开发的包**不必**建仓库，直接 `raku-pm install ./my-pkg` 即可（会自动装依赖）。
  建仓库的价值在于「多个本地包 + 按名安装 + 依赖能被自动解析」。

### 安装前缀

`--target=<路径>` 指定**安装前缀**（一个前缀 = 一份独立的包环境），优先于环境变量
`RAKUPM_TARGET`，默认 `~/.raku-pm`。写在命令**前或后**都行，两种位置等价：

```bash
raku -Ilib bin/raku-pm.raku install Foo --target=./vendor
raku -Ilib bin/raku-pm.raku --target=./vendor install Foo    # 等价
```

路径里的前导 `~` 会被展开：`--target=~/myenv` 是**家目录**下的 `myenv`，
不是当前目录下一个叫 `~` 的目录。（Rakudo 自己不展开 `IO::Path` 里的 `~`，
这一步是 raku-pm 补上的。）

**前缀自洽**：`<前缀>/bin/` 里的 wrapper 会把前缀显式传给 CLI —— 敲哪个前缀的
wrapper 就在哪个前缀里干活，跟 venv 的 `<venv>/bin/python` 是同一个语义。
所以「用哪个环境」= 「用哪个 wrapper」/「PATH 里哪个 bin 排在前面」。

**要不要写全局 `site/bin`**：装完默认会把 wrapper 也复制进
`<rakudo>/share/perl6/site/bin`（zef 用的那个目录、天然在 PATH 上），这样装完命令
立刻能用。但这个默认**只对默认前缀生效**；自定义前缀不写 —— 全局 `site/bin` 是整机
共享的，局部安装写进去会污染全局环境，多个前缀之间还会互相覆盖：

| 前缀 | 默认行为 | 想改用 |
|------|----------|--------|
| 默认 `~/.raku-pm` | 写全局 `site/bin`（zef 同款：装完即用） | `--no-promote-bin` |
| 自定义 `<路径>` | 不写（只动前缀内部） | `--promote-bin` |

自定义前缀下装完会明确提示该配什么。要让它生效就是两行：

```bash
export RAKULIB="inst#<前缀>/site"     # 模块搜索路径（inst# 前缀不能省）
export PATH="<前缀>/bin:$PATH"        # 命令搜索路径（放最前）
```

`raku-pm env` 会按当前前缀直接把这两行打印出来。

**为什么 bin 要放 PATH 最前**：跨目录是「PATH 顺序」说了算，只有**同一个目录内部**
才轮到 PATHEXT 比扩展名。所以把 `<前缀>/bin` 放最前就能赢过 zef 目录里的
`<命令名>.exe` —— 不必去改别人的文件。

#### 推荐做法：完全不写前缀外的文件（PATH 模式）

上面的默认行为是往全局 `site/bin` 写一份副本（zef 同款）。如果你更希望
「raku-pm 只在它自己那个目录里留下东西」，把**默认前缀**也切到 PATH 模式：

```bash
# ① 先把前缀自己的 bin 放到 PATH 最前（写进 shell 配置里长期生效）
export RAKULIB="inst#$HOME/.raku-pm/site"
export PATH="$HOME/.raku-pm/bin:$PATH"      # ← 顺序关键，必须在 rakudo site/bin 之前

# ② 以后升级/安装都不再往全局 site/bin 写（self-upgrade 也认这个旗标）
raku-pm self-upgrade --no-promote-bin

# ③ 可选：清掉此前写进全局 site/bin 的那三份副本
#    位置：<rakudo>/share/perl6/site/bin/ 下的 raku-pm、raku-pm.bat、raku-pm.ps1
#    先确认 ① 已生效（`raku-pm env` 列出的 [0] 指向 <前缀>/bin）再删，否则会没有入口。
```

三个好处：① 前缀外不留任何文件，升级或重装 rakudo 都带不走它；
② 不必改动别的包管理器留下的文件（0.48.0 的「入口体检」改名只是补救手段）；
③ 撤销只要改 PATH，不留残渣。代价是自己配一次上面那两行 —— `raku-pm env`
会按当前前缀直接把这两行打印出来。

**多版本 / 多项目共存**：一份前缀就是一份独立环境，互不干扰：

```bash
raku-pm --target=./projA/.raku-env install Foo    # A 项目自己的环境
raku-pm --target=./projB/.raku-env install Foo    # B 项目的，版本可以不同
```

自定义前缀默认就是 PATH 模式（不写全局 site/bin），且 `<前缀>/bin/` 里的 wrapper
会把前缀显式传给 CLI —— 敲哪个前缀的 wrapper 就在哪个前缀里干活。

#### ⚠ 全局 `RAKULIB` 对「开发 raku-pm 本身」是个陷阱

上面建议把 `RAKULIB` 写进 shell 配置 —— 对**用**包是对的（裸 `raku` 也能 `use Foo`）。
但请注意它的副作用：**裸 `raku` 从此也会加载 `<前缀>/site` 里那份 RakuPM 自己**。
如果那份是旧的，你在仓库里跑测试或脚本时就会「以为测的是工作树、其实测的是旧版」——
症状是**旧版的 bug 被当成当前代码的失败报出来**，方向完全跑偏
（0.49.3 就是因为这个查了半天；`t/` 与 `xt/` 里没写 `use lib` 的文件会这样）。

自保三条：

- 跑测试只用 `raku tools/run-suite.raku`：它给每个测试传 `-I<工作树>/lib`，
  并在跑之前**自检**链首确实是工作树，不是就**直接中止**（不产生假绿）；
- 单独跑某个文件用 `raku -Ilib t/<x>.t`（`-I` 永远排在 `RAKULIB` 之前）；
- 想知道「此刻裸 `raku` 会用哪一份」：`raku-pm which RakuPM::Version`
  （链上多份时会把被遮蔽的都列出来）；
- raku-pm **自己启动也会自检**：加载链上出现多个不同版本的 RakuPM 时，会在
  stderr 打印 `⚠ 加载链上检测到多个 RakuPM 版本`，提示实际加载的未必是以为的那份
  （0.54.1 起；纯警告、零代价，不影响加载行为）。

清掉前缀里那些过期的 RakuPM（**用命令、别手删**）：

```bash
raku-pm installed RakuPM              # 看前缀里有哪些版本，* 是不指定版本时 use 拿到的那个
raku-pm self-upgrade                  # 让前缀里有一份当前的（最高版本会被优先选中）
raku-pm uninstall RakuPM --version=0.36.14   # 确定不要的旧版再逐个摘掉
```

输出示例：

```
已配置的仓库（共 3 个，按优先级从上到下）：
  [0] zef  远程索引  https://360.zef.pm
  [1] rea  远程索引  https://raw.githubusercontent.com/Raku/REA/main/META.json
  [2] local  本地目录  .
```

**多索引如何协同**：解析时把各索引的候选版本**合并**，再挑满足约束的最高版本，
所以后加的 rea / cpan 不会覆盖 zef 的新版本。`repos add` 会把新仓库插到最后一个
远程索引之后（`local` 之前），保持主索引 zef 在最前。找不到包时报错会直接提示
该加哪个索引：

```
在所有已配置的仓库里都找不到模块 'ADT'。
  已配置的仓库：eco:zef:https://360.zef.pm, local:.
  提示：
    · 用 `raku-pm repos list` 看当前挂了哪些仓库；
    · 用 `raku-pm repos add rea` 加上 Raku 生态存档（收录更全，含历史版本）；
```

**某个索引拉不动时怎么办**（0.49.5 起统一为「降级 + 告警」，不再整条命令失败）：
解析器会把每个仓库都问一遍，所以只要有一个索引不可达，**以前就会让整条命令崩** ——
哪怕答案本来就在可达的仓库里（比如本地目录仓库）。现在分两种情形处理，都不阻断：

| 情形 | 行为 |
|------|------|
| 拉取失败，但本地有旧缓存 | 用旧缓存继续，提示「可能已过期，跑 `raku-pm repos update` 可强制刷新」 |
| 拉取失败，且从未缓存过 | 本次把它当**空索引**继续，提示「结果可能不完整」 |

两种情形都会打印一行 `⚠`，点明是哪个索引、哪个 URL。所以如果你看到
「找不到模块」**紧挨着**几行索引 ⚠，那就是「不是没有，是我这次看不到」——
配好网络/代理后重试，或 `raku-pm repos remove` 掉用不到的索引。
**它不会静默降级**：宁可多打一行警告，也不让你以为「真的没有这个包」。
（国内网络常见：`raw.githubusercontent.com` 上的 `cpan` / `rea` 连不上，
主索引 `360.zef.pm` 正常 —— 这时仍能正常安装 zef 索引里的包。）

### 各索引的字段差异

索引记录大体同构（name / version / provides / depends），但两处关键差异要处理：

- **tar 包地址**：`360.zef.pm` 给的是相对 `path`（要拼主机），REA 与 cpan 给的是
  绝对 `source-url`。代码里 `!tarball-url` 优先用 `source-url`。
- **auth 字段**：REA 有些记录顶层没有 `auth`，身份写在 `dist` 串里
  （`ADT:ver<0.5>:auth<github:timo>`）。代码里 `!auth-of` 会回退去解析 `dist`。

另外**索引缓存与解压目录都按仓库名隔离**：`rea` 和 `cpan` 两个索引都挂在
`raw.githubusercontent.com` 上（按 host 命名缓存会互相覆盖），
而同一个发行版+版本也可能同时存在于多个索引（按仓库隔离解压结果）。

## 挑版本的三个坑

解析器（Resolver）在真实生态数据上踩过三个坑，这里的处理方式是本项目最"非玩具"的部分。

### 1. provides 会随版本漂移 —— 必须按版本校验

同一发行版的 `provides` 不是一成不变的。真实案例：

> `DBIish` 0.5.5–0.6.1 曾把 `NativeLibs` 打在自己包里，0.6.2 之后拆分成了
> 独立的 `NativeLibs` 发行版。

于是模块 `NativeLibs` 同时出现在两个发行版的 provides 历史里。如果只按
"这个发行版某版本提供过"去挑最高版本，就会挑中 **DBIish 0.6.8 —— 而它压根不含
NativeLibs**，装完 `DB::SQLite` 却 `use NativeLibs` 失败。

解决办法是给仓库加了 `versions-providing($module, $dist)` 接口：只返回**该版本确实
提供此模块**的版本号。`Repository::Ecosystem` 直接扫索引行（快路径），
role 里还有一份通用兜底（逐个版本物化后检查 provides）。

### 2. 不同发行版的版本号没有可比性

上例中即便两个候选都合法，也不该直接比版本。规则是：

1. **发行版名与模块名一致者优先** —— `NativeLibs` 模块的正主是 `NativeLibs` 发行版；
2. 其次比版本高低（走 semver，**不是字符串 `cmp`** —— `"0.9" > "0.10"` 是错的）；
3. 最后按名字字典序，保证结果稳定可复现。

### 3. `:from<native>` 是系统本地库，而且各系统长得不一样

`DB::SQLite` 依赖 `sqlite3:from<native>`，这是 zef 用来标记**系统本地库**的 phaser
（要的是 libsqlite3，不是 Raku 包）。raku-pm 不打包系统库，处理方式是：

- 解析时把这类依赖从 Raku 依赖表里摘出来，绝不拿它去查仓库；
- 安装时探测本机有没有，**缺任何一个就直接放弃安装**（提示缺哪些、给安装命令；
  `--no-native-check` 可强行跳过，但运行时加载这些库仍会失败）。

**运行时通过 `NativeCall` 直接加载的库也查**（不只 `:from<native>`）。很多包
（典型如 **Duckie** 的 `libduckdb`）是源码里 `is native('duckdb')` 运行时加载的，
META6 里**不写** `:from<native>`，静态依赖检查看不到它，只能等测试阶段加载库失败
才暴露（还附一大段调用栈）。raku-pm 在**取到源码后、跑测试前**扫描 `lib/`/`bin/`
里的 `is native('...')`，把这些库名也纳入缺失检查，缺了同样**直接放弃安装**。
随包打进 `resources/libraries/` 的库由 Rakudo 经 `%?RESOURCES` 解析，不算系统缺失，
不会被误杀。

关键在于**同一个逻辑名在不同系统上是不同的文件**：

| 逻辑名 | Windows | macOS | Linux |
| --- | --- | --- | --- |
| `sqlite3` | `sqlite3.dll` | `libsqlite3.dylib` | `libsqlite3.so` |
| `ssl` | `libssl-3-x64.dll` | `libssl.dylib` | `libssl.so` |
| `libffi` | `libffi-8.dll` | `libffi.dylib` | `libffi.so` |
| `zlib` | `zlib1.dll` | `libz.dylib` | `libz.so` |
| 未知库 `foo` | `foo.dll` | `libfoo.dylib` | `libfoo.so` |

注意 Windows 是**不需要 `lib` 前缀**的那一支，直接照搬 Unix 规则会全军覆没。

**搜索路径**同样分系统：

- Windows：**`<rakudo>/bin`（raku.exe 所在目录，Windows 找 DLL 的第一站）** →
  `System32`/`SysWOW64` → `PATH` 上的目录 → vcpkg 的 `installed/*/bin`

  ⚠ 第一条最容易漏：Windows 的 DLL 搜索顺序里，**可执行文件所在目录**排在 `PATH`
  之前，所以 zef / 各发行版常把配套 DLL 直接放在 `<rakudo>/bin` 下
  （`moar.dll`、`readline.dll`，以及拷进去的 `sqlite3.dll` 之类）。NativeCall 加载
  得到，但只扫 `PATH` 的工具会把它报成「未找到」。raku-pm 已把这一路径放在最前。
- macOS：`DYLD_LIBRARY_PATH` → `/opt/homebrew/lib`（Apple Silicon）→
  `/usr/local/lib`（Intel）→ `/opt/local/lib`（MacPorts）→ `/usr/lib`
- Linux：`LD_LIBRARY_PATH` → `/usr/local/lib`、`/usr/lib` →
  Debian 系的多架构目录（`/usr/lib/x86_64-linux-gnu` 等，现代 Debian 把库全挪这儿了，
  只搜 `/usr/lib` 会漏掉）→ 带版本号的 `.so.N` 用前缀匹配

**安装命令**也分系统，Linux 还细分发行版族（apt / dnf / pacman / apk / zypper 的
包名各不相同，给错命令等于没给）。认不出具体发行版时把各家族命令都列出来，
而不是退化成某一条（更不能退成 Windows 的命令）。

```
$ raku-pm install DB::SQLite
将安装 5 个发行版（自底向上，依赖优先）：
  · BitEnum:ver<0.5>
  · Concurrent::Stack:ver<1.3>
  · NativeLibs:ver<0.0.9>
  · DB:ver<0.5>
  · DB::SQLite:ver<0.7>

本地库依赖检查（Windows，raku-pm 不打包系统库）：
    ✓ sqlite3  已在 D:\raptor\sqlite3.dll
    → 全部就绪。
```

缺失时（以 Linux 为例）会**直接放弃安装**，不再只警告了事（否则要跑到测试 /
加载阶段才炸，还附一大段内部调用栈）：

```
本地库依赖检查（Linux/Unix，raku-pm 不打包系统库）：
    ✗ sqlite3  未找到 —— 本系统需要 libsqlite3.so / libsqlite3.so.0
                  安装：apt install libsqlite3-dev
⚠  Linux/Unix 上缺少 1 个本地库，放弃安装：sqlite3
   请先按上面的命令装好本地库，再重试安装。
   （`raku-pm native <名字>` 可单独查询；如确需跳过本检查可加 --no-native-check，但运行时加载这些库仍会失败）
```

实现在 `RakuPM::NativeLib`，也可以单独查：

```bash
raku-pm native sqlite3                        # 本机有没有
raku-pm native ssl curl --paths               # 一次查多个，--paths 打印搜索路径
raku-pm native --installed                    # 扫锁文件，列出已装发行版声明的本地库
raku-pm native sqlite3 --os=linux --distro=ubuntu   # 不切机器查另一台该装什么
```

最后一条能查别的系统，是因为 `os` / `distro` 可强制指定——这也让三套规则能在
同一台机器上被测试完整覆盖（`t/native-lib.t`）。

### 4. 还有两种「不是 Raku 包」的依赖：外部命令与平台条件依赖

除了 `:from<native>`，生态里还有两种写法，一样不能当 Raku 模块去查仓库：

**`:from<bin>` / `:from<Perl5>`——外部命令或别的语言**

`Doc::TypeGraph` 依赖 `dot:from<bin>`（graphviz 的 `dot`），`Documentable` 依赖
`node:from<bin>`，`POSIX:from<Perl5>` 则是 Perl 5 的模块。raku-pm 的处理与本地库
同构：解析时从 Raku 依赖表里摘出来，安装时在 `PATH` 里查一下，缺了就提示，
**不阻断安装**（Raku 代码照常装好）：

```
外部命令依赖检查（raku-pm 不负责安装系统命令）：
    ✗ dot  未在 PATH 中找到
⚠  缺少 1 个外部命令：dot
   请先用系统包管理器装好（apt / brew / choco …）；Raku 代码照常会装好。
```

**平台条件依赖 `by-distro.name`**

zef 允许把依赖写成「按平台取」：

```json
"depends": [ { "name": { "by-distro.name": { "": "", "mswin32": "Win32::Registry" } } } ]
```

意思是只有 `$*DISTRO.name` 为 `mswin32` 时才需要 `Win32::Registry`，其它平台取
兜底键 `""` —— 也就是空。真实样本是 `File::Which 1.0.4`；不认这个语法时整块 Hash
会被当成模块名（字符串化后形如 `by-distro.name\nmswin32 Win32::Registry`），
于是 Linux / WSL 上装任何依赖它的包都会死在「找不到模块」——
`raku-pm install Digest::SHA1::Native` 就是这么挂的（LibraryMake → File::Which）。

现在的处理：按当前平台取键（优先 `$*DISTRO.name`，其次 `*`，最后 `""` 兜底），
取不到就当**没有这条依赖**。注意方向不能反：平台条件依赖的含义是「别的平台
不用装」，把全部分支都装上会让 Linux 去装 `Win32::Registry`，同样必失败。

**`{"any": [...]}` 多选一**：逐个看，跳过外部命令与本地库，取第一个 Raku 模块。

## 本地目录布局

```
$RAKUPM_TARGET/                   默认 ~/.raku-pm
├── cache/                        生态索引 + 下载的 tar 包与解压目录
│   ├── index-360.zef.pm.json
│   └── dist/<发行版>/<版本>/
├── store/                        「下载下来」的包的家
│   └── <发行版名>/<版本>/          多版本共存
│       ├── META.json             raku-pm 自己的规范化元数据
│       ├── META6.json            Raku 标准元数据（CUR::Installation 只认这个）
│       ├── lib/                  源码
│       ├── resources/            资源（native 包的 .so/.dll 构建产物在这里）
│       ├── build.json            构建痕迹旁车（0.44.0 起；不计入内容指纹）
│       └── .digest               内容指纹（MD5，用于防篡改）
├── site/                         ★ 模块搜索路径：CompUnit::Repository::Installation
│   ├── precomp/                  Rakudo 管的预编译产物
│   └── dist/                     按发行版存的元数据（多版本并存）
├── installed.json                raku-pm 自己的已安装清单
└── raku-pm.lock                  锁文件
```

**为什么分 store 和 site 两层**（仿 cargo 的 `registry/cache` + `src`）：
- `store/` 是**缓存**，一次下载可反复部署，卸载后重装无需再访问仓库；
- `site/` 是**运行环境**，交给 Raku 官方的 `CompUnit::Repository::Installation`
  管理（zef 装包用的就是它），多版本由它按元数据解析。

> 早期版本这里是个平铺的 `lib/*.rakumod` 目录。**那样做是错的**——平铺目录
> 没有任何版本元数据，`use Foo:ver<1.1.0>` 会静默加载实际存在的 2.0.0。
> 详见下一节。

## 版本管理

- **多版本共存**：store 里可同时有 `JSON/1.0.0` 与 `JSON/2.0.0`；装进 `site/`
  后两个版本**都能被 `use` 到**，靠 `:ver<>` 精确选。
- **指定版本**：`install JSON --version=1.0.0`（降级也是这个命令）。
- **升级**：`upgrade JSON` 升到仓库中最高版本；`upgrade` 不带包名 = 升级**所有**
  已装包（同 `zef upgrade` / `apt upgrade` 的惯例）。
- **切到指定版本**：`upgrade JSON --version=1.0.0`。
- **降级的坑（重要）**：Raku 的 `use JSON`（不带版本约束）**永远加载最高版本**，
  这是 Rakudo CUR::Installation 的行为，raku-pm 改不了。所以装一个更旧的版本
  **默认不会让 `use` 切过去**，只会多一份并存 —— 此时命令会明确提示你。
  要让旧版真的生效：`upgrade JSON --version=1.0.0 --only`（先卸掉更高的版本），
  或在代码里写 `use JSON:ver<1.0.0>`。
- **按版本卸载**：`uninstall JSON --version=1.0.0` 只清掉那一个版本，其余保留；
  不给 `--version` 才是整包卸载（所有版本）。
- **无参数不猜**：`uninstall` / `upgrade` 的语义不含「默认对 raku-pm 自己动手」——
  卸载自己请显式写 `uninstall RakuPM`，避免少打一个参数就误删包管理器。
- **管理 raku-pm 自身**：
  - `self-upgrade [--from=<git-url>] [--dry]` —— 升级 raku-pm 自身。
    它**不依赖账本是否已记录**（raku-pm 很可能是 zef 装的、不在我们自己的账本里，
    而 `upgrade` 一上来就按账本查 `installed-version` 会直接 die "尚未安装"），
    也**不依赖是否把 RakuPM 发布到了生态索引**（目前没发布，去仓库找必死）。
    来源优先级：
      1. `--from <url>`：从指定 git 远端拉源码升级（覆盖一切）；
      2. 当前这份来自某个 git 仓库（开发者自装/自跑）→ `git pull` 该仓库 + 本地重装；
      3. 否则从默认上游 <https://gitee.com/skyter10086/raku-pm.git> 拉取升级。
    需要本机已装 Git。`--dry` 只解析、不真正替换。
    升级前会比对版本号：本地已是最新（版本一致**且** git 提交号也一致）就**跳过下载安装**；
    版本号相同但 git 提交号不同（上游被强推 / 改写历史，内容已变）则照常重装。
    `--force` 跳过所有比对、强制重装。
  - `self-remove [--dry]` —— 卸载 raku-pm 自身。比 `uninstall RakuPM` 多清几样东西：
    ① 从 CUR::Installation 摘掉发行版；② 删 `store/RakuPM/`（各版本源码快照，
    往往占大头）；③ 删 `target/bin/` 下的 `raku-pm` / `raku-pm.bat` wrapper；
    ④ 清掉账本与锁文件里的 RakuPM 条目。`--dry` 只报告会删什么、不真删。
  - **注意**：如果 zef 也曾装过 raku-pm，那份不在我们管理范围内 ——
    卸完 `raku-pm` 命令可能仍然存在（会跑 zef 装的那份），要一并清掉请用
    `zef uninstall RakuPM`。
- **版本共存 ≠ 版本冲突**：不指定版本时 `use` 拿到最高的那个；指定 `:ver<>`
  时由 Rakudo 精确匹配。

## 多版本与 `use Foo:ver<1.2.3>`

Raku 支持 `use Module:ver<1.2.3>` 这种写法，但**光有目录里有文件是不够的** ——
Raku 得知道每份文件的版本号才能做匹配。

### 平铺 lib/ 是错的（以及它错得多隐蔽）

如果装包只是把 `*.rakumod` 平铺复制到 `target/lib/`，那这个目录里
**没有任何版本元数据**。Raku 的 `CompUnit::Repository::FileSystem` 只能从文件
路径推出模块名（`lib/Foo/Bar.rakumod` → `Foo::Bar`），推不出版本，于是
`:ver<>` 约束会被无条件满足：

```
lib/ 里实际是 2.0.0
> use MultiVer:ver<1.1.0>
我是 2.0.0          ← 不报错，静默给了错的版本
```

这是最糟的一类失败：**不报错，只是给你错的**。

### 正确做法：CompUnit::Repository::Installation

zef 装包用的就是它（`site` / `home` / `vendor` 都是这种仓库）。它按「发行版」
存元数据，同一模块的多个版本可以并存，`use Foo:ver<1.1.0>` 由 Rakudo 自己解析，
挑不到就明确报错。raku-pm 现在把包装进 `$RAKUPM_TARGET/site/`：

```raku
my $cur  = CompUnit::Repository::Installation.new(prefix => $target.add('site'));
my $dist = Distribution::Path.new($store-dir, :meta-file($store-dir.add('META6.json')));
$cur.install($dist, :force);       # :precompile 默认开，预编译由 Rakudo 管
```

于是：

```
$ raku-pm install Concurrent::Stack --version=1.1
$ raku-pm install Concurrent::Stack            # 再装个 1.3

$ raku-pm installed
    Concurrent::Stack 1.1
  * Concurrent::Stack 1.3
（* = 不指定版本时 use 会拿到的那个）

$ raku -I"inst#$HOME/.raku-pm/site" -e 'use Concurrent::Stack:ver<1.1>; ...'
$ raku -I"inst#$HOME/.raku-pm/site" -e 'use Concurrent::Stack:ver<9.9>; ...'
===SORRY!=== Could not find Concurrent::Stack:ver<9.9> in: ...
```

### 两个关键细节

**1. `inst#` 前缀不能省。** 少写它，Rakudo 会把 `site/` 当成普通文件仓库，
多版本元数据就白存了。让 `raku-pm env` 帮你生成：

```bash
$ raku-pm env
# bash / zsh / Git Bash：
export RAKULIB="inst#C:\Users\...\.raku-pm\site"
# PowerShell：
$env:RAKULIB = "inst#C:\Users\...\.raku-pm\site"
```

**2. store 里要多写一份标准 META6.json。** CUR::Installation 只认它，且它的
`provides` 是「模块名 => 相对路径」，比我们自己的 META.json 多一样东西。
麻烦在于 `RakuPM::Distribution.provides` 只保存了模块名列表 —— 路径在解析生态
索引时就被丢掉了 —— 所以入库时要**扫一遍 `lib/` 把路径反推回来**
（`Foo::Bar` → `lib/Foo/Bar.rakumod`，`.pm6` 也认；注意 `.rakudoc` 是文档不是模块，不计），
并且统一用正斜杠（Windows 的反斜杠会让 `Distribution::Path` 拼错路径）。
provides 里写了但文件不存在的模块会被跳过 —— 写进去只会让安装失败。

> 这一对反向操作现在都归 `RakuPM::Distribution`：
> `provides-with-paths`（模块名 → 路径）与 `scan-provides`（扫 `lib/` → 模块名）。
> 它们原先是 `Store` 的私有实现（且只有单向前者），上移后消费侧（入库写
> META6.json）与将来的生产侧（`refresh` / `check` / `dist`）共用一份实现。


### 与 zef 共存：同名包两个版本怎么办

zef 和 raku-pm 各有各的安装地盘（zef 装进 `~/.raku` 和 rakudo 的 site/，
raku-pm 装进 `$RAKUPM_TARGET/site/`），Raku 的多版本机制让它们**天然并存、
互不覆盖** —— 同一模块的两个版本可以同时存在，用 `:ver<>` 精确挑。

仓库链的顺序（实测）：

```
RAKULIB 里的条目（inst#<target>/site ← raku-pm 的包在这）
  → ~/.raku                （zef home）
  → rakudo 的 site / vendor / core
```

所以只要你 export 了 `RAKULIB`（`raku-pm env` 生成），脚本里：

| 写法 | 加载谁 |
| --- | --- |
| `use Foo;` | **raku-pm 装的那份**（RAKULIB 排最前，链上第一个命中） |
| `use Foo:ver<0.1.0>;` | zef 装的 0.1.0（raku-pm site 没有这个版本，落到下一站） |

不设 `RAKULIB` 则完全看不到 raku-pm 的包，一切照旧走 zef。

排查用 `raku-pm version Foo`：它把两个管理器装的版本一起列出来，
并标出「激活」的是哪份（不指定版本时 `use Foo` 实际加载的那个）。

**更直接的工具：`raku-pm which`（0.48.0）。** 上面那句「链上第一个命中」听着简单，
但你机器上通常**不止两个仓库** —— 实测这台三层都不止：

| 仓库 | 路径 | 发行版数（实测） |
| --- | --- | --- |
| home | `~/.raku` | 69 |
| rakudo 的 site（zef 装的） | `<rakudo>/share/perl6/site` | 113 |
| raku-pm 的 site | `$RAKUPM_TARGET/site` | 12 |

实测**有 24 个发行版存在于多个仓库**（其中 `HTTP::Tiny`、`JSON::Fast`、`MIME::Base64`
连版本都不一样）。同时 `PATH` 上还可能有 home 优先于 site 的效应：不设 RAKULIB 时
`use JSON::Fast` 命中的是 home 的 0.20.1，而不是 site 的 0.19。

所以别靠推算：

```bash
raku-pm which JSON::Fast     # 这个模块实际从哪加载、版本多少；多份全列出
raku-pm which                # 跨仓库冲突总览（哪些包在多个仓库里、各自什么版本）
```

`which` 给【模块名】（如 `JSON::Fast`）而不是发行版名；不带参数时按仓库链序号
列出全部冲突，序号越小越优先。

一个容易混淆的地方：**「包重名」和「命令重名」是两件事**。上面讲的是前者
（同一个模块装在多个仓库）。后者是 `PATH` 上有多份 `raku-pm` 可执行文件 ——
Windows 用 `PATHEXT` 解析，`.EXE` 优先于 `.BAT`，于是 zef 时代留下的
`<rakudo>/site/bin/raku-pm.exe` 会**遮蔽** raku-pm 自己写的 bash/`.bat` wrapper，
表现是「升级成功了，敲 `raku-pm version` 还是旧版」。0.48.0 起安装/升级会做
**入口体检**：算出实际会被执行的那一份，若不是 raku-pm 写的就改名备份为
`<名字>.zef-old`（可逆），并打印说明。`raku-pm env` 也会把候选按**系统实际解析
顺序**列出，并标出哪一份真的会被执行。

**设计说明：为什么不需要单独的「本地包索引」**。三层结构各司其职：

1. `installed.json`（账本）——已装包的本地索引：名字、全部版本、provides、
   指纹、**来源目录**（自装/git 的包会记录从哪来）。依赖解析查它（O(1)），
   `installed` / `version` 展示它；
2. `site/` 本身是 CUR::Installation——Rakudo 用 `short/`+`dist/` 维护
   自增索引，`use` 的解析直接用，不需要任何遍历；
3. `store/`——源码缓存，任何已装包都能取回完整源码（重装不用重新下载）。

「每次遍历目录」既不必要也不够用：遍历只能发现「目录里有什么」，
而依赖解析要的是「已装了什么、版本是否满足」——这正是账本的职责。
另有一个显式的 `local:` 仓库（`RAKUPM_REPO` 指向的目录，布局
`repo/包名/META6.json`）用于「一堆本地包当仓库用」的场景，按需扫描。


## 锁文件

`raku-pm.lock` 记录精确版本 + 内容指纹：

```json
{
  "version": 1,
  "entries": [
    { "name": "JSON", "version": "2.0.0", "auth": "demo:raku",
      "digest": "d47078e2...", "depends": [] }
  ]
}
```

- 普通 `install` 会**自动更新**锁；
- `--locked` 开启**严格模式**：锁与解析结果不符则直接报错，适合 CI。

### 可提交锁文件（0.54.0）

锁文件默认写在**当前工作目录**的 `raku-pm.lock`（仿 Cargo.lock），所以可以随项目
提交进版本库，实现「换台机器 / 换时间装出完全一样的版本」：

```bash
cd my-project
raku-pm install JSON            # 解析后把精确版本钉进 ./raku-pm.lock
git add -f raku-pm.lock         # 提交（默认被 .gitignore 忽略，需 -f 强制加入）
# 队友克隆后：
raku-pm install --locked        # 严格复用锁里的版本；锁缺失 / 漂移直接报错
```

- 锁描述的是**项目的依赖闭包**，与安装位置（`--target`）无关：即使把包装进
  `.raku-env` 这种独立前缀，锁仍写在项目根 —— 提交的是锁、不是前缀。
- `--lock-file=<路径>` 可把锁改到任意位置（CI 里常钉死到仓库固定路径）。
  `install` / `reinstall` / `self-upgrade` / `lock` 都认这个旗标。
- `raku-pm lock` 查看当前锁内容。
- 注意：默认 `.gitignore` 忽略了 `raku-pm.lock`（避免开发残留污染），要提交可复现
  锁请用 `git add -f`，或在你项目的 `.gitignore` 加 `!raku-pm.lock` 取消忽略。

## 并发：跨进程文件锁

一次安装是「读 `raku-pm.lock` → 解析依赖 → 写 store → 装进 site → 回写锁文件」
这一长串写操作，两个 raku-pm 同时跑会互相踩：

- 同时往 store 放同一个版本 → 留下半份文件，指纹对不上，之后 `verify` 必失败；
- 同时回写 `raku-pm.lock` → 后写的把先写的整份冲掉，装过的信息凭空消失；
- 同时 promote bin / 装进 site → wrapper 指向还没写完的路径。

所以所有**写命令**（`install` / `uninstall` / `upgrade` / `fetch` / `self-upgrade` /
`repos add|remove|update`）都会先拿一把跨进程文件锁，别的 raku-pm 只能排队：

```
$ raku-pm install Foo          # 另一个终端同时装别的包
⏳ 另一个 raku-pm 正在写入 /home/zby/.raku-pm，等待它结束…
```

细节（都在 `RakuPM::FileLock`）：

- **用 flock，不是「锁文件存在就算锁住」**：进程被 kill、Ctrl+C、机器重启时锁由
  操作系统回收，不会留下需要手工清理的陈旧锁。锁文件是 `目标目录/.raku-pm.run.lock`，
  里面不存状态，只在同一目录的 `.owner` 旁路文件里写「谁、在干什么、什么时候开始的」
  —— 因为 Windows 的 LockFileEx 是**强制锁**，持锁期间连读锁文件本身都会被拒。
- **超时而不是无限等**：默认最多等 600 秒（`RAKUPM_LOCK_TIMEOUT` 可调），
  等不到就明确报错并说明是谁在占着，不卡死。
- **同一进程可重入**：`install` 内部还会调 `install` / `upgrade`，靠引用计数管理，
  只有最外层 release 才真正 unlock —— 否则嵌套释放会把外层的锁提前交出去。
- **持锁期间给子进程下「凭证」**：包的 Build.pm 里再调 `raku-pm install X` 是常态，
  那种子进程不该等自己父进程手里的锁（会自锁到超时）。做法是持锁时下发一个随机
  token（写进锁旁的 `.token` 文件 + 环境变量 `RAKUPM_LOCK_TOKEN`），子进程回来时
  必须同时满足「盘上 token 一致」**且**「锁**此刻**确实被占」才免锁放行 ——
  凭证随锁作废，父进程一放锁，晚到的子进程就老实排队；另一个终端手动跑的
  raku-pm 根本没有这张凭证，同样排队。
  （0.44.0 之前这里用的是「持锁就广播 `RAKUPM_NO_LOCK=1`」——那等于**给所有人
  开门**：任何继承了该变量的进程都自动拿到免锁权限，连在锁内跑的测试都把锁
  当没加，断言恒真。）
- **逃生舱**：`--no-lock` 或 `RAKUPM_NO_LOCK=1` 完全跳过锁 —— 并发写会损坏
  store 与锁文件，只在确认没有别的 raku-pm 在跑时用。这是**用户**显式要求的旁路，
  与上面的子进程凭证是两回事：它不校验任何东西，设了就生效（所以别写进自动化）。

顺带一个同源问题：生态索引缓存（10MB 上下）以前是 `$cache.spurt($text)` 直接写，
两个进程同时刷新会交错写出半份 JSON，而受害者是**下一次**命令（现场已消失，极难排查）。
现在改成写临时文件 + `rename` 覆盖（同一分区上 rename 是原子的），读者只会看到
旧文件或新文件。

## 测试并发（0.38.0）

安装时跑 `t/` 下的测试，**默认并发**执行：每个测试文件一个独立的 `raku` 子进程
（进程隔离，但不是沙箱），并发度 `auto = min(CPU 核数, 测试文件数, 8)`。并发只加速、
不改变单个测试的结果。

```
$ raku-pm install Foo
  · 运行测试：Foo 0.1.0（3 个文件，并发 3）
    ✓ 01-basic.rakutest
    ✗ 02-race.rakutest
    | Failed test 'concurrent push' at …/02-race.rakutest line 12
    ↻ 串行复验 1 个失败用例一次（并发/时序敏感的用例会偶发失败）
    ✓ 02-race.rakutest（复验通过 —— 这个用例本身不稳定）
```

几个要点（0.38.3 起作为【定型默认值】， intentional defaults）：

- **① 并发度默认 `auto`**：`auto = min(CPU 核数, 测试文件数, 8)`，上限 8 防止把
  机器打满；`--test-jobs=N`（`1`=纯串行）或 `RAKUPM_TEST_JOBS` 可显式指定。
- **② 日志位置默认随安装目标**：完整输出落
  `<目标>/log/<包名>/<版本>/<测试文件>.log`（`<目标>` 默认 `~/.raku-pm`），
  **重装覆盖、无保留份数**（按「每发行版每版本每文件」天然隔离）。设
  `RAKUPM_TEST_LOG_DIR=<某目录>` 可把日志根改到全局位置（如 `~/.raku-pm`），
  便于跨 target 集中查看。
- **③ 前台只印失败首行**：完整输出落上面的日志文件，前台不刷屏、方便事后排查。
- **④ 超时默认 300s**：`--test-timeout=N` 或 `RAKUPM_TEST_TIMEOUT` 给每个测试文件
  设上限，超时即 `kill` 子进程并判该文件失败（仍走下面的串行复验）。
- **并发失败自动串行复验一次**：时序敏感用例（如 `stress.rakutest`）会偶发失败，
  复验通过即视为 flake，不让一次概率性失败阻断安装。
- **已知平台 bug 软通过**（`Log::Async` 在 Windows 上的 `t/12-context.rakutest` 等）
  与「缺编译工具」提示逻辑保持不变，照常生效。

## 缓存回收：`raku-pm clean`

store 只增不减 —— self-upgrade 每升一次就留一份快照，升级留下的旧版本、
卸载后剩下的 store 条目、下载解压的源码包全都堆在那里。实测一台用了一段
时间的机器：**store 193M（其中 RakuPM 一个包 30 个版本）、`cache/dist` 110M**，
而真正装着的只有最新那份。

```bash
raku-pm clean                 # 试算：列出能回收什么（默认一个字节都不删）
raku-pm clean --yes           # 确认后真删
raku-pm clean --all --yes     # 连索引缓存与 git 克隆缓存一并回收
raku-pm clean --older-than=30 # 只回收 30 天没动过的
raku-pm clean --name=RakuPM   # 只看某一个发行版
```

回收四类，默认就做：

| 类别 | 是什么 | 删了会怎样 |
| --- | --- | --- |
| 旧版本快照 | store 里没被引用的历史版本 | 下次重装要重新下载/入库 |
| 入库残骸 | `store/<名>/<版本>/` 里没有 `META.json`（入库中断） | 只有清理价值 |
| 预编译产物 | store 条目里的 `.precomp` | Rakudo 按需重建 |
| 下载缓存 | `cache/dist/` 下的 tar 包与解压目录 | 下次重新下载 |

`--all` 才追加两类（重建成本是网络/克隆，默认留着）：`cache/index-*.json`
索引缓存、`git-cache/` 克隆缓存。

**安全边界**是这套东西唯一要紧的地方：只删「没有被任何地方引用」的版本，
受保护的有三类 ——

1. `installed.json` 账本里记的版本（多版本共存时 `versions` 里的全部版本）；
2. 自家 `site/`（CUR::Installation）里真实装着的版本 —— 账本可能缺记，以磁盘为准；
3. `raku-pm.lock` 锁定的版本 —— `--locked` 安装会直接复用它。

`site/` 里已装的内容不受影响（它跟 store 是两份拷贝），删掉 store 条目最坏
的结果是下次重装时重新下载，不会让已装好的包失效。删除前还有一道护栏：
只删 `$RAKUPM_TARGET` 以内的路径。

删文件不可撤销，所以**默认是试算**；执行时逐项删，某一项被占用（Windows 上
常见）不会中断整轮，最后汇总说明哪几项没删掉。

## 从零重来：`raku-pm flush`

`clean` 是**有保护**的回收（每条规则都是「什么不能删」）。要「整个推倒重装」时用
`flush`：它清掉当前前缀里 raku-pm 装过的一切，**连它自己的入口一起**。

```bash
raku-pm flush          # 试算：列出会删什么（默认一个字节都不删）
raku-pm flush --yes    # 真删
```

清的：前缀内的 `store/` `site/` `git-cache/` `cache/` `log/` `generations/` `stage/`
`bin/` `installed.json` `raku-pm.lock`，以及**前缀外**那几份自装入口
（`<rakudo>/share/perl6/site/bin` 下的 `raku-pm` / `.bat` / `.ps1`）。

**两道护栏**（这是全删命令，护栏比功能重要）：

1. 目录必须**看起来就是一份 raku-pm 前缀**（`store/`、`site/`、`installed.json`
   至少有一个），且**不是家目录本身、不是文件系统根** —— 否则直接拒绝执行。
   `--target` / `RAKUPM_TARGET` 打错一个字符时，这一条能兜住。
2. 只删**认得的条目名**，前缀里别的东西一律不动（会列出来给你看）。
   所以即使前缀跟别的文件共处一个目录，也不会误伤。

**不去动别人的东西**：zef 装的 RakuPM 不在本前缀内（要清就 `zef uninstall RakuPM`），
`<名>.exe.zef-old`（zef 入口的唯一备份）也只提示不删。

⚠ **入口会被一起清掉，所以 flush 之后就没有 `raku-pm` 命令了**。装回来：

```bash
zef install <raku-pm 仓库路径>                     # zef 装一份，它会写好入口
raku <仓库路径>/bin/raku-pm.raku install .         # 或直接用仓库里的脚本，它自己会写入口
```

`flush` 与相邻命令的分工：`clean` = 能安全回收的；`self-remove` = 只卸 raku-pm 自己；
**`flush` = 全清，为了从零重来**。刻意分成三个而不是合成一个 —— 免得有人把
`flush` 当成 `clean` 的加强版顺手敲出去。

## 与 zef 的对应关系

| raku-pm 组件 | zef 对应 | 作用 |
|---|---|---|
| `RakuPM::Distribution` | `META6.json` + `Zef::Distribution` | 发行版元数据 |
| `RakuPM::Repository` (role) | `Zef::Repository` | 包源抽象 |
| `RakuPM::Repository::Local` | `Zef::Repository::LocalCache` | 本地仓库 |
| `RakuPM::Repository::Ecosystem` | `Zef::Repository::Ecosystems` | 远程生态 |
| `RakuPM::Resolver` | `find-candidates` + `find-prereq-candidates` | 依赖解析 |
| `RakuPM::Installer` | `Zef::Service::InstallRakuDistribution` | 安装 |
| `RakuPM::Client` | `Zef::Client` | 编排 |

## 核心设计思想

### 1. 发行版 = 元数据文件（META6.json）

每个包是一个目录，根下有个 `META6.json` 描述它：

```json
{
  "name": "HTTP-Client",
  "version": "1.2.0",
  "auth": "demo:raku",
  "provides": ["HTTP::Client"],
  "depends": { "JSON": ">= 1.0.0" }
}
```

关键点：`provides`（提供哪些模块）和 `name`（发行版名）是**两个概念**。
一个发行版 `HTTP-Client` 可以提供多个模块，模块名 `HTTP::Client` 用 `::` 而非 `-`。

### 2. 仓库是可插拔的 role

`RakuPM::Repository` 是一个 role，只要实现这些方法就能成为新的包源：

```raku
method find-providers(Str $module --> List)     # 谁能提供这个模块
method all-distributions(--> List)              # 所有包
method available-versions(Str $name --> List)   # 某包的所有版本
method fetch-distribution(Str $name, Str $version)  # 物化元数据
method source-dir-for(Str $name, Str $version)  # 源码目录（本地仓库才有）
```

这就是 zef 里"新服务后端只需改 config.json 就能接入"的简化版。

注意 `source-dir-for`：**客户端不该猜仓库的内部布局**。目录名与发行版名
可以不同（如目录 `JSON2/` 里放着发行版 `JSON` 2.0.0），所以定位源码的职责
必须留在仓库内部。

### 3. 依赖解析是递归 + 拓扑排序

- **递归解析**：从目标模块出发，DFS 遍历所有依赖。
- **冲突检测**：同一模块被不同版本约束要求时，检查是否兼容。
- **循环处理**：生态数据里真有互相依赖的发行版，所以不再一发现回环就报错，
  而是记下来提示一声，拓扑排序排不动的部分按名字补在末尾（绝不静默丢包）。
- **拓扑排序**（Kahn 算法）：保证依赖先于被依赖者安装。
- **约束语义**：`>=`/`>`/`<=`/`<` 是范围；`=` 与 `==` 是**精确匹配**；
  多个约束用逗号连接是 AND 关系；`*` 或空表示任意。
- **请求串里怎么写**（`install` / `search` / `installed` / `store` 同款）：
  `Foo:ver<>=1.0>`（≥）、`Foo:ver<>1.0>`（>）、`Foo:ver<<=1.0>`（≤）、
  `Foo:ver<<1.0>`（<）、`Foo:ver<>=1.0, <2.0>`（区间）。
  `>=` 还有等价的后缀写法 `Foo:ver<1.0+>`（at-least）。
  注意串尾那个 `>` 是 phaser 的**闭合括号**，不属于约束本身。

### 4. 脚本语言安装 = 把源码交给 Raku 的仓库机制

对 Raku/Python/Perl 这类脚本语言，"安装"本质上就是把源码放进模块搜索路径。
但有版本区分的那一步不能省：raku-pm 从 `store/` 取出某个版本，交给
`CompUnit::Repository::Installation` 装进 `site/`，并在 `installed.json`
记下装过哪些版本（详见「多版本与 `use Foo:ver<1.2.3>`」一节）。

### 5. 内容指纹（借鉴 nix 的内容寻址）

每个入 store 的包会计算 MD5 指纹，覆盖 `META.json` + 全部 `lib/` 文件：

- 内容变 → 指纹变 → 能发现缓存被篡改；
- `verify` 命令批量校验，`install` 前也会自动校验，不通过则拒绝安装。

这与 nix 的 `/nix/store/<hash>-name` 思路同源，只是简化为"校验"而非"寻址"。

## 快速开始

```bash
export RAKUPM_REPO=repo          # 仓库目录
export RAKUPM_TARGET=~/.raku-pm  # 安装目标（store/ + site/ + 锁文件）
```

### 安装当前目录的包（`install .`）

对应 zef 的 `zef install .`：

```bash
raku-pm install .                      # 装当前目录
raku-pm install ./some-dist            # 装指定子目录
raku-pm install /abs/path/to/dist      # 绝对路径也行
```

它读目录里的 `META6.json` 认出发行版，然后
**递归解析依赖 → 自底向上装依赖 → 最后装这个包**。目录里没有
`META6.json` 会直接报错。

> **别用 `RAKUPM_REPO=<发行版根目录>` 来替代。** Local 仓库的布局是
> 「一个仓库目录下挂多个发行版子目录」（`repo/DistA/META6.json`），它**只扫子目录**；
> 而一个发行版的 `META6.json` 就在自己的根目录上，扫不到。

实现上它和 git 安装共用同一段逻辑（`!install-local-dist`）—— 两者的本质相同：
目标包不在任何仓库里，Resolver 看不见它，只能由我们把它接到依赖链最后，
区别只是源码目录从哪来（clone 目录 vs 本地目录）。

### 指定版本（与 zef 语法一致）

安装规格串支持 zef 的那套 phaser 写法，解析器是独立的轻量模块 `RakuPM::Spec`
（`Distribution.parse-spec` 保留为委托）—— 独立出来是因为这套写法后来不止
install 在用：search / installed / store / version / fetch 这些查询与取源码
命令同样要认，而查询路径不该为了解析规格串把 Distribution 整条模块图拖起来。
它正是 `identity()` 的逆操作：

| 写法 | 含义 |
| --- | --- |
| `Foo:ver<1.2.3>` | **精确** 1.2.3 |
| `Foo@1.2.3` | `@` 简写，等价上面 |
| `Foo --version=1.2.3` | 传统写法，等价于上面两种 |
| `Foo:ver<1.2+>` | 至少 1.2（zef 的 `+` 后缀），挑满足约束的最高版 |
| `Foo:ver<1.2.3>:auth<zef:someone>` | 版本 + 作者 |
| `Foo:ver<1.2.3>:auth<zef:x>:api<1>` | 版本 + 作者 + api |

优先级：**`--version` > 规格串里的 `:ver<>` > 位置参数约束**。

两个要点：

- `:auth<>` **真的会过滤**，不是解析了就扔掉。auth 对不上会明确报错，不会偷偷
  装另一份。这挺有用 —— 生态里同一个包换维护者的事并不少见，比如
  `Concurrent::Stack` 的 1.1 是 `cpan:JNTHN`、1.3 是 `zef:raku-community-modules`。
- 模块名里的 `::` 不会被误判成 phaser（`:ver<>` 必须带 `<...>` 才算）。

这套写法不止 install 认 —— 查询/取源码命令同款：

| 命令 | 效果 |
| --- | --- |
| `search 'Foo:ver<1.2+>'` | 仓库与已装两侧都按版本筛；同名在【满足约束】的版本里取最高 —— 最高版本不满足、低版本满足的包也能被搜出来 |
| `installed 'Foo:ver<1.0>'` | 已装列表只看满足约束的版本；一个都不满足时明确提示（而不是悄悄空输出） |
| `installed 'Foo:auth<zef:x>'` | 已装列表再按作者筛（auth 筛选作用于仓库行与账本条目） |
| `store 'Foo@1.0'` | store 缓存只看满足约束的版本，附完整路径 |
| `version 'Foo:ver<1.0>'` | 查已装版本时按约束筛（激活标记仍按全局激活版本算） |
| `fetch 'Foo:ver<1.2+>'` | 取源码按约束挑版本（`--version` 仍为精确语义，优先级同 install） |

> **`<>` 是 shell 重定向符**，各平台怎么写：
> - **bash / zsh**：整串加引号即可，如 `search 'Foo:ver<1.2+>'`。
> - **Windows cmd**：**加引号也不够** —— `raku-pm.bat` 里是 `raku ... %*`，
>   cmd 会对 `%*` 二次解析，而引号在传给 .bat 之前就被剥掉了，于是
>   `search "Foo:ver<1.2.0>"` 照样报「命令语法不正确」。改用不带尖括号的
>   `@` 写法，与 `:ver<>` 完全等价、任何 shell 都不用转义：
>   ```bat
>   raku-pm search Foo@1.2+
>   raku-pm installed Foo@1.0
>   ```

查询命令对「不是合法约束」的 ver（如 `search foo@bar` 里的 `bar`）有兜底：
整串当普通关键词，行为与不带版本写法的旧版完全一致 —— 坏约束不该把
所有版本悄悄筛没。

装旧版本需要先挂 REA —— zef 索引只收录当前版本：

```bash
raku -Ilib bin/raku-pm.raku repos add rea
raku -Ilib bin/raku-pm.raku install 'Concurrent::Stack:ver<1.1>'
将安装 1 个发行版（自底向上，依赖优先）：
  · Concurrent::Stack:ver<1.1>:auth<cpan:JNTHN>
```

### 安装

```bash
# 从默认生态（https://360.zef.pm）安装真实世界的包及其依赖
raku -Ilib bin/raku-pm.raku install File::Temp

# 安装模块及其依赖（取满足约束的最高版本）
raku -Ilib bin/raku-pm.raku install Web::App

# 指定精确版本（降级也是这个）—— 三种写法等价
raku -Ilib bin/raku-pm.raku install 'Concurrent::Stack:ver<1.1>'
raku -Ilib bin/raku-pm.raku install 'Concurrent::Stack@1.1'
raku -Ilib bin/raku-pm.raku install Concurrent::Stack --version=1.1

# 只解析不落地
raku -Ilib bin/raku-pm.raku install Web::App --dry

# 跳过 t/ 测试（某些包在 Windows 上测不过时用）
raku -Ilib bin/raku-pm.raku install File::Temp --no-test

# 严格模式：锁与解析结果不符就报错（CI 用）
raku -Ilib bin/raku-pm.raku install Web::App --locked
```

装完之后把 `inst#<target>/site` 加进模块搜索路径即可使用（`raku-pm env` 可直接给你这串）：

```bash
export RAKULIB="inst#$HOME/.raku-pm/site"
raku -e 'use File::Temp; say tempfile'

# 精确选版本（前提是用 --version 装过旧版）
raku -e 'use File::Temp:ver<0.0.10>; say tempfile'
```

### 查询

```bash
raku -Ilib bin/raku-pm.raku list        # 仓库里可安装的包
raku -Ilib bin/raku-pm.raku search Temp # 仓库索引 + 本地已装的包都搜（[方括号] 标注来自哪个仓库）
                                        # 已装但不在任何索引里的（如 RakuPM 自己）标 [已装]
raku -Ilib bin/raku-pm.raku search 'JSON::Fast:ver<1.0+>'  # 查询词也认安装规格串：按版本筛
raku -Ilib bin/raku-pm.raku repos       # 列出已配置的仓库
raku -Ilib bin/raku-pm.raku installed            # 已安装及其版本
raku -Ilib bin/raku-pm.raku installed Foo        # 只看 Foo 这个模块的所有版本（* 为激活）
raku -Ilib bin/raku-pm.raku installed Web::App   # 模块名也认（精确）：发行版叫 Web-App 也能找到
raku -Ilib bin/raku-pm.raku installed 'Foo:ver<1.0>'   # 只看满足约束的版本；:auth<> 同理
raku -Ilib bin/raku-pm.raku store                # 本地存储（* 为激活版本，附各版本完整路径）
raku -Ilib bin/raku-pm.raku store Foo            # 只看 Foo 的缓存版本与各自完整路径
raku -Ilib bin/raku-pm.raku store Web::App       # 模块名也认（精确），同 installed
raku -Ilib bin/raku-pm.raku store 'Foo@1.0'      # @ 简写同款，按约束筛缓存版本
raku -Ilib bin/raku-pm.raku version 'Foo:ver<1.0>'  # 查已装版本时按约束筛
raku -Ilib bin/raku-pm.raku which JSON::Fast   # 这个模块实际从哪个仓库加载、版本多少（多份全列出）
raku -Ilib bin/raku-pm.raku which              # 跨仓库冲突总览：哪些发行版装在多个仓库里
raku -Ilib bin/raku-pm.raku lock        # 锁文件内容
raku -Ilib bin/raku-pm.raku verify      # 校验已装包是否被篡改
```

> **匹配口径：search / store / installed / install 共用一份实现**
> （`RakuPM::Repository::Matching`，仓库层 role；`RakuPM::Repository` 与
> `RakuPM::Client::Reporter` 都 `does` 它，改一处四处同步）。
> 关键词只匹配【发行版名 + provided 模块名】，**不扫 description** ——
> 描述里常写 "provides method xxx"，扫它会把方法名也当成匹配项
> （早先 `search method` 能搜到一堆包就是这个原因）。
> - `search`：模糊匹配 + 相关度排序（名精确 < 名前缀 < 名子串 <
>   模块名精确 < 模块名前缀 < 模块名子串）；
> - `store` / `installed`：**精确**匹配（精确发行名 或 精确模块名，
>   所以 `installed Web::App` 能找到发行版 `Web-App`，但 `installed Web` 不会误列）；
> - `install`：索引化的精确模块名反查（`find-providers`，等价上面的「模块名精确」档）。
>
> 这段判定是纯函数（只吃 名字 / 模块名 / 关键词），所以单测 `t/match.t`
> **不需要构造仓库、不需要 HTTP 桩**。

### 仓库管理

```bash
raku -Ilib bin/raku-pm.raku repos add rea      # 加 Raku 生态存档（别名）
raku -Ilib bin/raku-pm.raku repos add https://example.com/eco.json
raku -Ilib bin/raku-pm.raku repos remove rea
raku -Ilib bin/raku-pm.raku repos update       # 强制刷新全部索引缓存（zef update 同款）
raku -Ilib bin/raku-pm.raku repos update rea   # 只刷新 rea 这一个
```

### 维护

```bash
raku -Ilib bin/raku-pm.raku upgrade JSON    # 升级到最新
raku -Ilib bin/raku-pm.raku uninstall JSON  # 卸载
```

安装 Web::App 的输出示例：

```
将安装 3 个发行版：
  · JSON:ver<2.0.0>:auth<demo:raku>
  · HTTP-Client:ver<1.2.0>:auth<demo:raku>
  · Web-App:ver<2.0.0>:auth<demo:raku>
==> 存入存储：JSON 2.0.0 (d47078e2)
==> 存入存储：HTTP-Client 1.2.0 (5732165b)
==> 存入存储：Web-App 2.0.0 (167f481e)
==> 已激活 JSON 2.0.0
==> 已激活 HTTP-Client 1.2.0
==> 已激活 Web-App 2.0.0
✓ 完成。锁文件已更新：./_demo/raku-pm.lock
```

从生态装真实包的输出（含下载与测试阶段）：

```
将安装 2 个发行版（自底向上，依赖优先）：
  · File::Directory::Tree:ver<0.2>:auth<zef:raku-community-modules>
  · File::Temp:ver<0.0.12>:auth<zef:raku-community-modules>
==> 下载源码包 [zef]：https://360.zef.pm/F/IL/FILE_DIRECTORY_TREE/8f155b8a....tar.gz
==> 存入存储：File::Directory::Tree 0.2 (24be1140)
  · 运行测试：File::Directory::Tree 0.2
    ✓ 01-basic.rakutest
==> 已激活 File::Directory::Tree 0.2
==> 下载源码包 [zef]：https://360.zef.pm/F/IL/FILE_TEMP/9e97bc86....tar.gz
==> 存入存储：File::Temp 0.0.12 (3ad733c0)
  · 运行测试：File::Temp 0.0.12
    ✓ 01-basic.rakutest
    ✓ 02-gc.rakutest
    ✓ 03-tempfile.rakutest
==> 已激活 File::Temp 0.0.12
✓ 完成。
```

装一个只在 REA 里有、zef 索引里没有的包（`ADT`，代数数据类型）：

```
$ raku -Ilib bin/raku-pm.raku install ADT
在所有已配置的仓库里都找不到模块 'ADT'。
  提示：· 用 `raku-pm repos add rea` 加上 Raku 生态存档（收录更全，含历史版本）；

$ raku -Ilib bin/raku-pm.raku repos add rea
已添加仓库 'rea' → https://raw.githubusercontent.com/Raku/REA/main/META.json（优先级 #1）

$ raku -Ilib bin/raku-pm.raku install ADT
==> 拉取生态索引 [rea]：https://raw.githubusercontent.com/Raku/REA/main/META.json
将安装 1 个发行版（自底向上，依赖优先）：
  · ADT:ver<0.5>:auth<github:timo>
==> 下载源码包 [rea]：https://raw.githubusercontent.com/raku/REA/main/archive/A/ADT/...
==> 存入存储：ADT 0.5 (0cd38e3d)
  · 运行测试：ADT 0.5
    ✓ 01-tree.t
    ✓ 02-EXPORT.t
    ✓ 03-positional.t
    ✓ 04-whitespace.t
==> 已激活 ADT 0.5
✓ 完成。
```

## 生产侧（作者侧）

前面各节都是**消费侧**——「装什么、装到哪」。还有一半生命周期是**生产侧**：
面向**你自己那个发行版目录**，维护它的元数据。raku-pm 自己提供的生产者命令：

- `raku-pm new <模块名>` —— 创建新发行版骨架（见下）
- `raku-pm refresh` —— 以磁盘为准重建 META6.json 的 provides
- `raku-pm check` —— 发布前预检（上架前安全闸门，见下）
- `raku-pm dist [路径]` —— 打包 sdist（见下，发布前必需）
- `raku-pm bump [路径]` —— 版本编排（见下，递增版本 + 写 Changes）
- `raku-pm publish [路径]` —— 部署到本地目录仓库（见下，发布前必需先 dist）
- `raku-pm login [--api-key=<key>]` —— 生产侧凭据管理（见下，把生态 api-key 存本地；也可 `--username/--password` 联网登录换 key）

登录 / 发布：本地目录仓库的发布（`publish`）已实现；真实生态的上传在 0.57.0 完整
落地——`login`（凭据管理，含用户名+密码联网登录换 key）+ `publish --remote`
（multipart PUT 到 `42.zef.pm/upload`，与 `fez upload` 同端点同形态）。默认上传
端点 `42.zef.pm`（规范的 fez/zef 上传后端；raku-pm 默认用的 `360.zef.pm` 只是只读
镜像，无上传 API）。注：`42.zef.pm` 上传后端是私有服务，能否用取决于该生态服务端。

### 创建骨架：raku-pm new

`new` 是作者侧起点，在当前位置生成一个【全新】发行版目录。生成物：

- `META6.json` —— name/version/auth/api/provides/depends/test-depends/bin 一应俱全
  （version 默认 `0.1.0`，auth 默认 `RAKUPM_AUTHOR_AUTH` 或 `gitee:skyter10086`）
- `lib/<模块>.rakumod` —— 主模块占位（`unit module` + 一个 `our sub hello` 冒烟）
- `t/01-basic.rakutest` —— `use-ok` 冒烟测试
- `Changes` —— 初始版本头
- `.gitignore` —— 忽略 `.precomp`
- `README.md` —— 占位（仅 `--with-readme`）
- `bin/<x>.raku` —— 可执行（仅 `--bin=<x>`），META6 的 `bin` 同步含之

目录名默认 = 模块名里 `::` → `-`（mi6 惯例）；`--into=<路径>` 显式指定（`.` = 当前目录）。
目标目录若存在且非空、又没 `--force`，直接报错，绝不静默覆盖用户文件。

```bash
raku-pm new Foo::Bar                    # 创建 Foo-Bar/ 骨架
raku-pm new Foo::Bar --into=MyProj      # 用指定目录名
raku-pm new Foo::Bar --with-readme --bin=foo --auth=github:me --version=0.2.0
raku-pm new Foo::Bar --dry              # 只预览将要创建的文件
```

`refresh` 解决一个高频且很坑的问题：往 `lib/` 里加了新模块、或改了模块文件名之后，
`META6.json` 里的 `provides` 就与磁盘不一致了。手工维护极易漏，而 `provides` 一旦
不对，**别人装出来的包就 `use` 不到**（你自己本地却看着没事）。

```bash
raku-pm refresh              # 以磁盘为准重建当前目录的 provides
raku-pm refresh ./some-dist  # 指定目录
raku-pm refresh --dry        # 只预览将要发生的改动，不写文件
```

输出示例：

```
==> 重建 META6.json 的 provides：/path/to/Web-App
    磁盘 lib/ 下扫到 3 个模块
  · 加入（磁盘上有、声明里没有）：
      + Web-App
      + Web::Legacy
      + Web::Router
  · 剔除（声明里有、磁盘上没有，写了也装不上）：
      - Web::Ghost
  ✓ 已更新 /path/to/Web-App/META6.json
```

语义边界（刻意保守，**只做能由磁盘唯一推导的事**）：

| 字段 | refresh 怎么处理 |
| --- | --- |
| `provides` | **完全重建**：扫 `lib/` → 模块名 → 相对路径（`.rakumod`/`.pm6` 都认，`.rakudoc` 不算模块） |
| `resources` / `bin` | **不动**。资源靠显式声明管理（mi6 也是单用 `fez resource`）；`bin` 是路径数组，无法从磁盘唯一确定 |
| 其余字段 | 原样保留（`name` / `version` / `auth` / `depends` / `tags` / `source-url` …） |
| 内容没变时 | **不写文件**（不去白改 mtime） |

它不在 `RakuPM::Client` 树里，也**不进写锁、不碰安装目标**——只读你给的那个目录，
所以 CLI 在构造 Client **之前**就把它分发出去了（不该为了改一个 META6.json 去初始化
target / store / 索引缓存）。

### 发布前预检：raku-pm check

`check` 是**上架前安全闸门**：在真去连服务器发布之前，先把「客户端能确定的硬错误」
全查一遍——等价于 `fez review` / `mi6 release` 前的 meta 校验，但覆盖更全。默认
**纯本地、秒级、不联网**；加 `--remote` 才联网查「同版本是否已发布」。

校验项：

- **META6.json 合法**：存在、是合法 JSON 对象
- **name**：存在且是合法模块名（`Foo` / `Foo::Bar`）
- **version**：存在且 **≠ `*`**（`*` 是「任意版本」占位符，不能发布）
- **auth**：存在，且与 `RAKUPM_AUTHOR_AUTH` 一致（auth 必须与上传账号相同，否则
  服务器会拒；客户端只能预检，不能替代服务器校验。没设 `RAKUPM_AUTHOR_AUTH`
  时只告警，由发布时服务器强制校验）
- **provides 与磁盘 `lib/` 一致**：声明里有、磁盘上没有 → **错误**（装不上）；
  磁盘上有、声明里没有 → **警告**（建议先 `raku-pm refresh`）
- **bin**：列出的脚本文件都必须存在
- **license / description（非 TODO）/ authors**：建议项，**警告**不阻断
- **depends / test-depends / build-depends**：形态可解析（畸形 → 警告）

```bash
raku-pm check                 # 预检当前目录
raku-pm check ./some-dist     # 指定目录
raku-pm check --remote        # 额外联网查同版本是否已发布（同版本不可重传）
```

报告用 `[✗]` 标错误、`[!]` 标警告；**任何硬错误都以非零退出**，可直接接进
CI 发布门禁。`--remote` 查不到（离线 / 索引拉取失败）只告警、不阻断——最终的
「同版本不可重传」由服务器强制。

### 打包 sdist：raku-pm dist

`dist` 把校验过的发行版卷成可上传的**源码**归档 `<name>-<version>.tar.gz`
（这是 `publish` 的输入物）。顺序是：**先跑 `check` 门禁**（有硬错误直接拒，
绝不打包一个过不了预检的包）→ 可选地跑**构建阶段** → 打 tar.gz。

- **构建阶段内联**：发行版目录里若有 `Build.pm`（约定 `class Build` 的 `build`
  方法），`dist` 会原地跑它一遍（原生扩展类靠它编出 `resources/libraries/*.so`，
  产物会进 tar 包）。纯 Raku 发行版没有 `Build.pm`，自动跳过。用 `--no-build`
  可强制跳过构建。
- **打包内容**：META6 + `lib/` + `bin/` + `t/` + `resources/` + `LICENSE` +
  `README` 等；排除 `.git` / `.hg` / `.svn` / `blib` / `.precomp` / `.DS_Store`
  等。**自动排除正在生成的 tar 包自身**，所以重复跑不会把旧包卷进新包。
- **产物是源码分发**：生态只传源码，消费者在自己机器上编译，因此不打预编译字节。
- 归档默认放**当前目录**，`--to=<目录>` 指定别的落点；`--dry` 只预览不改文件。

```bash
raku-pm dist                 # 打包当前目录 → ./<name>-<version>.tar.gz
raku-pm dist ./some-dist     # 指定目录
raku-pm dist --no-build      # 跳过构建阶段
raku-pm dist --to=../out     # 放到 ../out 下
```

### 部署到本地仓库：raku-pm publish

`publish` 把 `dist` 打出的 sdist **部署**到一个本地目录仓库，使别人 / CI 能
`raku-pm install` 从那里装上它。这是 `fez publish` 在「本地 / 教学」场景下的等价物：
真实生态是把 sdist 上传到远端索引服务器（`42.zef.pm`，需要服务端支持 + 账号登录），
其中**凭据管理（`login`）+ 请求构造（`publish --remote --dry` 预览）已在 M2 落地**，
**真实 multipart PUT 上传在 M3 实现**；本地场景则是把源码放进一个目录仓库
（已用 `raku-pm repos add` 登记过的目录）。

- **目标目录**：`--to=<repo-dir>` 优先；否则读环境变量 `RAKUPM_PUBLISH_REPO`；
  都没有就报错，让你显式指定。**目标应是用 `repos add` 登记过的本地仓库**，
  `install` 才能从那里解析到这个包。
- **解包落点**：`<repo>/<name>-<version>/`（name 的 `::` 换成 `-`）。一个子目录
  一个发行版，与 Local 仓库布局一致；多版本各占一目录，可并存。
- **复用 / 重打**：默认复用 `dist` 现打一份 sdist（内部先跑 check 门禁 + 可选构建）；
  用 `--from=<tar.gz>` 直接吃现成包，跳过重新打包。
- **碰撞检查**：落点目录已存在会被拦（同版本不能重传）—— 先 `raku-pm bump` 升版本，
  或加 `--force` 覆盖。`--remote` 走真实生态上传路径（M2：构造请求 + `--dry` 预览；
  真实 PUT 在 M3）；非 dry 会明确报错、延后到 M3，绝不静默发网络。
- **默认只试算？不**——publish 默认**直接部署**（解包写目录）；只想知道会落到哪用
  `--dry`。删文件不可撤销，但发布只是「往仓库加一个目录」，出错时 `rm` 掉即可。
- 内部构建的临时 sdist 在部署成功后自动清理；`--from` 给的包不会被删。

```bash
raku-pm publish                 # 打包当前目录并解包进 RAKUPM_PUBLISH_REPO（或报错提示 --to）
raku-pm publish --to=../my-dists # 解包进指定本地仓库
raku-pm publish --from=../out/Foo-1.0.0.tar.gz --to=../my-dists  # 复用现成包
raku-pm publish --dry           # 只打印落点，不写文件
raku-pm login --api-key=<key>   # 把生态 api-key 存到 ~/.raku-pm/credentials.json
raku-pm login --username=me --password=secret   # 联网登录 42.zef.pm/login 换 key 并保存
raku-pm publish --remote --dry  # 预览真实生态上传请求（不联网）
raku-pm publish --remote        # 真实上传到 42.zef.pm/upload（需先 login 或 RAKUPM_API_KEY）
```

发布之后，别的机器 `raku-pm repos add <repo>` 即可 `raku-pm install <name>` 拿到
你这一份——作者侧工作流 `new → refresh → check → dist → publish` 至此闭合。

### 版本编排：raku-pm bump

`bump` 按 semver 递增 `META6.json` 的 `version`，并在 `Changes` 顶部加一条
`## X.Y.Z - DATE` 版本头（没有 `Changes` 会自动从标题起创建）。约定与项目纪律一致：
**patch=修 bug / minor=新能力 / major=磁盘布局或不兼容变更**。

```bash
raku-pm bump                 # 默认 --patch：0.1.0 → 0.1.1
raku-pm bump --minor         # 0.1.0 → 0.2.0
raku-pm bump --major         # 0.1.0 → 1.0.0
raku-pm bump 2.5.0           # 位置参数像版本号 → 精确指定：→ 2.5.0
raku-pm bump --to=2.5.0      # 同上（显式写法）
raku-pm bump --date=2026-09-15   # 指定版本头日期（默认今天）
raku-pm bump --dry           # 只预览，不改 META6 / Changes
```

当前版本无法推断（如 `version: '*'`）时，`bump` 会报错要求用 `--to=` 显式指定。

## 测试

```bash
raku -Ilib t/version.t        # 版本解析与约束匹配（15 项）
raku -Ilib t/store-lock.t     # 存储、版本切换、锁文件（11 项）
raku -Ilib t/meta6-local.t    # META6.json 解析与本地仓库（14 项）
raku -Ilib t/depends.t        # depends 的多种写法归一化，含 :from<native>（18 项）
raku -Ilib t/by-distro-depends.t  # 平台条件依赖 by-distro.name：按当前平台取舍，不再把 Hash 当模块名（13 项）
raku -Ilib t/external-deps.t  # :from<bin>/:from<Perl5> 外部命令与 {"any":...} 多选一（17 项）
raku -Ilib t/file-lock.t         # 跨进程文件锁：互斥 / 可重入 / 进程被杀自动释放 / 超时报错（20 项）
raku -Ilib t/client-write-lock.t # Client.with-write-lock：写命令真的串行、嵌套不自锁（9 项）
raku -Ilib t/clean.t          # 缓存回收：受保护版本一个不删 / 默认试算 / --all 与 --name 与 --older-than（31 项）
raku -Ilib t/repos.t          # 多仓库配置的增删改与持久化 + repos update 刷新索引缓存（36 项）
raku -Ilib t/resolve-provides.t  # 挑版本的三个坑：provides 漂移 / 跨发行版比版本 / 环（18 项）
raku -Ilib t/native-lib.t     # 本地库的跨系统文件名、搜索路径、安装命令（50 项）
raku -Ilib t/git-install.t    # git 安装的依赖闭包：递归 / 去重 / 冲突 / 自提供模块（17 项）
raku -Ilib t/git-url-dep.t    # depends 里的裸 git URL：识别进 git-deps + 先 clone 装完再装声明它的包 + 幂等（13 项）
raku -Ilib t/git-version.t    # install-from-git 的版本约定：preserve-version 保留真版本 / 否则 0.0.0-*（3 项）
raku -Ilib t/multi-version.t  # 多版本与 use :ver<>：真的挑到指定版本而不是静默给最新版（27 项）
raku -Ilib t/resources.t      # resources/ 复制 + 装完 %?RESOURCES 可读（12 项）
raku -Ilib t/conflict-msg.t   # 依赖冲突报错带完整请求链（16 项）
raku -Ilib t/build.t          # 构建阶段：Build.pm / builder 字段 / build-depends（28 项）
raku -Ilib t/skip-installed.t # 跳过已装/已入库 + 老格式 store 自动重新入库 + 安装链账本自愈（39 项）
raku -Ilib t/bin-and-sort.t   # bin wrapper + semver 排序 + 自包含 wrapper + PATH 扫描 + which/cygpath 失败自扫兜底 + site-bin promote + Windows .bat + raku 路径 fallback + 跨平台端到端（46 项）
raku -Ilib t/query-installed-store.t  # installed [模块] / store [模块] 查询：版本与完整路径（24 项）
raku -Ilib t/cli-version.t    # version / version <模块> 查已装与激活版本（9 项）
raku -Ilib t/spec.t           # 规格串解析 RakuPM::Spec：各形态 parse + 约束合法性 + Distribution 委托等价（70 项）
raku -Ilib t/search-spec.t    # 查询/取源码命令的规格串：installed/store/version/fetch/search 按版本与 auth 筛（61 项）
```

`t/resolve-provides.t` 用内存假仓库复现真实生态的畸形数据（DBIish 捆绑 NativeLibs、
互相依赖、自环、跨发行版版本比较），并对「扫索引快路径」与「role 通用兜底」
两种 `versions-providing` 实现跑同一组断言，确保二者行为一致。

`t/native-lib.t` 覆盖本地库在 win32 / darwin / linux 三套系统上的文件名映射、
搜索路径与安装命令。之所以能在同一台机器上测三套，是因为 `RakuPM::NativeLib`
的 `os` / `distro` 可以强制指定（同时也是 `raku-pm native --os=...` 的实现基础）。

`t/git-install.t` 用内存假仓库（菱形依赖图：`App → LibA/LibB → Deep/Helper`）
验证 git 安装的依赖闭包：递归到两层深、共享依赖只装一份、拓扑序正确、
跨根版本冲突能检出、目标包自己提供的模块不重复装。
它测的是 `Client.resolve-deps-of`，不需要真的 git clone。

`t/git-url-dep.t` 回归 Draku 那类 `depends` 写裸 git URL 的包：本地起两个 git
仓库（主包依赖另一个），主包 `depends` 里写 `https://…/GitDep.git`。依赖仓库的
`git-cache` 预置一份拷贝让嵌套 clone 走「复用缓存」分支，全程离线 —— 验证
URL 被收进 `git-deps`、轮到主包前先把它 clone 装完、账本同时记下两个包、
重复安装幂等。另有纯解析断言覆盖 `git://` / `git@…` / `https://…/xxx.git`
等 URL 形态与「普通模块不受影响」。

`t/spec.t` 钉死规格串解析器本身：`parse` 的各形态（`:ver<>` / `:auth<>` /
`:api<>` / `@` 简写 / 未知 phaser 不吞模块名）、`constraint-valid` 的合法与
非法边界（纯单词 "bar" 必须判非法，否则查询会把所有版本筛没），以及
`Distribution.parse-spec` 委托与 `Spec.parse` 的逐项等价。

`t/search-spec.t` 走真 CLI 子进程验证查询命令的规格串支持：installed 的
版本/auth 筛、store 的缓存筛、version 的约束筛、fetch 按约束挑版本取源码
（含 at-least `1.0+` 与取不到时的非 0 退出）、search 仓库与已装两侧筛。
子进程预写只含 local 条目的 `repositories.json`，全程离线。

`t/multi-version.t` 会**真的起 raku 子进程**去 `use MultiVer:ver<...>`，
用「模块自己声明的 `:ver<>` 里写的版本号」来断言到底加载了哪一份。
这是唯一能证明「没被静默换成最新版」的办法 —— 只查 installed.json 是不够的。

`t/build.t` 覆盖构建阶段：Legacy Build.pm（成功/返回假/抛异常三种出路）、
META6 `builder` 字段的类调用、`build-depends` 先装再构建，
以及最重要的端到端场景 —— Build 生成 `resources/libraries/libdemo.dll`，
装完后 `%?RESOURCES<libraries/libdemo>` 读到的就是构建产物
（META6 里声明【无扩展名】的名字，Rakudo 安装时按平台自动补后缀，
这是它对 native 资源的固有约定，zef 行为一致）。

`t/skip-installed.t` 覆盖「跳过已处理内容」：版本完全一致的已装包
（raku-pm 自己账本 + zef 的 site/home/vendor 仓库链）整个跳过、
已在 store 的包跳过构建与测试、老格式 store 条目（0.2.x 之前的，缺标准
META6.json）自动重新入库，以及 `--force` 强制全部重跑。

## 版本约定

`META6.json` 里的版本号**每次改动都递增**，遵循 [semver](https://semver.org)：

- **patch**（0.2.**1**）：修 bug，不动行为；
- **minor**（0.**3**.0）：新增能力，向后兼容；
- **major**（**1**.0.0）：磁盘布局或行为的不兼容变更，需要用户额外操作。

例如 0.1.0 → 0.2.0 就是把安装目录从平铺的 `lib/` 换成了 `site/`
（`CompUnit::Repository::Installation`），属于不兼容变更：已装的包要重装，
`RAKULIB` 也要从 `<target>/lib` 改成 `inst#<target>/site`。
这类变更会在 release note 里明确写出来。

## 已实现 vs 待实现

**已实现**：多索引仓库（配置持久化 + 别名 + 环境变量多值）、远程生态仓库
（索引缓存 + HTTP 下载 + tar 解压）、META6.json 解析、依赖树解析
（递归/冲突/环处理/拓扑排序，按「该版本是否真提供此模块」挑版本）、
git 仓库安装（clone + **递归解析依赖** + 自底向上，与仓库安装同一条流水线）、
装进 `CompUnit::Repository::Installation`（**多版本共存 + `use :ver<>` 精确选版本**）、
`:from<native>` 本地库识别与**跨系统探测**（三套文件名 + 三套搜索路径 +
按发行版给安装命令）、
多版本共存存储、内容指纹校验、
**只装缺失的依赖**（依赖已被已装包满足——含 zef 装的——就不再要求仓库里有，
自装的本地包可以被其他本地包当依赖）、
**跳过已处理的内容**（版本完全一致的已装包 —— 包括 zef 装的 —— 整个跳过；
已在 store 的包跳过构建与测试；老格式 store 条目（缺 META6.json 或资源声明过时）自动重新入库；
**账本自愈**（`installed` 时对账 + `install` 跳过路径上也当场补记：site 里有而账本缺记的包自动补记，
自己装的包不会再"消失"；`--force` 全部重跑）、
**构建阶段**（Build.pm：`class Build` 的 `build` 方法，与 META6 `"builder"` 字段
如 `Distribution::Builder::MakeFromJSON`，均按 zef 的语义在发行版根目录起子进程执行；
`build-depends` 会在构建前自动装好；`--no-build` 可跳过）、
**resources/ 随包复制并在 META6.json 声明（装完 `%?RESOURCES` 可用，native 包的 .so/.dll 才能被找到）**、
依赖冲突报错带**完整请求链**（谁要求了什么版本，一眼定位该 pin 哪边）、
锁文件（含严格模式）、指定版本安装、升级、卸载清理、测试阶段、预编译、
**META6 bin 字段自动出 wrapper**（zef 同款：装完就放到 rakudo 的 `site/bin/`——
那个目录默认在 PATH 上——所以 `raku-pm` 自装后直接敲 `raku-pm` 就能跑；
wrapper 是自包含 bash 脚本，不依赖软链解析/外部 RAKULIB；Windows 额外生成 `.bat`
wrapper 供 cmd/PowerShell 用；macOS 的 BSD `sort` 无 `-V` 时自动退回字典序兜底；
site/bin 只读时就回落到 `~/.raku-pm/bin/` + `raku-pm env` 提示）、**多版本激活按 semver 取最高**（不是字符串字典序）、
**查询/取源码命令也认安装规格串**（search / installed / store / version / fetch
都能写 `Foo:ver<1.2+>` / `Foo@1.2.3` / `:auth<>`，解析器抽成零依赖的
`RakuPM::Spec`，install 与查询共用；非法约束整串当关键词兜底）、
**发行版元信息查询四条命令**（与 zef 对齐）：`info <包>` 显示版本/描述/依赖/
源码地址等详情；`browse <包>` 在浏览器打开主页或源码地址；`locate <模块>` 定位
模块在磁盘上的真实文件位置（走仓库链解析，多份共存时指出被遮蔽的那些）；
`smoke [包…]` 取源码并跑测试（不给规格则测全部已装，可能很慢）。

在 `CompUnit::Repository::Installation`（zef 装包用的就是它）里装包，多版本可并存，
`use Foo:ver<1.2.3>` 由 Rakudo 自己解析。

**待实现**（真实 zef 还有的能力）：

1. ~~**卸载时的依赖回收**~~ ✅ 已实现，见下节。
2. ~~**依赖树可视化**：`rdepends` 反查谁依赖了我。~~ ✅ 已实现，见下节。
3. ~~**索引增量更新**：整份索引缓存，没做 ETag / If-Modified-Since。~~
   ✅ **已实现**（0.36.x 起）：`HTTP` 门面与两个后端都支持条件 GET
   （`If-None-Match` → 304 复用缓存），ETag 单独存 `<cache>.etag`。
   注意 `RAKUPM_INDEX_TTL` 控制复用窗口，TTL 一过仍会去问一次（只是大概率拿 304）。
4. **降级后自动切换激活版本**：见上面「降级的坑」——Raku 的 `use`（无约束）永远
   取最高版本，所以只能靠 `--only` 卸掉更高的版本来实现，或者引入 raku-pm 自己的
   pin 机制（需影响 Rakudo 的加载，成本高，暂不做）。

**生产侧（作者侧）**——与上面「消费侧」并列的另一半生命周期：

| 能力 | 状态 | 眼下谁在做 |
| --- | --- | --- |
| 重建 META6.json 的 `provides` | ✅ `raku-pm refresh`（0.37.7） | mi6 的 `mi6 build` |
| 创建发行版骨架 | ✅ `raku-pm new`（0.39.0） | `mi6 new` / `fez init` |
| 构建与打包（sdist） | ✅ `raku-pm dist`（0.41.0，Build.pm 内联） | `mi6 build` + `dist.ini` 插件 |
| 版本与变更编排（bump / `Changes`） | ✅ `raku-pm bump`（0.41.0） | `mi6 release` |
| 上架前预检 | ✅ `raku-pm check`（0.40.0） | `fez review` |
| 上传凭据管理（login） | ✅ `raku-pm login`（0.56.0） | `fez login` |
| 上传到生态 | ✅ `raku-pm publish --remote`（0.57.0，multipart PUT 到 42.zef.pm） | `fez upload` |

> 设计取向：发布走**同协议直连生态 API**（不 wrap `fez`），保证 raku-pm 发的包
> `fez`/`zef` 都能看到、都能管；`publish` 会坚持 dry-run 优先 + 二次确认，
> 因为生态侧规定同一版本不可重传（`auth` 必须与上传者匹配、拒绝 `version=*`）。
