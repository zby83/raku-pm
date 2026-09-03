# raku-pm — 一个教学用 Raku 包管理器

仿照 Raku 官方包管理器 [zef](https://github.com/ugexe/zef) 的分层可插拔架构，
用约 830 行 Raku（不含空行与注释）实现了一个最小可用（MVP）的包管理器，
用于理解包管理器的核心原理。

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
                                   # 直接从 git URL 装（叶子模式）
zef uninstall RakuPM               # 卸载
```

> **小坑**：`raku-pm --help` 在 PowerShell 下会被 zef wrapper 拦截成"Usage: ..."的默认提示（wrapper 用 `*%` 命名参数吃掉了 `--help`），所以推荐用 `raku-pm help` 或直接 `raku-pm` 看完整帮助。

不想安装、只想跑源码时，用开发模式（效果完全一样）：

```bash
raku bin/raku-pm.raku list
```

两个环境变量控制路径，不设就用默认值：

| 变量 | 作用 | 默认值 |
| --- | --- | --- |
| `RAKUPM_REPO` | 本地仓库根（扫描其下 `META6.json` 或 `META.json`） | 当前目录 `.` |
| `RAKUPM_TARGET` | 安装目标根（store/lib/锁文件/git-cache） | `~/.raku-pm` |

### 从 git URL 安装

raku-pm 可以直接从 git 仓库装一个发行版，**只装叶子包，不递归解析依赖**——这是和 zef 的最大区别。

```bash
raku-pm install https://github.com/raku-community-modules/File-Temp.git
```

输出：
```
==> 克隆到本地缓存：.../git-cache/github.com/raku-community-modules/File-Temp.git
⚠  教学版 git 模式未解析依赖（File::Directory::Tree），需要时请分别装
将安装 1 个发行版（git 叶子模式）：
  · File::Temp:ver<0.0.0-ad3445e>:auth<git:github.com>
==> 存入存储：File::Temp 0.0.0-ad3445e (be25c423)
==> 已激活 File::Temp 0.0.0-ad3445e
```

要点：

- 仓库会被 `git clone --depth 1` 到 `$RAKUPM_TARGET/git-cache/<host>/<repo>.git/`，**下次装同一仓库走 `git pull --ff-only`**，不重新下载。
- 版本号固定用 `0.0.0-<git-sha7>`，auth 用 `git:<host>`——因为我们不解析 git tag 当版本，纯粹拿 HEAD。
- 解析 `META6.json`（Raku 标准格式）而非我们自己的 `META.json`。两种格式 `Distribution.from-meta-file` 都认。
- **不解析依赖**：File::Temp 依赖 `File::Directory::Tree`，需要你分别 `raku-pm install <file-directory-tree-url>` 自己装。这是教学版简化，真实包管理器会递归 fetch 依赖链。
- 仓库必须带 `META6.json` 才认；缺这个文件会报错。

### META6.json 里写了什么

`META6.json` 就是 Raku 世界的"身份证"——zef 靠它知道这个发行版叫什么、有哪些模块、依赖什么。本项目声明了：

- `name/version/auth/api` → 组成 Identity `RakuPM:ver<0.1.0>:auth<gitee:skyter10086>:api<1>`，这是包管理器的主键
- `provides` → 模块名到文件的映射，zef 安装时据此把 `.rakumod` 放进模块搜索路径
- `depends.runtime` → `JSON::Fast`、`Digest::MD5`，zef 会自动先装依赖
- `bin` → `bin/raku-pm.raku`，装完变成可执行命令
- `test-depends` → `Test`，所以 `zef install` 会先跑 `t/` 下的测试，挂了就不装

## 架构总览

```
bin/raku-pm.raku          CLI 入口（解析命令行）
        │
        ▼
RakuPM::Client            编排器（仿 Zef::Client，只负责协调）
        │
        ├── RakuPM::Resolver       依赖解析器（递归解析 + 冲突检测 + 拓扑排序）
        │       │
        │       ├── RakuPM::Repository (role)   仓库抽象（可插拔）
        │       │       ├── Repository::Local        本地目录仓库
        │       │       └── Repository::Ecosystem    远程 JSON 生态
        │       │
        │       └── RakuPM::Version     语义化版本 + 约束匹配
        │
        ├── RakuPM::Store           包存储（多版本共存 + 内容指纹）
        │
        ├── RakuPM::Installer       安装器（从 store 激活到 lib）
        │
        └── RakuPM::Lock            锁文件（精确版本 + 指纹，保证可复现）
```

## 安装流程（四阶段）

```
解析 resolve → 入存储 store → 激活 install → 写锁 lock
```

## 本地目录布局

```
$RAKUPM_TARGET/                   默认 ~/.raku-pm
├── store/                        「下载下来」的包的家
│   └── <发行版名>/<版本>/          多版本共存
│       ├── META.json
│       ├── lib/                  源码
│       └── .digest               内容指纹（MD5，用于防篡改）
├── lib/                          模块搜索路径（只放激活版本）
├── installed.json                已安装清单
└── raku-pm.lock                  锁文件
```

**为什么分 store 和 lib 两层**（仿 cargo 的 `registry/cache` + `src`）：
- `store/` 是**缓存**，一次下载可反复部署，卸载后重装无需再访问仓库；
- `lib/` 是**运行环境**，同一模块只保留一个激活版本，避免新旧混杂。

## 版本管理

- **多版本共存**：store 里可同时有 `JSON/1.0.0` 与 `JSON/2.0.0`，互不干扰。
- **指定版本**：`install JSON --version=1.0.0`（降级也是这个命令）。
- **升级**：`upgrade JSON` 升到仓库中最高版本。
- **版本共存 ≠ 版本冲突**：lib 里同时只激活一个版本；这是 apt/pacman 的模型，
  与 nix 的「多版本并行激活」不同。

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

### 1. 发行版 = 元数据文件（META.json）

每个包是一个目录，根下有个 `META.json` 描述它：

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
- **循环检测**：用栈记录解析路径，发现回环立即报错。
- **拓扑排序**（Kahn 算法）：保证依赖先于被依赖者安装。
- **约束语义**：`>=`/`>`/`<=`/`<` 是范围；`=` 与 `==` 是**精确匹配**；
  多个约束用逗号连接是 AND 关系；`*` 或空表示任意。

### 4. 脚本语言安装 = 复制文件

对 Raku/Python/Perl 这类脚本语言，"安装"就是把源码复制到模块搜索路径。
raku-pm 从 `store/` 复制到目标 `lib/`，并在 `installed.json` 记录激活版本。

### 5. 内容指纹（借鉴 nix 的内容寻址）

每个入 store 的包会计算 MD5 指纹，覆盖 `META.json` + 全部 `lib/` 文件：

- 内容变 → 指纹变 → 能发现缓存被篡改；
- `verify` 命令批量校验，`install` 前也会自动校验，不通过则拒绝安装。

这与 nix 的 `/nix/store/<hash>-name` 思路同源，只是简化为"校验"而非"寻址"。

## 快速开始

```bash
export RAKUPM_REPO=repo          # 仓库目录
export RAKUPM_TARGET=~/.raku-pm  # 安装目标（含 store/ 与锁文件）
```

### 安装

```bash
# 安装模块及其依赖（取满足约束的最高版本）
raku -Ilib bin/raku-pm.raku install Web::App

# 指定精确版本（降级也是这个）
raku -Ilib bin/raku-pm.raku install JSON --version=1.0.0

# 只解析不落地
raku -Ilib bin/raku-pm.raku install Web::App --dry

# 严格模式：锁与解析结果不符就报错（CI 用）
raku -Ilib bin/raku-pm.raku install Web::App --locked
```

### 查询

```bash
raku -Ilib bin/raku-pm.raku list        # 仓库里可安装的包
raku -Ilib bin/raku-pm.raku installed   # 已安装及其版本
raku -Ilib bin/raku-pm.raku store       # 本地存储（* 为激活版本）
raku -Ilib bin/raku-pm.raku lock        # 锁文件内容
raku -Ilib bin/raku-pm.raku verify      # 校验已装包是否被篡改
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

## 测试

```bash
raku -Ilib t/version.t        # 版本解析与约束匹配（8 项）
raku -Ilib t/store-lock.t     # 存储、版本切换、锁文件（11 项）
```

## 已实现 vs 待实现

**已实现**：依赖解析（递归/冲突/循环检测/拓扑排序）、多版本共存存储、
内容指纹校验、锁文件（含严格模式）、指定版本安装、升级、卸载清理。

**待实现**（真实 zef 还有的能力）：

1. **联网下载**：Ecosystem 仓库目前只读本地文件，可加 HTTP 后端（zef 用 curl/wget 插件）。
2. **构建/测试阶段**：zef 有 `fetch → extract → build → test → install` 五阶段，这里做了 store+install。
3. **多版本并行激活**：像 nix 那样让多个版本同时可用（当前 lib 里只激活一个）。
4. **依赖树可视化**：`rdepends` 反查谁依赖了我。
