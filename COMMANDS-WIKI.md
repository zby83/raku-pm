# raku-pm 命令全解 Wiki（实战版）

> 本文档基于 `bin/raku-pm.raku` 与 `lib/RakuPM/**` 的真实实现逐条核对写成（对应 0.64.x）。
> 不是设计愿景，是**当前代码实际行为**。每一节都配可照搬的真实场景。
> 文末「⚠️ 命令设计合理性点评」是给作者（和你）做评审用的，直面多版本清理这一块的别扭之处。

---

## 0. 先建立三个心智模型（否则后面每条命令都看不懂）

### 0.1 目录布局（`$RAKUPM_TARGET`，默认 `~/.raku-pm`）
```
$RAKUPM_TARGET/
├── store/<Name>/<version>/   # 源码快照：多版本共存，只增不减（除非 uninstall/clean）
├── site/                     # ★ 真正被 raku 搜索的目录（CUR::Installation），多版本并存
├── git-cache/                # git 安装的 clone 缓存
├── cache/dist/               # 下载的 tar 包与解压目录
├── cache/index-*.json        # 生态索引缓存
├── log/<name>/<version>/     # 测试输出日志（每个测试文件一份）
├── installed.json            # 已安装清单（账本）
├── raku-pm.lock              # 锁文件（CLI 默认写在工作目录，见 3.5）
└── generations/              # 安装世代快照（原子安装留下的可回滚点）
```
关键点：**`store/` 是一份源码拷贝，`site/` 是另一份装入 CUR 的拷贝**。两者独立。`clean` 回收的是没被引用的 `store` 快照，删了不会让已装好的包失效。

### 0.2 多版本共存模型（最重要）
Raku 的 `use Foo`（不带版本约束）永远加载 **最高** 版本。因此 raku-pm 的设计是：
- `install` 每个版本都叠加进 `site/`，**默认不清旧版**；
- `installed.json` 账本的 `versions[]` 记**全部**已装版本；
- 想让某个旧版真生效，要么 `uninstall` 掉更高的，要么代码里写 `use Foo:ver<旧版>`。

> 后果：你用 0.63.0 装了 0.64.1 之后，`site/` 里同时有 0.63.0 和 0.64.1，`raku-pm` 命令其实已经指向最高版（0.64.1）了。**「多个版本」是 `installed`/`outdated`/`doctor` 报告出来的，不是「跑错版本」**。

### 0.3 公共选项（每个命令都认）
| 选项 | 作用 |
|---|---|
| `--target=<dir>` | 指定 `$RAKUPM_TARGET`（默认 `~/.raku-pm`） |
| `--no-lock` | 跳过跨进程文件锁 |
| `--promote-bin` / `--no-promote-bin` | 是否把 bin wrapper 提到 PATH 首位 |
| `--offline` | 禁止出网（只改变「允不允许联网」，不改变语义；等价于 `RAKUPM_OFFLINE=1`） |

---

## 1. 安装类

### 1.1 `install` — 安装模块及依赖
```
raku-pm install <模块> [约束] [选项]
raku-pm install <git-url> [选项]          # 从 git 仓库装（含依赖）
raku-pm install <本地目录> [选项]         # 等同 zef install .
```
选项：`--version=X` `--locked` `--no-test` `--no-build` `--no-test-deps` `--no-native-check` `--force` `--allow-test-failure` `--test-jobs=N` `--test-timeout=S` `--dry` `--lock-file` `--pin`

- 规格串两种写法都认：`JSON::Fast:ver<1.2.3>:auth<zef:x>` 或 `JSON::Fast@1.2.3`。
- 约束优先级：**规格串里的 `:ver<>` > 命令行位置参数 > `--version`**。
- `--dry` 只试算不落盘。
- `--pin=Mod@ver[,…]` 把依赖钉死版本（H8）。

**场景**：从生态装最新 Hash 库并跳过测试加速
```
raku-pm install Hash::Ordered --no-test
```

**场景**：从 gitee 装某个固定版本的分支仓库
```
raku-pm install https://gitee.com/skyter10086/foo.git --version=0.3.0
```

### 1.2 `fetch` — 只取源码不安装
```
raku-pm fetch <模块> [--to=目录] [--version=X]
```
用于填充本地目录仓库：`fetch` 到 `./my-dists`，再 `repos add ./my-dists`。

### 1.3 `upgrade` — 升级已装包
```
raku-pm upgrade                 # 升【全部】已装包到最新（会先给醒目提示）
raku-pm upgrade <模块>          # 升单个到最新
raku-pm upgrade <模块> --version=1.2.3   # 升/降到指定版本
raku-pm upgrade <模块> --only   # 升完后只留这一版（先卸掉更高的）
raku-pm upgrade --dry           # 试算
```
**坑（已写进 help）**：Raku 的 `use Foo` 永远加载最高版，所以「降级」默认不生效，要 `--only` 或在代码里写 `:ver<>`。

### 1.4 `reinstall` — 卸掉再按同版本装回
```
raku-pm reinstall <模块> [--version=X] [--force] [--dry]
```
完全没装过就退化为一次普通 `install`。选项同 `install`（见 1.1）。

---

## 2. 卸载与清理类（★ 你卡住的就是这块）

### 2.1 `uninstall` — 卸载（默认连 store 一起清）
```
raku-pm uninstall <模块>                       # 卸【所有】版本（含 store 源码快照）
raku-pm uninstall <模块> --version=0.63.0     # 只卸这一个版本，其余保留
raku-pm uninstall <模块> --keep-store          # 保留 store 快照，供秒级离线重装
raku-pm uninstall <模块> --recursive           # 一并卸掉依赖它的包
raku-pm uninstall <模块> --force               # 无视反向依赖检查强卸
```
选项：`version` `force` `recursive` `keep-store`。
行为细节（来自 `Installer.uninstall` + `Reporter.uninstall`）：
- **不带 `--version`**：从 `site/`（CUR）摘掉该发行版**所有**版本，账本整条移除，删锁条目，**并默认把被卸版本的 `store/` 源码快照一并删掉**（普通用户「卸了就该没了」，不用卸完再跑 `clean`）。
- **带 `--version=X`**：用 **semver 精确匹配**（`RakuPM::Version.cmp`，所以 `:ver<1.0>` 能匹配已装的 `1.0.0`）摘掉**单个**版本，其余保留；锁条目**保留**；那一版的 `store` 快照也一并删。**这正是「保留包、只甩某个旧版本」的操作**——不需要单独的 `remove`/`trim` 命令。
- **`--keep-store`**：跳过 store 删除，只清 CUR+账本。给「待会儿大概率要重装」的高级场景（`reinstall` 自动带这个旗标，秒级完成；raku-pm 自己 self-upgrade 走内部的 `prune-other-versions`，不走这里）。
- 整包卸载前会做反向依赖检查：有包依赖它时，默认**拒绝**并列出依赖者；`--recursive` 一并卸，`--force` 强卸（会留下坏依赖）。
- ⚠️ **不带模块名会直接报错**，绝不会「默认卸自己」—— 防少打参数把包管理器删了。

> ⚠️ **`--version` 只支持精确版本，不支持范围/运算符**。想「卸掉小于 0.64 的所有版」目前**做不到**（见第 12 节设计点评）。

### 2.2 `clean` / `gc` — 回收缓存（默认试算）
```
raku-pm clean                 # 试算：打印可释放什么
raku-pm clean --yes           # 真删
raku-pm clean --all --yes     # 连索引缓存、git 克隆缓存一起清
raku-pm clean --name=Foo      # 只清 Foo 相关的 store 项
raku-pm clean --older-than=30 # 只清 30 天没动过的
```
**安全边界（务必记住）**：`clean` 删哪些由「这个版本还在不在被用」唯一判据，受保护的（绝不删）取四处并集：
1. `installed.json` 账本里记的版本（多版本全部）；
2. 自家 `site/` 里真实装着的；
3. 锁文件锁定的版本；
4. 保留世代 manifest 引用的版本。

**所以 `clean` 删不掉任何「仍已安装」的版本**（包括你想清的旧版）。它清的是：
- `store` 里**不再被引用**的历史快照（例如 `--keep-store` 留下的孤儿、装到一半崩的残骸……）；
- 入库中断残骸；`.precomp`；下载缓存 `cache/dist`；临时残留；`--all` 才清索引/git 缓存。

> 用一句话概括：**`clean` 是纯 GC，只收与「已装包」无关的垃圾**——不再是 `uninstall` 的续集（`uninstall` 现在自己就清 store 了）。多数用户只需要 `uninstall`；`clean` 是磁盘空间偏紧时的额外手段。

### 2.3 `flush` — 整个前缀清空（从零重来）
```
raku-pm flush        # 试算
raku-pm flush --yes  # 删除当前 target 里 raku-pm 装过的一切（含它自己的入口）
```
与 `clean` 区别：`clean` 有保护、`flush` 无保护。只为「全清重来」用，**删不可撤销**。

### 2.4 `autoremove` — 回收孤儿依赖
```
raku-pm autoremove --dry   # 只看
raku-pm autoremove         # 删掉不再被任何已装包依赖、且当初是作为依赖装进来的包
```
循环到收敛（A 只被 B 依赖，B 卸了 A 也变孤儿，继续收）。你自己点名装的包不会被收。

---

## 3. 查询类（只读，不改任何东西）

| 命令 | 写法 | 作用 |
|---|---|---|
| `installed` | `raku-pm installed [模块]` / `raku-pm installed 'Foo:ver<1.0>'` | 已装清单（多版本全列出，可只看一个、可按约束/author 筛） |
| `version` | `raku-pm version` / `raku-pm version <模块>` | 看 raku-pm 自身版本 / 查某模块已装或激活版本 |
| `info` | `raku-pm info <包>` | 发行版详情（仓库没有则退回账本） |
| `which` | `raku-pm which [模块]` | 不带参=跨仓库冲突总览；带模块名=它实际从哪个仓库加载 |
| `store` | `raku-pm store [模块]` / `--verify` | 本地存储查看（可只看一个、校验完整性） |
| `locate` | `raku-pm locate <模块>` | 模块在磁盘上的真实位置 |
| `list` | `raku-pm list` | 仓库里可安装的包 |
| `search` | `raku-pm search <关键词>` | 搜生态（认规格串的版本部分当筛选） |
| `depends` | `raku-pm depends <模块>` | 正向依赖树 |
| `rdepends`/`rdeps` | `raku-pm rdepends <包>` | 反查谁依赖了它 |
| `outdated` | `raku-pm outdated` | 列出可升级的已装包（只读） |
| `lock` | `raku-pm lock` | 查看锁文件 |
| `verify` | `raku-pm verify [--content] [--fix]` | 校验内容完整性 + 安装一致性（`--fix` 尝试修复） |
| `env` | `raku-pm env` | 打印 RAKULIB 该怎么设（含 wrapper 体检） |
| `shell` | `raku-pm shell [--shell=bash]` | 生成一句 `export RAKULIB=...` 供 `eval` |
| `doctor` | `raku-pm doctor` | 一次性体检（RAKULIB/PATH/残留暂存/一致性/版本） |

> 排障首选：`raku-pm doctor` 一眼看 RAKULIB 遮蔽、PATH 上实际跑的是哪份、残留暂存。

---

## 4. 仓库类
```
raku-pm repos list                 # 列出已配置索引（别名）
raku-pm repos add <别名|URL|目录> [--name=]   # 加生态索引 / 本地目录
raku-pm repos remove <名字|URL>    # 移除
raku-pm repos update [名字]        # 刷新索引（无参刷新全部）
raku-pm update [名字]              # 顶层别名，等同 repos update
```
默认生态仓库：zef + cpan + rea（见 `RakuPM::Repositories`）。`RAKUPM_ECOSYSTEM` 可完全覆盖。

---

## 5. 世代与回滚
```
raku-pm generations          # 列出安装世代（原子安装留下的可回滚快照）
raku-pm rollback             # 退回【上一个】世代
raku-pm rollback <世代号>    # 退回指定世代
```
`rollback` 只回滚账本 `installed.json`；`!restore-missing-from-store` 只补激活版本。

---

## 6. 自管理（raku-pm 自己）

### 6.1 `self-upgrade` — 升级 raku-pm 自身
```
raku-pm self-upgrade                  # 有新版则升，否则跳过
raku-pm self-upgrade --force          # 即使已是最新也重装（并修剪旧版）
raku-pm self-upgrade --from=<git-url> # 从指定远端升
raku-pm self-upgrade --dry            # 试算
```
**这是整工具里唯一会自动「只留最新」的路径**：装完后调用 `prune-other-versions('RakuPM', $keep)`，把 `site/` + `store/` + 账本里的旧版一次性清掉。
> ⚠️ 但**裸 `self-upgrade`（不加 `--force`）在「已是最新且内容一致」时直接跳过、不进修剪分支**——所以「已经是最新、只想清旧版」必须加 `--force`。

### 6.2 `self-remove` — 卸载 raku-pm 自身
```
raku-pm self-remove --dry   # 只看会删什么
raku-pm self-remove         # 卸自己（含 store 快照与 bin wrapper）
```
> 注意：如果 zef 也曾装过 raku-pm，那份不在 raku-pm 管理范围；卸完 `raku-pm` 命令可能仍在（跑的是 zef 那份）。用 `raku-pm env` 看清。

---

## 7. 作者侧（面向一个发行版目录）
```
raku-pm new <名字> [--into=目录] [--auth=] [--version=] [--with-readme] [--bin] [--force]
raku-pm check [路径] [--remote]     # 发布前自检；--remote 联网查同版本是否已发布
raku-pm dist [路径] [--to=目录] [--no-build]   # 打包成可发布分发
raku-pm bump [--to=X.Y.Z|--major|--minor|--date]   # 升版本号
raku-pm refresh                     # 刷新作者态（login 态等）
raku-pm publish [--remote] [--from=] [--to=] [--no-build] [--force] [--quiet]  # 发布
raku-pm login [--username=] [--password=] [--api-key=] [--quiet]   # 换 api-key
raku-pm logout                      # 清凭据
```
- `check --remote`：真实路径对 zef 索引 GET，已发布则报错「版本已发布」、未发布放行（0.64.2 已真实验证）。
- `login`：**登录 handle 是裸用户名**（`skyter10086`），`zef:`/`gitee:` 前缀是包 identity 的 auth 命名空间（写进 META6 `auth`），不是登录账号。
- `publish --remote`：`42.zef.pm/upload` 走 multipart；`login` 走 `application/json`（`42.zef.pm/login` 只认 JSON，0.64.1 修的 wire 契约）。

---

## 8. 本地校验类
```
raku-pm test  [路径]               # 只跑测试不安装（默认当前目录）
raku-pm build [路径]               # 只跑构建不安装
raku-pm look  <模块> [--shell]     # 取源码进目录看（--shell 进交互 shell）
raku-pm smoke [规格...]            # 冒烟：取源码并跑测试
raku-pm native <库名...> [--os=] [--distro=] [--installed] [--paths]  # 查系统本地库
```

## 9. 补全
```
raku-pm completions bash | zsh | fish | pwsh   # 生成 shell 补全脚本，source 即可
```

---

## 10. ★ 真实场景配方（Cookbook）

### 场景 A：已经装了多个 raku-pm，想只留最新、清其余  ← 你的问题
你的情况：0.63.0 装的 0.64.1，现在 `site/` 里有 0.63.0 + 0.64.1。

**路线 1（推荐，因为是 raku-pm 自己）— `self-upgrade --force`**
```bash
raku-pm installed RakuPM            # 确认 0.63.0 / 0.64.1 都在账本
raku-pm self-upgrade --force        # 重装 0.64.1 → 自动 prune 只留最高版
raku-pm installed RakuPM            # 应只剩 0.64.1
```
`self-upgrade` 内部调 `prune-other-versions('RakuPM', $keep)`，CUR+store+账本三处一起清。

**路线 2（通用模块写法，外科手术）— 显式逐个卸旧版**
```bash
raku-pm installed RakuPM            # 看旧版号
raku-pm uninstall RakuPM --version=0.63.0   # 只摘 0.63.0，store 快照也一并清掉
raku-pm installed RakuPM            # 应只剩 0.64.1
```
> 现在 `uninstall` 默认就把被卸版本的 `store` 快照一起删了，**不用再补 `clean`**。`--keep-store` 才保留快照。

**⚠️ 没有「一条命令只留最新」的通用版本**（raku-pm 自己靠 `self-upgrade` 内部 prune；普通多版本共存场景下，逐个 `--version` 卸即可，每版都顺手清 store）。这是当前设计最别扭的点（见第 12 节）。

### 场景 B：卸载「小于某个版本」的所有版本  ← 你第二个问题
**当前不支持范围/运算符**。可行做法：
```bash
raku-pm installed Foo               # 列出所有版本，肉眼挑出 < X 的
raku-pm uninstall Foo --version=0.1.0   # 逐个卸，store 一并清
raku-pm uninstall Foo --version=0.2.0
```
想自动「卸掉 < 1.0 的全部」目前只能自己写个壳：`raku-pm installed Foo` 抓版本 → 过滤 → 逐个 `--version` 卸（每版都顺手清 store，无需再 `clean`）。

### 场景 C：升级 raku-pm 自身并清旧版（标准流程）
```bash
raku-pm self-upgrade            # 有新版自动升+修剪；无新版跳过
# 已是最新但想强制重装清旧版：
raku-pm self-upgrade --force
```

### 场景 D：磁盘清理（store 越攒越大）
```bash
raku-pm clean            # 先看会清多少
raku-pm clean --yes      # 真清未引用快照/下载缓存/残骸
raku-pm clean --all --yes # 连索引/git 缓存一起清
```

### 场景 E：卸一个包但它在被依赖
```bash
raku-pm uninstall Bar          # 默认拒绝，列出依赖者
raku-pm uninstall Bar --recursive   # 依赖者一并卸
# 或先卸依赖者，再卸 Bar
```

### 场景 F：发布前自检（含联网查重）
```bash
raku-pm check .                # 本地自检（bin/license/provides…）
raku-pm check . --remote       # 再联网查同版本是否已发布（已发布会拦下）
```

---

## 11. 退出码与排障
- 业务失败（测试未过/本地库缺失/用法错）只印干净消息、`exit 1`，**不打印内部栈**。
- 设 `RAKUPM_DEBUG=1` 重跑可见完整 backtrace。
- 安装期跑 `t/`（81 个文件）做门禁；任一失败自动回滚，可 `--no-test` / `--allow-test-failure` 软过（谨慎）。

---

## 12. ⚠️ 命令设计合理性点评（给评审用）

你「总觉得这块设计不清晰」的直觉是对的。逐条：

### 12.1 多版本清理不对称（核心问题）— 已在 0.64.3 缓解
- **raku-pm 自己**有 `self-upgrade --force` 一键「只留最新」—— 因为它内部调了 `prune-other-versions`。
- **普通模块**：原先「想只留最新」得手写循环逐个 `--version` 卸，而且每卸一个版本还得再跑 `clean` 才清得掉 store 快照 —— 这正是你吐槽「太繁琐」的点。
- **已修复（0.64.3）**：`uninstall` 现在**默认把被卸版本的 `store` 快照一并删掉**，整包卸清全部、按 `--version` 卸只清那一版。于是「保留包、甩某个旧版本」直接 `uninstall Foo --version=0.63.0` 一步到位，**不需要单独的 `remove`/`trim`/`prune` 命令**（那个提案已撤销：`remove` 现只指 `repos remove`，不撞名）。`--keep-store` 留给「待会儿要重装」的高级场景。
- 仍别扭处：普通模块没有「一条命令只留最新」的便利（raku-pm 自己靠 self-upgrade 内部 prune）。若想要，可给 `uninstall` 加 `--keep-latest` / `--older-than=N`，但属于增量，非阻塞。

### 12.2 `uninstall` 缺版本范围/运算符
- `--version` 只精确匹配，不支持 `<`/`<=`/`^` 等 semver 范围。场景 B（卸小于某版本）只能手写壳。
- **建议（尚未实现）**：`--version` 接受 semver 约束串（如 `--version="<1.0"`），复用已有的 `RakuPM::Version.satisfies` 做区间匹配。注意别塞进 `:ver<>` 引号（`<>` 是 Raku 定界符，再套版本号括号会糊成一团），应走独立 `--version` 值。

### 12.3 `clean` 的「保护」语义易误解
- 用户天然以为 `clean` 能「清掉旧版本腾空间」，但 `clean` 视账本里所有版本为受保护、动不了。它只清**不再被引用**的 store 快照（含 `--keep-store` 留下的孤儿、装崩残骸）。
- **已厘清（0.64.3）**：`uninstall` 现在自己清 store，所以 `clean` 不再是「卸载续集」，而是纯 GC。help 已改成「回收缓存垃圾」，并说明多数用户只需 `uninstall`。
- 仍可在 `--name=Foo` 时对每个仍受保护的版本给一句提示：`Foo 0.63.0 仍已安装，先 uninstall 才能回收`（输出已打印 `受保护保留 N 个版本`，措辞可再强化）。

### 12.4 `flush` 与 `clean` 的区别藏得太深
- 两者都是「删」，差别（有保护 vs 无保护）只在注释和 help 里。对用户来说「我想腾空间」该用哪个不直观。
- **建议**：`clean --yes` 末尾若发现仍有大量受保护旧版，提示「想连已装旧版一起清请用 uninstall」（逐个 `--version` 卸，每版顺手清 store）。

### 12.5 命令名词不统一
- 卸载：`uninstall`；清理：`clean`/`gc`/`flush`；回收孤儿：`autoremove`。三个「删」动词（`clean`/`flush`/`autoremove`）语义重叠区靠 help 区分，新用户难记。
- 不过已有别名体系（`un`/`rm`/`ar`/`gc`）和 zef 习惯对齐，整体可接受。

### 12.6 正向建议（落地优先级）
1. **不修（已决策）**：把 `prune-other-versions` 暴露为独立 `prune`/`remove`/`trim` 命令——已撤销。场景 A 的「只留最新」用 `uninstall --version=<旧版>` 逐个卸即可（每版顺手清 store），不需要新动词；`remove` 现只指 `repos remove`，不撞名。
2. **P1（可选）**：`uninstall` 支持 `--version` 范围/运算符（解决场景 B「卸 < 1.0 的全部」）。底层 `RakuPM::Version.satisfies` 现成，走独立 `--version` 值、不塞进 `:ver<>`。
3. **P2（可选）**：`clean` 对「仍已安装但非最新」的版本给出明确提示，降低误解。
4. **P2（可选）**：`uninstall --keep-latest` / `--older-than=N` 语法糖（等价于「只留最新」的便捷入口，非阻塞增量）。

> 一句话总结设计现状：**「装」很顺、「查」很全、「卸单个/卸全部」有，「按版本卸=保留包甩旧版」也已闭环（0.64.3）**；仅剩「按范围一次性卸」（场景 B）是明确的能力缺口，底层 semver 比较现成，只差一层 `--version` 范围语法的 CLI 暴露。

---

## 13. 别名速查表
`i`=install `un`/`rm`=uninstall `up`=upgrade `upd`=update `ri`=reinstall `ls`=list `li`=installed `inf`=info `dep`=depends `rdep`=rdepends `s`=search `t`=test `b`=build `f`=fetch `doc`=doctor `out`=outdated `gen`=generations `rb`=rollback `ar`=autoremove `nat`=native `vfy`=verify `st`=store `w`=which `e`=env `sh`=shell `loc`=locate `br`=browse `su`=self-upgrade `sr`=self-remove `repo`=repos `lk`=lock `sm`=smoke
