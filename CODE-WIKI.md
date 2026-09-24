# RakuPM — Code Wiki 文档

> 版本：0.88.2  
> Raku 语言版本：6.d  
> 文档生成日期：2026-09-23

---

## 目录

1. [项目概述](#1-项目概述)
2. [目录结构](#2-目录结构)
3. [整体架构](#3-整体架构)
4. [运行方式](#4-运行方式)
5. [核心模块详解](#5-核心模块详解)
   - 5.1 [CLI 入口层](#51-cli-入口层)
   - 5.2 [Client 编排器](#52-client-编排器)
   - 5.3 [Resolver 依赖解析器](#53-resolver-依赖解析器)
   - 5.4 [Repository 仓库体系](#54-repository-仓库体系)
   - 5.5 [Store 本地存储](#55-store-本地存储)
   - 5.6 [Installer 安装器](#56-installer-安装器)
   - 5.7 [Lock 锁文件](#57-lock-锁文件)
   - 5.8 [Builder 构建器](#58-builder-构建器)
   - 5.9 [Distribution 数据模型](#59-distribution-数据模型)
   - 5.10 [Version 版本引擎](#510-version-版本引擎)
   - 5.11 [Ledger 账本](#511-ledger-账本)
   - 5.12 [HTTP 网络层](#512-http-网络层)
   - 5.13 [NativeLib 本地库探测](#513-nativelib-本地库探测)
   - 5.14 [辅助模块](#514-辅助模块)
6. [Client Roles 体系](#6-client-roles-体系)
7. [安装流程时序图](#7-安装流程时序图)
8. [关键数据结构](#8-关键数据结构)
9. [事务与原子性设计](#9-事务与原子性设计)
10. [并发保护机制](#10-并发保护机制)
11. [外部依赖](#11-外部依赖)
12. [环境变量速查](#12-环境变量速查)
13. [设计哲学与历史演进](#13-设计哲学与历史演进)
14. [已知限制与硬伤](#14-已知限制与硬伤)

---

## 1. 项目概述

**RakuPM** 是一个用 Raku 语言编写的教学用包管理器，版本号 0.88.2。它的设计参考了 `zef`（Raku 生态事实上的标准包管理器）以及 Cargo、Nix 等成熟工具，实现了一套完整的包管理生命周期：

| 能力 | 说明 |
|------|------|
| 多索引仓库 | 同时挂多个生态索引（zef / rea / cpan）+ 本地目录仓库，候选合并后挑最高版本 |
| 依赖解析 | 递归解析 + 版本约束筛选 + 冲突检测 + 拓扑排序 + 循环依赖容错 |
| 内容寻址存储 | store 目录按 `name/version` 组织，带指纹校验（MD5） |
| 原子安装 | 整树暂存 → 全链通过后一次性晋升，支持世代回滚 |
| 锁文件 | 项目级 `raku-pm.lock`（仿 Cargo.lock），可提交进版本库实现可复现安装 |
| 单后端 HTTP | `HTTP::Tinyish`（底层系统 curl），带指数退避重试 + TTL 索引缓存 |
| 跨系统本地库探测 | :from<native> 在 Linux/macOS/Windows 上自动映射逻辑名到真实库文件 |
| 自举升级 | 两阶段自举，新版代码自己装自己 |
| 跨进程文件锁 | flock 互斥，防并发写坏 store / 账本 / site |

### 目标用户

- Raku 语言学习者：理解包管理器内部原理
- Raku 生态开发者：日常依赖管理工具
- 开源贡献者：项目结构清晰、注释详尽、测试覆盖度高

---

## 2. 目录结构

```
raku-pm/
├── bin/
│   └── raku-pm.raku          # 薄壳入口（仅 13 行），转交 RakuPM::CLI
├── lib/RakuPM/
│   ├── CLI.rakumod            # 命令行解析 + 派发（核心入口）
│   ├── Client.rakumod         # 编排器（does 5 个 Role）
│   ├── Client/
│   │   ├── SelfManager.rakumod    # 自装/自升/自删
│   │   ├── Tester.rakumod         # 测试执行
│   │   ├── Git.rakumod            # git URL 安装
│   │   ├── Query.rakumod          # 查询命令（installed / search / depends…）
│   │   └── Flusher.rakumod        # 清理命令（clean / gc / flush）
│   ├── Resolver.rakumod       # 依赖解析器
│   ├── Repository.rakumod     # 仓库抽象 role
│   ├── Repository/
│   │   ├── Ecosystem.rakumod   # 远程 JSON 生态索引
│   │   ├── Local.rakumod      # 本地目录仓库
│   │   └── Matching.rakumod   # 匹配/打分策略
│   ├── Repositories.rakumod   # 仓库列表管理（持久化配置）
│   ├── Store.rakumod          # 包的本地存储
│   ├── Installer.rakumod     # 激活到 CUR::Installation
│   ├── Installer/
│   │   ├── Generations.rakumod       # 世代回滚
│   │   └── ShellTemplates.rakumod   # bash / .bat / .ps1 wrapper 模板
│   ├── Lock.rakumod          # 锁文件（raku-pm.lock）
│   ├── Builder.rakumod       # 构建阶段（Build.pm / META6 builder）
│   ├── Distribution.rakumod  # 发行版数据模型
│   ├── Version.rakumod       # 语义化版本引擎
│   ├── InstallOptions.rakumod # 安装选项载体（不可变，with() 返回副本）
│   ├── Ledger.rakumod        # installed.json 账本（唯一读写入口）
│   ├── FileLock.rakumod      # 跨进程 flock
│   ├── HTTP.rakumod          # 网络层门面
│   ├── HTTP/
│   │   ├── Backend.rakumod     # HTTP 后端角色
│   │   └── Tinyish.rakumod     # HTTP::Tinyish 适配器
│   ├── NativeLib.rakumod     # 跨系统本地库探测
│   ├── Platform.rakumod      # 平台识别 & 路径处理
│   ├── Prefix.rakumod        # 安装前缀解析
│   ├── Net.rakumod           # 离线模式开关
│   ├── Spec.rakumod          # 规格串解析（Foo:ver<1.2.3>）
│   ├── Fs.rakumod            # 文件系统工具（安全拷贝/递归/路径净化）
│   ├── MD5.rakumod           # 内容指纹
│   ├── UI.rakumod            # 终端展示层（色彩/表格）
│   ├── Help.rakumod          # 帮助文本生成
│   ├── CliSpec.rakumod       # 命令元数据（唯一事实来源）
│   ├── CliCheck.rakumod      # 冷启动自检（RAKULIB 遮蔽）
│   ├── Message.rakumod       # 用户面消息与退出码
│   ├── Cleaner.rakumod       # 清理逻辑（被 Client::Flusher 使用）
│   └── Author.rakumod        # 作者侧命令（scaffold / bump / publish）
├── repo/                      # 内置的本地目录仓库模板
│   ├── HTTP-Client/
│   ├── JSON/
│   ├── JSON2/
│   └── Web-App/
├── t/                         # 测试文件（约 100 个 .t 文件）
├── tools/                     # 开发工具
│   ├── run-suite.raku         # 统一测试门禁
│   ├── check-named-args.raku  # 具名实参检查
│   ├── install-hooks.raku     # git 提交钩子
│   └── NamedArgCheck.rakumod
└── META6.json                 # 项目元数据
```

---

## 3. 整体架构

### 3.1 分层设计（仿 zef）

```
┌─────────────────────────────────────────────────────────────┐
│                    bin/raku-pm.raku                          │
│                   （薄壳，转交 RakuPM::CLI）                    │
└──────────────────────────┬──────────────────────────────────┘
                           │
┌──────────────────────────▼──────────────────────────────────┐
│                  RakuPM::CLI（命令行解析）                     │
│  · 早期 exit 路径：version / help / 作者侧命令                  │
│  · 惰性 require 重模块图：Client 仅在需要时加载                  │
│  · 旗标白名单校验 + 别名归一化                                    │
└──────────────────────────┬──────────────────────────────────┘
                           │
┌──────────────────────────▼──────────────────────────────────┐
│              RakuPM::Client（编排器）                          │
│  does SelfManager / Tester / Git / Query / Flusher            │
│                                                               │
│  完整安装流：resolve → build → store → test → install → lock  │
└──────┬───────────┬──────────┬──────────┬───────────┬────────┘
       │           │          │          │           │
┌──────▼───┐ ┌─────▼────┐ ┌──▼──────┐ ┌─▼───────┐ ┌─▼──────┐
│ Resolver │ │ Builder  │ │ Store   │ │Installer│ │  Lock  │
│          │ │          │ │         │ │         │ │        │
│ 依赖解析  │ │ 构建阶段   │ │ 内容寻址  │ │ CUR激活  │ │ 锁文件  │
│ 拓扑排序  │ │ Build.pm │ │ MD5指纹 │ │ 世代回滚  │ │ 可复现  │
└──────┬───┘ └──────────┘ └─────────┘ └─────────┘ └────────┘
       │
┌──────▼────────────────────────────────────────────────────┐
│          RakuPM::Repositories（仓库列表）                     │
│                                                               │
│   ┌──────────────┐  ┌──────────────┐  ┌──────────────────┐  │
│   │  Ecosystem   │  │  Ecosystem   │  │      Local       │  │
│   │   (zef)      │  │    (rea)     │  │  (本地目录)       │  │
│   │ HTTP + JSON  │  │ HTTP + JSON  │  │   IO::Path 扫描   │  │
│   └──────────────┘  └──────────────┘  └──────────────────┘  │
└──────────────────────────────────────────────────────────────┘
```

### 3.2 核心设计原则

| 原则 | 体现 |
|------|------|
| **职责单一** | 每个模块只管一件事：Version 不碰 HTTP，Store 不解析依赖 |
| **不可变选项对象** | InstallOptions.with() 返回副本，防止链上串味 |
| **零依赖轻模块** | Spec / Prefix / Net / Platform 等不拖 Client 模块图，冷启动友好 |
| **惰性加载** | CLI 在需要时才 require Client；version / help 不加载整条模块图 |
| **统一事实来源** | 账本格式收敛进 Ledger；仓库配置收敛进 Repositories；命令元数据收敛进 CliSpec |
| **防御性编程** | 到处都是 `.defined` / `try` / `//` / `.Bool` 守卫；META6.json 类型不匹配时给人话报错 |
| **显式退出点** | CLI 在命令分支里及时 exit，避免继续走到不需要的逻辑 |

---

## 4. 运行方式

### 4.1 安装 RakuPM

```bash
# 用 zef 安装
zef install RakuPM

# 或从源码直接运行
git clone https://gitee.com/skyter10086/raku-pm.git
cd raku-pm
export RAKUPM_TARGET=~/.raku-pm
export RAKULIB="inst#$RAKUPM_TARGET/site"
raku bin/raku-pm.raku version
```

### 4.2 开发模式

```bash
# 克隆仓库后，直接把 lib/ 加进 RAKULIB
export RAKULIB="file#$PWD/lib;inst#$PWD/site"
raku bin/raku-pm.raku version

# 运行测试
cd raku-pm
raku tools/run-suite.raku --no-xt     # 只跑 t/
raku tools/run-suite.raku             # 全门禁（文档纪律 + 具名实参 + t/ + xt/）
raku tools/run-suite.raku --filter=install --jobs=4

# 提交前检查（同一份门禁）
raku bin/raku-pm.raku preflight
```

### 4.3 安装前缀与 RAKULIB

安装前缀优先级：

```
--target=<路径>   # 命令行显式指定
   ↓
RAKUPM_TARGET     # 环境变量
   ↓
~/.raku-pm        # 默认值
```

运行期 RAKULIB 必须包含：

```
RAKULIB="inst#$RAKUPM_TARGET/site"
```

`inst#` 前缀必须写——告诉 Rakudo 按 `CompUnit::Repository::Installation` 解析目录，多版本元数据才能生效。`raku-pm env` 会打印完整的 RAKULIB + PATH 设置。

### 4.4 常用命令速查

```bash
raku-pm install JSON::Fast                       # 安装包
raku-pm install 'DBIish:ver<0.6+>:auth<zef:...>'  # 带版本约束
raku-pm install https://github.com/foo/bar.git  # 从 git URL 安装
raku-pm install .                                # 从本地目录安装
raku-pm upgrade                                  # 升级全部
raku-pm upgrade DBIish --version=0.6.8           # 升级/降级指定版本
raku-pm uninstall JSON::Fast                     # 卸载
raku-pm reinstall DBIish                        # 重装
raku-pm installed                               # 列出已装
raku-pm depends DBIish                          # 正向依赖树
raku-pm rdepends DBIish                         # 反向依赖树
raku-pm why JSON::Fast                          # 依赖解析诊断
raku-pm search json                             # 搜索
raku-pm native sqlite3 --installed              # 本地库探测
raku-pm verify --content                        # 完整性校验
raku-pm generations                             # 世代列表
raku-pm rollback 3                              # 回滚到指定世代
raku-pm doctor                                  # 一次性体检
raku-pm help                                    # 帮助
raku-pm help install                            # 命令详情
raku-pm completions bash                        # 生成 shell 补全
```

---

## 5. 核心模块详解

### 5.1 CLI 入口层

**文件**：[CLI.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/CLI.rakumod)

**职责**：命令行解析 + 命令派发。整个 CLI 逻辑都在这个 900+ 行模块里（薄壳入口只有 13 行）。

**冷启动优化**：模块顶部只 `use` 轻量模块（Spec / Prefix / Net / Platform / UI / CliSpec / Message）—— 全部零依赖、无 HTTP、无 Store、无 Resolver。重模块 Client 只在需要时 `require`。效果：

| 场景 | 编译成本 |
|------|----------|
| `raku-pm version` / `raku-pm help` | ~0.1s（无模块图） |
| `raku-pm install Foo` | ~3s（加载整条模块图） |

**关键流程**：

```
run-cli(*@args, *%early)
  │
  ├─ check-rakulib-shadowing()     ← H11 冷启动自检
  ├─ ui-set-rich()                 ← --no-color 提前生效
  ├─ 参数解析（位置参数 + --flag / --flag=value）
  ├─ 别名归一化（i → install, rm → remove 等）
  ├─ 白名单校验（未知旗标报错）
  │
  ├─ 作者侧命令（refresh/new/check/dist/bump/login/logout/publish）
  │     └─ 惰性 require RakuPM::Author，exit 0
  │
  ├─ 仓库管理命令（repos add/remove/update/list）
  │
  ├─ install / upgrade / uninstall / reinstall
  │     ├─ resolve :lock-path / :target / :promote-bin / :offline
  │     ├─ require RakuPM::Client → new(...)
  │     ├─ guarded { $client.install(...) }  ← with-write-lock 跨进程锁
  │     └─ exit
  │
  └─ ...其余命令
```

**关键子模块**：

| 模块 | 职责 | 依赖 |
|------|------|------|
| [CliSpec](file:///c:/Users/Admin/raku-pm/lib/RakuPM/CliSpec.rakumod) | 命令元数据：旗标/别名/分组/补全。`allowed-flags()` / `common-flags()` / `canonical-command()` 的唯一事实来源 | 零 |
| [CliCheck](file:///c:/Users/Admin/raku-pm/lib/RakuPM/CliCheck.rakumod) | 冷启动自检 `check-rakulib-shadowing()`：链上若有多个不同版本的 RakuPM 则警告 | 零 |
| [CliSpec](file:///c:/Users/Admin/raku-pm/lib/RakuPM/CliSpec.rakumod) | 命令旗标白名单 | 零 |
| [Help](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Help.rakumod) | 帮助文本渲染（`help-summary` / `help-command` / `help-all` / `help-group`），CLI 里 `require` 按需加载 | 零 |
| [UI](file:///c:/Users/Admin/raku-pm/lib/RakuPM/UI.rakumod) | 终端展示层：色彩（`ui-set-rich` / `ui-colorize`）、表格、横幅 | 零 |
| [Message](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Message.rakumod) | 用户面消息与退出码的唯一出口：`msg-error` / `msg-hint` / `msg-success` / `usage-die` | 零 |

---

### 5.2 Client 编排器

**文件**：[Client.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Client.rakumod)

**职责**：编排核心。自身不干活，按顺序调用 Resolver / Builder / Store / Installer / Lock。

**类定义**：

```raku
unit class RakuPM::Client
    does RakuPM::Client::SelfManager
    does RakuPM::Client::Tester
    does RakuPM::Client::Git
    does RakuPM::Client::Query
    does RakuPM::Client::Flusher;
```

**核心属性**：

| 属性 | 类型 | 说明 |
|------|------|------|
| `$.repos` | `RakuPM::Repository @` | 仓库数组（可同时挂多个生态索引 + 本地目录） |
| `$.repositories` | `RakuPM::Repositories` | 仓库列表管理器（持久化配置） |
| `$.target` | `IO::Path` | 安装根目录，如 `~/.raku-pm` |
| `$.store-root` | `IO::Path` | 包存储目录 `<target>/store` |
| `$.lock-path` | `IO::Path` | 锁文件路径（默认 `$CWD/raku-pm.lock`，项目级） |
| `$.store` | `RakuPM::Store` | 包存储实例 |
| `$.installer` | `RakuPM::Installer` | CUR::Installation 激活器 |
| `$.builder` | `RakuPM::Builder` | 构建器 |
| `$.lock` | `RakuPM::Lock` | 锁文件管理器 |
| `$.promote-bin` | `Bool` | 装完是否复制 wrapper 进全局 site/bin |
| `%!git-seen` | `SetHash` | git URL 依赖去重守卫 |

**关键方法链**：

```
method install($module, $constraint, :%pins, ...)
  │
  ├─ $opts = RakuPM::InstallOptions.new(...)   # 7 个布尔开关 → 一个对象
  ├─ !dep-satisfied($module, $effective)       # 已装 → 跳过（--force 覆盖）
  ├─ self!resolve(...)                          # 依赖解析
  │     └─ RakuPM::Resolver.resolve-all
  ├─ $!lock.enforce(@order) if $opts.locked    # --locked 严格校验
  ├─ !check-native-libs(@order)                # :from<native> 探测
  ├─ self!install-chain(@order, ...)           # 逐包落地（事务化）
  │     │
  │     ├─ $!installer.begin-transaction()
  │     │
  │     ├─ for @order -> $dist {
  │     │     ├─ is-installed? → 跳过 + !record-installed-to-lock
  │     │     ├─ !needs-readmit? → 重新入库
  │     │     ├─ !build-phase
  │     │     │     └─ $!builder.run → Store.put(build-facts)
  │     │     ├─ $!store.put($dist, $source)    # 内容寻址存储
  │     │     ├─ $!installer.install-pending(...)  # 暂存 CUR
  │     │     └─ !run-tests(...)                 # 在暂存 CUR 上跑测试
  │     │   }
  │     │
  │     ├─ 全过 → $!installer.promote-pending  # 原子晋升到真实 CUR
  │     ├─ 失败 → rollback-transaction
  │     └─ commit-transaction
  │
  └─ $!lock.write(@order)                      # 写锁文件
```

---

### 5.3 Resolver 依赖解析器

**文件**：[Resolver.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Resolver.rakumod)

**职责**：包管理器的灵魂。给定根模块集合，输出拓扑排序后的 `RakuPM::Distribution` 列表。

**核心算法**：

```
resolve-all(@specs)
  │
  ├─ for @specs -> %spec { !resolve-one($module, $constraint, $auth) }
  │     │
  │     ├─ is-compiler? (Rakudo/Raku) → 核对版本 → return
  │     ├─ is-core-module? (Test) → return
  │     ├─ 钉版覆盖 → constraint = "= $pinned"
  │     ├─ 已选且满足? → return
  │     ├─ 已选不满足? → retry-with-intersection → !die-conflict
  │     ├─ 栈中（循环） → 记 cycles → return
  │     ├─ !find-best($module, $constraint, $auth)
  │     │     └─ !candidates-sorted → 排序：同名正主优先 → 版本降序
  │     │     └─ !materialize-first → 逐仓库 fetch-distribution
  │     ├─ 入栈 + 标记 chosen
  │     └─ for $dist.depends { !resolve-one(...) }  # 递归
  │
  └─ !topo-sort → Kahn 算法
       └─ 循环依赖兜底：按名字排序补进结果
```

**关键状态**：

| 属性 | 类型 | 说明 |
|------|------|------|
| `%!chosen` | `Hash` | 模块名 → 选中的 Distribution |
| `%!chosen-repo` | `Hash` | 模块名 → 来源仓库 id |
| `%!wanted` | `Hash` | 模块名 → [{ requester, version }] —— 冲突报错用 |
| `@!stack` | `Array` | 递归栈（检测环） |
| `@!cycles` | `List` | 发现的循环依赖 |
| `%!pins` | `Hash` | 用户 `--pin` 钉版表 |
| `%!last-conflict` | `Hash` | 最近一次冲突的结构化记录（`why` 命令共享） |

**版本挑选策略**（`!candidates-sorted`）：

```
同名正主优先  (发行版名 == 模块名 → score 1 否则 0)
       ↓
版本降序  (semver key 比较，不是字符串 cmp)
       ↓
名字字典序  (保证结果稳定可复现)
```

**多约束求交集**（`!find-best-satisfying-all`）：

这是一个重要的设计决策。当 A 要求 `Foo:ver<*>`、B 要求 `Foo:ver<0.0.24>` 时，解析器先给 A 挑了最新的 0.0.25，看起来冲突。但 0.0.24 同样满足 `*`—— 交集非空，改选 0.0.24 即可。只有当所有约束确实无解时才 `!die-conflict`。

**特殊处理**：

| 场景 | 处理 |
|------|------|
| 编译器版本（Rakudo:ver<2026.07>） | 不装，核对当前 `$*RAKU.compiler.version` 是否满足 |
| 核心模块（Test） | 不装，随 Rakudo 一起发布 |
| 发行版名与依赖名相同（NativeLibs provides NativeLibs） | 所有版本都算提供 |
| provides 随版本变化（DBIish 0.6.8 vs NativeLibs） | `versions-providing` 逐个版本检查 |

**`why` 诊断**（`explain-all`）：

与 `resolve-all` 共用同一套状态，但不 die——冲突时把信息存进 `%!last-conflict` 并返回 `ok=False`。调用方（Client::Query）把「谁要求什么版本、候选淘汰原因」友好地展示给用户。

---

### 5.4 Repository 仓库体系

**抽象 role**：[Repository.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Repository.rakumod)

所有仓库实现这个 role，核心接口：

```raku
method find-providers(Str $module --> List)           # 模块名 → 发行版名列表
method all-distributions(--> List)                    # 所有发行版名
method available-versions(Str $name --> List)         # 发行版 → 可用版本列表
method versions-providing(Str $module, Str $dist --> List)  # 某发行版中真的提供 $module 的版本
method fetch-distribution(Str $name, Str $version --> RakuPM::Distribution)  # 物化
method source-dir-for(Str $name, Str $version --> IO::Path)  # 本地源码目录
method id(--> Str)                                    # 仓库唯一标识（日志用）
```

#### 5.4.1 Ecosystem — 远程生态索引

**文件**：[Ecosystem.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Repository/Ecosystem.rakumod)

**数据源**：JSON 数组（如 `https://360.zef.pm`），每条一行发行版记录。

**索引缓存**：

```
cache-root/
├── index-<host>.json        # 完整索引（TTL 刷新）
└── dist/<name>/<version>/   # 下载并解压的源码
```

**进程内索引**（`%!by-nv` + `%!provides`）：O(1) 查询，只加载一次。

**关键实现**：

```raku
has %!by-nv;      # name => version => row     （O(1) 按名+版本定位）
has %!provides;   # module => [dist-names]     （O(1) 反向查 provides）
has @!rows;       # 全行视图（供 search 遍历）
has Bool $.degraded;  # 本次索引是否走了降级路径（过期缓存/拉取失败）
```

**离线模式**（`RAKUPM_OFFLINE=1`）：HTTP 层直接拒绝出站请求，Ecosystem 构造时跳过拉取、只扫已有缓存。

#### 5.4.2 Local — 本地目录仓库

**文件**：[Local.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Repository/Local.rakumod)

**扫描逻辑**：root 下每个子目录若含 `META6.json` 即视为一个发行版。进程内索引 `%!idx-cache`，`refresh()` 清缓存重扫。

#### 5.4.3 Repositories — 仓库列表管理

**文件**：[Repositories.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Repositories.rakumod)

**配置来源优先级**（高 → 低）：

```
<target>/repositories.json     ← repos add/remove 持久化
   ↓
RAKUPM_ECOSYSTEM 环境变量      ← 逗号/分号分隔多个 URL
   ↓
默认：zef + cpan + rea + 本地 $RAKUPM_REPO
```

**内置别名**：

| 别名 | URL | 收录量 |
|------|-----|--------|
| `zef` | `https://360.zef.pm` | ~8k，当前版本 |
| `rea` | `https://raw.githubusercontent.com/Raku/REA/main/META.json` | ~15k，含历史版本 |
| `cpan` | `.../ugexe/Perl6-ecosystems/master/cpan1.json` | ~2k，CPAN Perl6 模块 |
| `p6c` | `.../ugexe/Perl6-ecosystems/master/p6c1.json` | 旧生态存档 |

#### 5.4.4 Matching — 匹配打分

**文件**：[Matching.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Repository/Matching.rakumod)

三种匹配层级（search 命令用）：

| 方法 | 场景 | 打分 |
|------|------|------|
| `match-exact` | 模块名精确匹配 | 最高 |
| `match-score` | 关键词匹配（包含/前缀） | 中 |
| `match-any` | 宽松匹配 | 最低 |

---

### 5.5 Store 本地存储

**文件**：[Store.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Store.rakumod)

**目录布局**：

```
<target>/store/
└── <发行版名>/
    └── <版本>/
        ├── META.json          # 我们内部的索引元数据（provides=Array，depends=平铺 Hash）
        ├── META6.json         # Raku 标准格式（CUR::Installation 消费）
        ├── lib/               # 源码
        ├── resources/         # 资源文件
        ├── .sha1              # 内容指纹（MD5）
        └── build.json         # 构建事实旁车
```

**关键方法**：

| 方法 | 说明 |
|------|------|
| `path-for($name, $version)` | 安全路径拼接，两个分量都经 `path-component()` 净化 |
| `has($name, $version)` | 检查某版本是否已在 store（查 META.json 存在） |
| `put($dist, $source, :%build)` | 物化：源码目录 → store 条目，返回 MD5 指纹 |
| `verify($name, $version)` | 完整性校验：重新计算 MD5 与 `.sha1` 比对 |
| `needs-readmit($name, $version, :$dist)` | 老格式检测（缺标准 META6.json / resources 为空） |
| `cached-versions($name)` | 某发行版在 store 里的所有版本 |
| `effective-provides($name, $version)` | 读标准 META6.json 的 provides（判断幽灵安装的入口） |

**安全加固（0.87.0）**：name 和 version 两个分量都经 `RakuPM::Fs.path-component()` 净化（之前只做了 `subst('::','-')`，没处理 `..` / `/` / `\`），`path-for` 之后再 `assert-under` 二次断言落点必须在 store 根内。

**META.json vs META6.json**：第三方包永远只有 Raku 标准的 `META6.json`（0.37.0 起不再回退 META.json）。store 内部另写一份简化的 `META.json` 仅用于反查（provides 是 Array 而不是 Hash，depends 是平铺的）。两份格式都由 `Distribution.from-meta-file` 统一解析。

---

### 5.6 Installer 安装器

**文件**：[Installer.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Installer.rakumod)

**核心职责**：把 store 里的包"激活"到 Raku 能 `use` 到的地方——也就是 `CompUnit::Repository::Installation`（CUR::Installation，zef 装包用的官方机制）。

**为什么不简单复制 lib/**：平铺目录没有版本元数据，`use Foo:ver<1.2.3>` 的版本约束会被静默跳过（Raku 把 2.0.0 装进 `lib/`，写 `:ver<1.1.0>` 却加载了 2.0.0）。CUR::Installation 按发行版存元数据，多版本可并存，版本约束由 Rakudo 自己解析。

**关键属性**：

| 属性 | 说明 |
|------|------|
| `$!cur` | 真实 CUR（惰性创建） |
| `$!ledger` | `RakuPM::Ledger`（installed.json 唯一读写入口） |
| `$!gens` | `RakuPM::Installer::Generations`（世代管理） |
| `$!pending` | 暂存 CUR（整树事务化） |
| `$!pending-spec` | 暂存 CUR 的 `inst#` 前缀串 |
| `@!pending` | 暂存清单：`[{ dist, source }]` |
| `$!tx-depth` | 事务嵌套深度（>1 表示内层复用外层事务） |

**整树事务化设计**：

```
安装链开始
  │
  ├─ begin-transaction()    ← 开暂存 CUR（target/stage/pending）
  │
  ├─ for @order -> $dist {
  │     ├─ build → Store.put
  │     ├─ install-pending  ← 装进暂存 CUR（不碰真实 site）
  │     └─ run-tests        ← 测试从暂存 CUR 加载（新依赖可用）
  │   }
  │
  ├─ 全过 → promote-pending   ← 逐包正式 install 到真实 CUR + 账本 + bin
  │     └─ cleanup-stage-all
  │
  └─ 失败 → discard-pending + rollback-transaction
           ← 真实 CUR 自始未被触碰，回滚只是清理 + 恢复账本
```

**关键接口**：

| 方法 | 说明 |
|------|------|
| `install($dist, :$source, :$reason)` | 从 store 激活到真实 CUR，更新账本 + 安装 bin |
| `uninstall($name, :$version, :$opts)` | 从 CUR 摘掉某版本，更新账本 |
| `raku-lib-spec()` | `inst#<target>/site`（用户要加进 RAKULIB 的串） |
| `pending-lib-spec()` | 暂存 CUR 的 `inst#` 前缀（构建/测试期间作为独立 -I 注入） |
| `global-site-bin-dir()` | 全局 zef site/bin（排除 raku-pm 自己的 site） |
| `promote-to-site-bin()` | 把 wrapper 复制进全局 site/bin |
| `ensure-bin-entry($base)` | 入口体检：接管 zef/CUR 时代留下的遮蔽 .exe |
| `rollback-to($id)` | 世代回滚：卸载多余 + 从 store 装回缺失 |
| `consistency-issues()` | 账本/CUR/store/resources 四者一致性检查 |

**bin wrapper 设计**：

自装 RakuPM 自身时生成「自包含 wrapper」（三个平台），hardcode 目标绝对路径，不依赖软链解析、不依赖 `$*PROGRAM.parent(2)` 推 `lib/` 位置。

| 平台 | 文件 | 入口 |
|------|------|------|
| bash | `target/bin/raku-pm` | 运行时探测最新版本 + export RAKULIB |
| Windows .bat | `target/bin/raku-pm.bat` | cmd 入口，写死本次版本 |
| Windows .ps1 | `target/bin/raku-pm.ps1` | PowerShell 入口（用户需把 .ps1 加进 PATHEXT） |

**原生包的 precompile 问题**：

`CUR::Installation.install(:precompile(False))` —— 安装期跳过预编译，让模块在用户首次 `use` 时懒预编译。原因：native 包 `use NativeCall` 在预编译期因 core 不在仓库链上会崩溃。zef 把目标 CUR 注册进链所以能预编译，这里退一步用懒预编译，效果等价。

---

### 5.7 Lock 锁文件

**文件**：[Lock.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Lock.rakumod)

**为什么需要**：META6.json 里写的是范围约束（`JSON >= 1.0.0`），同一个约束今天解析出 1.0.0，明天仓库出了 1.5.0 就解析出 1.5.0。锁文件把某次解析的精确结果钉死，换机器/换时间装出一模一样的依赖闭包。

**锁文件格式**（仿 Cargo.lock）：

```json
{
  "version": 1,
  "generated-at": "2026-09-23T12:34:56Z",
  "entries": [
    {
      "name": "JSON::Fast",
      "version": "0.12",
      "auth": "zef:marcel",
      "digest": "f34d14...",
      "depends": ["JSON::Fast"],
      "native-libs": []
    }
  ]
}
```

**锁文件位置**：默认 `$CWD/raku-pm.lock`（项目级，可提交进版本库），可用 `--lock-file=<路径>` 指定。与安装前缀（`--target`）解耦：锁描述的是「项目的依赖闭包」，包装在哪个前缀里共享。

**关键方法**：

| 方法 | 说明 |
|------|------|
| `exists()` / `entries()` | 读取全部条目 |
| `write(@dists, :$store)` | 生成/更新锁 |
| `ensure-entry($dist, :$store)` | 仅补记（不覆盖已有）—— 已装跳过路径也补 |
| `remove($name)` | 删除某个包的锁定 |
| `check-against(@dists)` | 比对：锁里已有的条目版本是否漂移 |
| `enforce(@dists)` | --locked 严格模式：漂移或缺失都报错 |

**版本比较**用 `RakuPM::Version.cmp`（semver），不用字符串 `ne`—— "1.0.0" vs "1.0" 是 Same，字符串比较会误判漂移。

---

### 5.8 Builder 构建器

**文件**：[Builder.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Builder.rakumod)

**两种构建机制**（照搬 zef）：

| 机制 | META6.json 声明 | 约定 |
|------|----------------|------|
| Legacy Build | 不声明 builder | 根目录有 `Build.rakumod` / `Build.pm6` / `Build.pm`，含 `Build` 类，`build()` 返回 Bool |
| META6 builder | `"builder": "Distribution::Builder::MakeFromJSON"` | 完整类名；短名 `MakeFromJSON` 自动补前缀 |

**构建事实**（`facts()` → store 的 `build.json` 旁车）：

| 字段 | 说明 |
|------|------|
| `mode` | `built` / `skipped-no-build` / `not-needed` / `not-recorded` |
| `needed` | 本次构建前是否检测到需要 |
| `ran` / `ok` | 是否真的跑了，成败 |
| `builder` | 完整类名（有声明时） |
| `file` | 实际用到的 Build 文件名（Legacy 时） |

**为什么要记事实**：Store 只把磁盘上真实存在的 resources 写进 META6.json（声明了却找不到会让 CUR::Installation 装不上），于是「构建没跑成功 → 资源没生成」在元数据里被静默剔除。单独记一份，事后 `raku-pm verify` / Installer 的 `consistency-issues()` 能区分这四种情形。

---

### 5.9 Distribution 数据模型

**文件**：[Distribution.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Distribution.rakumod)

一个发行版 = 名字 + 版本 + 作者 + 提供的模块 + 依赖。对应 META6.json 的概念。

**属性**：

| 属性 | 类型 | 说明 |
|------|------|------|
| `$.name` | `Str` | 发行版名，如 `RakuPM::JSON`（必填） |
| `$.version` | `Str` | semver，如 `1.2.3`（必填） |
| `$.auth` | `Str` | 作者标识，如 `github:someone` |
| `@.provides` | `Array` | 提供的模块名列表（如 `['JSON::Fast']`） |
| `%!depends` | `Hash` | 运行期依赖：模块名 → 约束串 |
| `%!build-depends` | `Hash` | 构建期依赖 |
| `%!test-depends` | `Hash` | 测试期依赖 |
| `@.native-libs` | `Array` | `:from<native>` 依赖（不是 Raku 包，只探测不安装） |
| `@.external-deps` | `Array` | `:from<bin>` / `:from<Perl5>`（外部命令） |
| `@.git-deps` | `Array` | git URL 形式的依赖（如 `git://...`） |
| `@.resources` | `Array` | 资源文件（`%?RESOURCES` 取的那批） |
| `$.builder` | `Str` | META6 builder 类名 |
| `$.description` | `Str` | 一句话描述 |

**from-meta-file** 同时支持两种格式：
1. 简化 META.json（provides=Array，depends=平铺 Hash）
2. Raku 标准 META6.json（provides=Hash{name=>path}，depends={runtime:{requires:[...]}}）

**类型安全的元数据解析**（0.88.1 修复）：name / version / description / builder 走 `!meta-str`——类型不对或缺字段时给人话报错，而不是把裸的 Raku 内部 `Type check failed` 甩给用户。

---

### 5.10 Version 版本引擎

**文件**：[Version.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Version.rakumod)

支持的约束格式：

| 格式 | 示例 | 说明 |
|------|------|------|
| 精确 | `1.2.3` | 单版本 |
| 范围 | `>= 1.0`、`>1.0`、`<=2.0` | 操作符 + 版本 |
| 区间 | `>=1.0, <2.0` | 逗号分隔多个约束，全部满足 |
| 任意 | `*` 或空串 | 不做筛选 |
| npm 风格 | `^1.0`（兼容 ~1.2）、`~1.2` | 糖语法，展开成精确范围 |

**关键方法**：

| 方法 | 说明 |
|------|------|
| `from-string($s)` | 解析 "1.2.3" / "v0.2" / "1.0.0-alpha" |
| `satisfies($constraint)` | 某版本是否满足某约束 |
| `key()` | 数值化元组（`[major, minor, patch, prerelease-key]`），cmp / sort 用 |
| `cmp($other)` | 严格比较（semver 2.0.0 §11） |
| `pick-best($constraint, @candidates)` | 从候选里挑满足约束的最高版本 |

**预发布段比较**（0.87.3 修复）：原实现把预发布整段折成一个布尔（正式版=1，预发布=0），于是 alpha/beta/rc1 的 key 完全相同、cmp 一律判 Same——同一集合换个顺序就换答案。现在按 semver §11 规则展开成可比较结构（数字 < 字母数字标识符）。

**build metadata 剥离**（0.87.3）：`1.0.0-alpha+1` 与 `1.0.0-alpha` 优先级相同——`key()` 里先剥掉 `+` 之后的部分再比较。

---

### 5.11 Ledger 账本

**文件**：[Ledger.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Ledger.rakumod)

installed.json 的唯一读写入口。原来 Installer / Client / Cleaner 三方直接读写，同一套样板复制 6 处。收敛后所有读改写只经过 `entries / save / modify / modify-existing / remove`。

**条目格式**：

```json
[
  {
    "name": "JSON::Fast",
    "version": "0.12",
    "provides": ["JSON::Fast"],
    "reason": "explicit",
    "auth": "zef:marcel",
    "source": "",
    "versions": ["0.12"]
  }
]
```

| 字段 | 说明 |
|------|------|
| `reason` | `explicit`（用户点名要的）/ `dependency`（依赖拉进来的）—— autoremove 回收判断 |
| `versions` | 镜像 CUR 的当前激活集 |
| `source` | 源码目录（git clone / 本地目录安装）—— 供 `raku-pm installed` 提示、重装定位 |

**关键方法**：

| 方法 | 说明 |
|------|------|
| `entries()` | 读全部条目（损坏时报人话错） |
| `save(@entries)` | 覆盖写（统一 `:sorted-keys`） |
| `modify-existing($name, &fn)` | 读-改-写（upsert 不存在则创建空 Hash 修改） |
| `remove($name)` | 删除条目 |
| `versions-of(%e)` | 条目里的全部版本，按 semver 排序 |

---

### 5.12 HTTP 网络层

**文件**：[HTTP.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/HTTP.rakumod)

**设计目标**：单后端 + 韧性。0.82.0 起移除了纯 Raku HTTP::Tiny 兜底 + 可插拔注册表——那份"插件化"对单机教学场景收益低、维护面大。

**架构**：

```
RakuPM::HTTP（门面）
  │
  ├─ !with-retry()          ← 指数退避 + 抖动，最后一击失败才抛
  │
  ├─ get($url, :$etag)      ← 条件 GET（索引缓存 TTL）
  ├─ get-raw($url)          ← 原始字节
  ├─ post-json($url, :$body) ← JSON POST（publish）
  │
  └─ $!backend（默认 HTTP::Tinyish）
       │
       └─ RakuPM::HTTP::Tinyish   ← 适配器，底层是系统 curl
            │
            └─ HTTP::Tinyish       ← 外部依赖（zef install RakuPM 时一并装）
```

**关键实现**：

| 关注点 | 说明 |
|--------|------|
| 代理 | 从 `HTTPS_PROXY` / `HTTP_PROXY`（及小写）读取，或构造时 `:$proxy` |
| 重试 | 默认 3 次，退避 1s 起步，`base*2**i + 抖动` |
| 超时 | 单次请求默认 120s，可 `:$max-time` 覆写 |
| 调试 | `RAKUPM_HTTP_DEBUG=1` 或构造时 `:$debug` |
| 离线 | `RAKUPM_OFFLINE=1` 由 `RakuPM::Net.offline()` 统一门控 |

---

### 5.13 NativeLib 本地库探测

**文件**：[NativeLib.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/NativeLib.rakumod)

META6.json 的 `:from<native>` 只写逻辑名（`sqlite3`），各系统真实文件名不同：

| 逻辑名 | Linux | macOS | Windows |
|--------|-------|-------|---------|
| sqlite3 | `libsqlite3.so` | `libsqlite3.dylib` | `sqlite3.dll` |

**三件事**：
1. 逻辑名 → 本系统真实文件名（已知库查表，未知库走通用命名规则）
2. 本系统的库搜索路径
3. 探测是否已安装 + 没装时的安装命令（Linux 还细分发行版）

**运行时 native lib 扫描**：除了 META6 声明的 `:from<native>`，还要扫描 `source/` 下的 `.rakumod` 文件找 `is native('sqlite3')` 声明—— 这部分静态扫描看不到。逐行扫描器要跳过 heredoc 正文（heredoc 里的 `=` 开头行被误判成 POD 缩写块）。

---

### 5.14 辅助模块

| 模块 | 职责 |
|------|------|
| [Platform.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Platform.rakumod) | `is-windows()` / `resolve-os()` / `os-label()` / `native-path()`（Git Bash 路径 `/c/Users/foo` → Windows `C:\Users\foo`） / `pick-command-file()` |
| [Prefix.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Prefix.rakumod) | 安装前缀解析：`resolve(:flag, :env)` → IO::Path；`default-promote-bin()`（默认前缀 True，自定义 False） |
| [Net.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Net.rakumod) | `offline()` 统一门控（`RAKUPM_OFFLINE` / `--offline`）；`needs-network($cmd)` 区分读命令 / 写命令 / 联网命令 |
| [Spec.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Spec.rakumod) | `parse("Foo:ver<1.2.3>:auth<zef:x>")` → Hash{module, ver, auth} |
| [Fs.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Fs.rakumod) | `rm-tree()`（惰性目录句柄问题的统一实现）、`assert-under()`、`path-component()`（安全净化 `..` / `/` / `\` / `:`）、`safe-copy-dir()`、`mkdir-p()` |
| [MD5.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/MD5.rakumod) | 纯 Raku MD5 实现，`digest-of($dir)`（递归读文件算整目录指纹） |
| [UI.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/UI.rakumod) | 终端输出：`ui-set-rich()` / `ui-colorize()` / `ui-banner()` / `ui-table()`（非 TTY 自动降级） |
| [Message.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Message.rakumod) | `msg-error` / `msg-hint` / `msg-success` / `usage-die`；退出码常量 `EXIT-OK=0` / `EXIT-FAIL=1` |
| [CliCheck.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/CliCheck.rakumod) | `check-rakulib-shadowing()`：遍历 `$*REPO.repo-chain` 找多个版本的 RakuPM |
| [FileLock.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/FileLock.rakumod) | 跨进程 flock + 进程内重入引用计数 + 子进程凭证（非布尔环境变量，token 匹配） |
| [InstallOptions.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/InstallOptions.rakumod) | 7+ 个布尔开关 + pins + test-timeout + recursive + keep-store 的不可变载体 |
| [Installer::Generations.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Installer/Generations.rakumod) | 世代目录 `<target>/generations/<id>/` 的 begin / finish / list / rollback / prune |
| [Installer::ShellTemplates.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Installer/ShellTemplates.rakumod) | bash / .bat / .ps1 wrapper 模板（纯字符串函数，可单独单测） |
| [HTTP::Backend.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/HTTP/Backend.rakumod) | HTTP 后端角色（测试替身实现） |
| [HTTP::Tinyish.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/HTTP/Tinyish.rakumod) | HTTP::Tinyish 适配器（底层系统 curl） |
| [Cleaner.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Cleaner.rakumod) | 清理逻辑（被 Client::Flusher 使用） |
| [Author.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Author.rakumod) | 作者侧命令：scaffold / refresh / check / dist / bump / login / logout / publish |

---

## 6. Client Roles 体系

Client 类通过 `does` 混入 5 个 Role，每个 Role 负责一类命令：

```raku
unit class RakuPM::Client
    does RakuPM::Client::SelfManager    # 自装/自升/自删
    does RakuPM::Client::Tester         # 测试执行
    does RakuPM::Client::Git            # git URL 安装
    does RakuPM::Client::Query          # 查询命令
    does RakuPM::Client::Flusher;       # 清理命令
```

**为什么用 Role 而不是类继承**：Raku 没有 mixin，Role 是 Raku 实现 Mixin 的原生机制。5 个 Role 共同组成 Client 的完整行为，Client 本身只保留属性、TWEAK（初始化仓库/Store/Installer/Builder/Lock）、跨进程锁、以及 install 核心方法。

| Role | 职责 | 暴露的方法 |
|------|------|-----------|
| [SelfManager](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Client/SelfManager.rakumod) | `self-upgrade` / `self-remove` | `self-upgrade` / `self-remove` |
| [Tester](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Client/Tester.rakumod) | 构建 + 测试执行 | `!build-phase` / `!run-tests` / `!ensure-phase-deps` |
| [Git](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Client/Git.rakumod) | git URL / 本地目录安装 | `install-from-git` / `install-from-dir` / `!ensure-git-deps` |
| [Query](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Client/Query.rakumod) | 查询命令 | `module-version` / `show-rdepends` / `show-depends` / `search` / `show-info` / `show-why` / `installed` / `verify` / `generations` / `rollback-to` / `outdated` |
| [Flusher](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Client/Flusher.rakumod) | 清理命令 | `uninstall` / `autoremove` / `clean` / `flush` / `reconcile-installed` |

---

## 7. 安装流程时序图

```
CLI                    Client                   Resolver          Store     Installer    Lock
 │                      │                        │                 │          │           │
 │  install JSON::Fast  │                        │                 │          │           │
 │─────────────────────>│                        │                 │          │           │
 │                      │ with-write-lock        │                 │          │           │
 │                      │ (FileLock.acquire)     │                 │          │           │
 │                      │                        │                 │          │           │
 │                      │ !resolve               │                 │          │           │
 │                      │───────────────────────>│                 │          │           │
 │                      │                        │ find-best        │          │           │
 │                      │                        │  candidates-sorted│          │           │
 │                      │                        │  topo-sort       │          │           │
 │                      │<───────────────────────│                 │          │           │
 │                      │  @order [JSON::Fast, ..]│                 │          │           │
 │                      │                        │                 │          │           │
 │                      │ !install-chain         │                 │          │           │
 │                      │ begin-transaction      │                 │          │           │
 │                      │──────────────────────────────────────────────────────>          │
 │                      │                        │                 │          │ pending    │
 │                      │                        │                 │          │ created    │
 │                      │ for each $dist {       │                 │          │           │
 │                      │   !build-phase         │                 │          │           │
 │                      │──────────────────────────────────────────────────────>          │
 │                      │                        │                 │          │           │
 │                      │   Store.put            │                 │          │           │
 │                      │────────────────────────>│                 │          │           │
 │                      │                        │  解压 + 复制源码  │          │           │
 │                      │                        │  MD5 指纹计算     │          │           │
 │                      │<───────────────────────│                 │          │           │
 │                      │                        │                 │          │           │
 │                      │   install-pending      │                 │          │           │
 │                      │──────────────────────────────────────────────────────>          │
 │                      │                        │                 │          │           │
 │                      │   !run-tests           │                 │          │           │
 │                      │   (暂存 CUR 上)          │                 │          │           │
 │                      │                        │                 │          │           │
 │                      │ }                      │                 │          │           │
 │                      │                        │                 │          │           │
 │                      │ promote-pending        │                 │          │           │
 │                      │──────────────────────────────────────────────────────>          │
 │                      │                        │                 │          │           │
 │                      │                        │                 │          │ install   │
 │                      │                        │                 │          │ to real   │
 │                      │                        │                 │          │ CUR       │
 │                      │                        │                 │          │           │
 │                      │ commit-transaction     │                 │          │           │
 │                      │──────────────────────────────────────────────────────>          │
 │                      │                        │                 │          │           │
 │                      │ lock.write(@order)     │                 │          │           │
 │                      │────────────────────────────────────────────────────────────────>│
 │                      │                        │                 │          │           │
 │                      │ FileLock.release       │                 │          │           │
 │                      │                        │                 │          │           │
 │<─────────────────────│                        │                 │          │           │
```

---

## 8. 关键数据结构

### 8.1 Distribution（发行版）

```raku
RakuPM::Distribution.new(
    :name('JSON::Fast'),
    :version('0.12'),
    :auth('zef:marcel'),
    :provides(['JSON::Fast']),
    :depends({}),                   # 运行期：模块 => 约束串
    :build-depends({}),             # 构建期
    :test-depends({'Test' => '*'}), # 测试期
    :native-libs([]),
    :external-deps([]),
    :git-deps([]),
    :resources([...]),
    :builder(''),
    :description('...'),
)
```

### 8.2 InstallOptions（不可变安装选项）

```raku
RakuPM::InstallOptions.new(
    :no-test(False),
    :no-build(False),
    :no-test-deps(False),
    :no-native-check(False),
    :force(False),
    :allow-test-failure(False),
    :locked(False),
    :dry(False),
    :no-lock(False),
    :mark-explicit(True),
    :pins({ JSON::Fast => '0.11' }),   # --pin
    :test-timeout(0),                  # 0=默认
    :recursive(False),                 # uninstall/reinstall
    :keep-store(False),                # uninstall
)

# 派生新副本（不可变）
$opts.with(:mark-explicit(False))   # 用于构建依赖子链
$opts.with(:no-test-deps(True))      # 用于跳过测试依赖的场景
```

### 8.3 Lock 条目

```raku
%(
    name    => 'JSON::Fast',
    version => '0.12',
    auth    => 'zef:marcel',
    digest  => 'f34d14...',      # store.put 时的 MD5 指纹
    depends => [],               # 依赖的模块名列表（已排序）
    native-libs => [],           # :from<native> 的库名（供 `native --installed` 用）
)
```

### 8.4 Generations（世代）

```
<target>/generations/<id>/
├── before.json        # 事务开始时的账本快照
├── after.json         # 事务提交后的账本快照
├── manifest.json      # 本次装了什么 [{ name, version }]
└── metadata.json      # { created-at, label, current(0/1) }
```

### 8.5 FileLock（跨进程锁）

```
<target>/.raku-pm.run.lock         # flock 持有的文件
<target>/.raku-pm.run.lock.owner   # 持有者信息（PID / 在做什么 / 开始时间）
```

---

## 9. 事务与原子性设计

### 9.1 两层事务

```
进程内（整树事务化）：
  暂存 CUR → 全链通过 → promote-pending 原子晋升

进程间（世代）：
  begin-transaction（账本快照 + 开世代目录）→ commit / rollback
```

### 9.2 事务嵌套

内层事务（install-chain 里调 `ensure-git-deps` → `install-from-git` → 递归回 install-chain）复用外层：只有最外层那次真正开暂存 / 晋升 / 提交。

### 9.3 失败路径

任何阶段抛异常：

```
CATCH 捕获
  → discard-pending          ← 删整树暂存 CUR
  → rollback-transaction     ← 从真实 CUR 摘掉 + 恢复账本 + 补齐缺失
  → 重试进程中断 / Ctrl+C / 进程被 kill → 同上
```

**整树暂存设计的好处**：失败时真实 CUR 自始未被触碰，无需逐个回滚，只需丢弃暂存。

### 9.4 世代回滚

```
raku-pm generations → 列出所有世代
raku-pm rollback 3   → 回到第 3 世代

rollback-to() 逻辑：
  现在有、目标没有的版本 → 卸载
  目标有、现在没有的版本 → 从 store 装回

装不回（store 已 gc）→ 警告跳过，直接把世代切成当前
```

**为什么用账本快照而不是拷贝 site/**：CUR 天然支持多版本并存，回滚只是「摘掉新版本 + 装回旧版本」—— 旧版本本来就在 CUR 里，不需要从别处搬回来。

---

## 10. 并发保护机制

### 10.1 FileLock — 跨进程 flock

**入口**：`Client.with-write-lock(&block)`

**两种 bypass**（严格区分，不可混淆）：

| 机制 | 说明 |
|------|------|
| 用户逃生舱 `--no-lock` / `RAKUPM_NO_LOCK=1` | 用户显式要求跳过，设了就生效 |
| 子进程凭证 `RAKUPM_LOCK_TOKEN=<随机token>` | 父进程持锁期间派生的子进程（包的 Build.pm、测试里再调 `raku-pm install X`）。子进程 token 与盘上一致、且锁此刻真的被占才放行 |

**进程内重入**：同进程嵌套调用（install 里再调 install）靠 `%HELD` 引用计数管理，只有最外层 release 才真正 unlock。

**超时**：默认 600s（10 分钟），可 `RAKUPM_LOCK_TIMEOUT=N` 覆写。

### 10.2 常见并发事故

两个 raku-pm 同时跑会互相踩：

| 事故 | 后果 | 修复 |
|------|------|------|
| 同时往 store 放同一版本 | 半份文件、指纹对不上，下次 verify 必失败 | flock 串行化写入 |
| 同时回写 installed.json | 后写的把先写的整份冲掉，装过的信息凭空消失 | 同上 |
| 同时 promote bin | wrapper 指向还没写完的路径 | 同上 |

### 10.3 锁文件位置

```
%*ENV<RAKUPM_LOCK_FILE>   # 环境变量可覆写
   ↓
<target>/.raku-pm.run.lock  # 默认
```

---

## 11. 外部依赖

**runtime 依赖**（META6.json 声明）：

| 模块 | 版本 | 用途 |
|------|------|------|
| `JSON::Fast` | * | 所有 JSON 读写（META6 / 索引 / 锁 / 账本 / 世代） |
| `HTTP::Tinyish` | * | HTTP 后端（底层系统 curl） |
| `URI` | * | URL 解析（Ecosystem 索引 URL 处理） |

**test 依赖**：

| 模块 | 版本 | 用途 |
|------|------|------|
| `Test` | * | 单元测试框架（随 Rakudo 发布，不在生态索引里） |

---

## 12. 环境变量速查

| 变量 | 说明 | 默认 |
|------|------|------|
| `RAKUPM_TARGET` | 安装前缀 | `~/.raku-pm` |
| `RAKULIB` | Raku 模块搜索路径，必须含 `inst#<target>/site` | — |
| `RAKUPM_REPO` | 本地仓库根（repos add `local:` 的默认路径） | `.` |
| `RAKUPM_REPOS_FILE` | repositories.json 位置 | `<target>/repositories.json` |
| `RAKUPM_ECOSYSTEM` | 逗号/分号分隔的生态索引 URL | — |
| `RAKUPM_OFFLINE` | 离线模式（1/true/yes/on） | 关 |
| `RAKUPM_NO_LOCK` | 跳过跨进程锁（逃生舱） | 关 |
| `RAKUPM_LOCK_TIMEOUT` | 锁等待超时（秒） | 600 |
| `RAKUPM_LOCK_FILE` | 锁文件位置 | `<target>/.raku-pm.run.lock` |
| `RAKUPM_LOCK_TOKEN` | 子进程锁继承凭证（内部协议，不在 README 宣传） | — |
| `RAKUPM_TEST_TIMEOUT` | 单测试超时（秒） | 120 |
| `RAKUPM_HTTP_DEBUG` | HTTP debug 日志 | 关 |
| `NO_COLOR` / `RAKUPM_NO_COLOR` | 关闭色彩 | 关 |
| `HTTPS_PROXY` / `HTTP_PROXY` | HTTP 代理（及小写变体） | — |

---

## 13. 设计哲学与历史演进

### 13.1 从 zef 借鉴的理念

| zef 概念 | RakuPM 实现 |
|----------|-------------|
| Zef::Client（编排器） | RakuPM::Client（does 5 Role） |
| Zef::Repository::Ecosystem | Repository::Ecosystem |
| Zef::Repository::LocalCache | Repository::Local |
| Zef::Build（Legacy + Builder 双机制） | Builder（完全照搬语义） |
| ExtractBin（bin wrapper） | Installer.!install-bin + 自包含 wrapper |
| CUR::Installation（官方安装目标） | Installer 直接用 |
| lockfile | Lock（Cargo.lock 同款） |
| `zef upgrade/downgrade` | `raku-pm upgrade --version=X` + `--only` |

### 13.2 项目内的架构演进

| 版本 | 变更 | 原因 |
|------|------|------|
| 0.44.0 | FileLock 子进程凭证从布尔开关改成随机 token | 任何继承了 `RAKUPM_NO_LOCK` 的进程自动 bypass，连在锁内跑的测试也把锁当没加 |
| 0.47.0 | promote-bin 默认 False | 自定义前缀往全局 site/bin 写会污染全局环境 |
| 0.54.0 | 锁文件从 target 下挪到 CWD（项目级） | 整机共享一份锁没法按项目提交，换机器/换时间没法复现 |
| 0.60.0 | 逐包暂存 → 整树暂存 | 逐包暂存失败路径崩、从不回滚；整树暂存让全链通过才晋升 |
| 0.60.1 | 废弃 per-package 暂存，收敛进 install-pending + promote-pending | 两套并行暂存机制，维护面大 |
| 0.66.0 | 安装选项从 7 个布尔开关改成 InstallOptions 对象 | 6 层方法签名各抄一遍，漏一处就开关失效 |
| 0.82.0 | 移除纯 Raku HTTP 兜底，单后端 HTTP::Tinyish | 插件化对单机教学收益低、维护面大 |
| 0.87.0 | Store 路径安全加固（name/version 都经 path-component 净化） | META6.json 里 `"name": "../../tmp/PWNED"` 能逃出 target 写入任意位置 |
| 0.87.3 | Version 预发布段比较修复 + build metadata 剥离 | 同一集合换个顺序就换答案，比显式报错难查 |
| 0.88.1 | Distribution.from-meta-file 类型安全化 | JSON 里 `"version": 1.0`（数字）→ Raku 把 `~1.0` 归一成 "1"，悄悄记另一个版本 |

### 13.3 统一事实来源（DRY 原则的极致）

| 关注点 | 唯一实现 | 消除的重复 |
|--------|---------|-----------|
| 命令旗标白名单 / 别名 | CliSpec | CLI 里 6 处手工维护的别名表 |
| 账本读写格式 | Ledger | Installer / Client / Cleaner 三方各写一遍 |
| 仓库配置持久化 | Repositories | Ecosystem / Local 各自维护的 config |
| Installer.versions-of（版本排序） | Ledger | 原先两处各写，其中一处用字典序判成 `0.9 > 0.13` |
| 版本比较 | RakuPM::Version.key() | 全项目统一 semver，不用字符串 cmp |
| 递归删除目录 | RakuPM::Fs.rm-tree() | 原先 Store / Installer / Cleaner / SelfManager 各写一遍（Windows 上持目录句柄让后续 rmdir 失败） |
| 路径净化 | RakuPM::Fs.path-component() | Store 的 safe-name 只处理 `::→-` 不处理 `..` |
| 平台路径转换 | RakuPM::Platform.native-path() | Client / Store / Installer 各写一份 Git Bash 转换 |
| HTTP 代理 | RakuPM::HTTP 从 HTTP_PROXY/HTTPS_PROXY 读 | Ecosystem / Repository 各自从环境读 |
| 离线门控 | RakuPM::Net.offline() | HTTP / Ecosystem / Git 子进程各自判 |
| 色彩开关 | RakuPM::UI.ui-set-rich() | CLI / Help / Client 各写一份 `--no-color` 分支 |

---

## 14. 已知限制与硬伤

| 限制 | 说明 | 规避方法 |
|------|------|---------|
| **原生包 precompile** | CUR::Installation.install(:precompile(False))，跳过安装期预编译，用户首次 use 时懒预编译 | 这是设计取舍，效果等价 |
| **HTTP 超时线程无法终止** | Raku 没有 thread cancellation，超时后 curl 子进程可能还在跑 | 由操作系统超时；不要把 HTTP::Tinyish 设的 max-time 调太长 |
| **回滚可能失败** | source 已从 store 清理（gc / flush），rollback-transaction 的 `restore-missing-from-store` 只能装回 store 里还在的 | 重要世代及时手动备份；避免频繁 flush |
| **多版本 RakuPM 遮蔽** | RAKULIB 上若有多个 site 含不同版本的 RakuPM，低版本先被加载导致新版装完也跑不到 | CLI 启动时 `CliCheck.check-rakulib-shadowing()` 自动提示；`env` 命令体检 |
| **`use Foo` 永远加载最高版本** | Rakudo 行为——降级到较低版本后，不加 `:ver<>` 约束的 `use` 仍会加载最高的那个 | `upgrade Foo --only`（先卸高版本）或代码里写 `use Foo:ver<...>` |
| **循环依赖容错** | Kahn 排不出来的发行版按名字排序补进结果，功能可用但顺序未必最优 | 循环极少（生态里已知 NativeLibs ⟷ NativeHelpers::Blob） |
| **raku-pm 自己的自装遮蔽** | 自装会占据 RAKULIB 首位，遮蔽后续 zef 装的新版 | 推荐升级走 zef：`zef install . --force-install`；自装后清理旧版 RakuPM 残留 |

---

*本文档基于 RakuPM v0.88.2 源码自动分析生成，代码位置链接指向本地工作区。*
