# raku-pm 重构 Issue 拆单（校正版）

> **目标平台：Gitee**（远端 `git@gitee.com:skyter10086/raku-pm.git`，master 分支）。
> 原版模板为 GitHub 用语；本版改为 Gitee 用语，并逐条对照**当前代码现状**校正。
> 每条下的「**本版修正**」说明与原版的差异；无该段即原样保留。

---

## 一、里程碑与执行顺序

| 里程碑 | Issue | 说明 |
|--------|-------|------|
| **M1** | **2 → 3 → 1** | 先固化 CLI 结构 → 再收口消息 → 最后拆文档 |
| **M2** | 4 / 5 / 6 | 作者侧教程、解析诊断、HTTP 可观察性 |
| **M3** | 7 / 8 / 9 / 10 | 平台矩阵、golden e2e、安装参数收敛、版本纪律自动化 |

**为什么 M1 是 2 → 3 → 1**：Issue 2 / 3 会大改 `bin/raku-pm.raku` 与用户可见输出，
而 Issue 1 要写的 quickstart 含**示例输出** —— 先改代码再写文档，返工最少。

## 二、统一门禁口径（所有 Issue 的验收基准）

- 唯一入口：`raku tools/run-suite.raku`
  - `t/` —— 逐文件按**真实退出码**判定，并强制输出洁净（喷 `⚠` / `[RakuPM]` 即失败）
  - `xt/` —— 只判成败（集成测试，允许有输出）
  - 另含**具名实参检查**（`tools/NamedArgCheck.rakumod`：method 会静默忽略未知具名实参）
    与**文档纪律校验**（版本号一致性 / `provides` ↔ `lib/` 全集 / `bin` / `depends`）
- 预提交钩子已安装，`git commit` 时自动跑
- **门禁改动必须做变异验证**：人为破坏一处，确认变红，再恢复
- Gitee Go 流水线需绑定自有主机（`hostGroupID`）；配好之前以**本地门禁**为准

---

## Issue 1：文档拆分与快速上手

**标题**：`refactor(docs): split README and add quickstart`
**标签**：`docs` `refactor` `M1`
**建议顺序**：M1 内**最后**做（等 Issue 2 / 3 的 CLI 与输出稳定后再写文档）

### 目标
降低新用户上手成本：README 只留「介绍 + 安装 + 最小用法」，深度内容迁入 `docs/`。

### 改动范围
- `README.md` / `README.en.md`（瘦身，**双语必须同步**）
- `docs/quickstart.md`（新增）
- `docs/architecture.md`（新增）
- `tools/run-suite.raku`（**文档纪律校验，见修正**）

### 本版修正
原版漏了一条硬约束：现有**文档纪律门禁**要求「**版本号三处一致**」——
`META6.json`、`README.md`、`README.en.md` 中出现的 `RakuPM:ver<x.y.z>` 示例必须一致。
一旦把版本示例搬进 `docs/`，该校验的**范围与实现必须同步修改**，否则每次提交必红。

### 任务
- [ ] README 只保留项目介绍 / 安装 / 最小用法
- [ ] 架构、锁文件、世代回滚、平台差异迁入 `docs/architecture.md`
- [ ] 新增 `docs/quickstart.md`（命令可直接复制，输出为**真实**输出）
- [ ] 中英文两份 README 同步，顶部互链保持
- [ ] **同步调整 `tools/run-suite.raku` 的文档纪律校验**（版本示例的新位置）
- [ ] `raku tools/run-suite.raku` 通过

### 验收标准
- [ ] 新用户只看 README 能跑通「安装一个包并用 `use` 加载它」
- [ ] 原有内容不丢失（仅位置迁移）
- [ ] 文档纪律校验仍能拦住版本号漂移 —— **变异验证**：故意改错一处，确认门禁变红

---

## Issue 2：CLI 元数据抽成独立模块

**标题**：`refactor(cli): extract command metadata into RakuPM::CliSpec`
**标签**：`cli` `refactor` `M1`
**建议顺序**：M1 内**第一个**做

### 目标
把 `bin/raku-pm.raku` 里的命令元数据抽成可测试的独立模块，让入口只保留「解析 / 校验 / 派发」。

### 改动范围
- `bin/raku-pm.raku`（瘦身）
- `lib/RakuPM/CliSpec.rakumod`（新增）
- `META6.json`（`provides` 增加新模块）

### 本版修正
原版写「抽取 `%CMD_FLAGS`、`%CMD_ALIASES`、命令分组 / 写锁需求 / 联网需求」，像是从无到有。
**实际已完成大半** —— `bin/raku-pm.raku` 里这些**都已存在且已是单一事实来源**：

- `%CMD_FLAGS` —— 每命令允许的命名选项
- `%CMD_ALIASES` —— 简写别名（唯一事实来源，派发前一次性归一化）
- `allowed-flags($cmd)` —— 公共项 `@base` + 每命令，未知旗标校验用它
- `completion-script($shell)` —— 补全脚本从同一份表生成

所以本条的正确定义是「**抽成独立模块**（搬家 + 可测）」，不是「新建声明体系」。
判别标准很直接：现在往 `bin` 里加一个公共旗标要改 `@base` **两处** + 派发一处
（本次加 `--no-color` 即如此），抽模块后应只改**一处**。

### 任务
- [ ] 把 `%CMD_FLAGS`、`%CMD_ALIASES`、`allowed-flags`、`completion-script`、
      公共旗标清单 `@base` 迁入 `RakuPM::CliSpec`
- [ ] 补上目前**分散在派发逻辑里**的三个维度：命令分组、是否需写锁、是否联网
      （现在 `%prefix-writer`、`%net-cmd` 散在 `MAIN` 里，`guarded(...)` 逐处手写）
- [ ] `bin/raku-pm.raku` 只保留解析 / 校验 / 派发
- [ ] `META6.json` 的 `provides` 同步（文档纪律门禁会校验 `provides` ↔ `lib/` 全集）

### 验收标准
- [ ] `raku-pm completions <bash|zsh|fish|pwsh>` 输出**逐字节不变**
- [ ] `raku-pm help` 输出**逐字节不变**
- [ ] 新增一个旗标只改 `RakuPM::CliSpec` 一处（可用 `--no-color` 的路径验证）
- [ ] 新增 `t/cli-spec.t` 直接测这张表，不必起子进程

---

## Issue 3：用户面消息层收口

**标题**：`refactor(cli): unify user-facing messages and exit codes`
**标签**：`cli` `ux` `M1`

### 目标
统一 warn / error / hint 的措辞与样式，统一退出码语义。

### 改动范围
- `lib/RakuPM/Message.rakumod`（新增）
- CLI 高频提示（校验报错、未知旗标、未知命令）
- `doctor` / `verify` / `native` 的输出

### 本版修正
**必须先与 `RakuPM::UI` 划清边界**，否则两个模块都碰「输出」会互相打架：

- `RakuPM::UI`（0.65.0 已落地）—— 管**展示形态**：色彩、表格、显示宽度、TTY 降级
- `RakuPM::Message`（本条）—— 管**措辞与语义**：前缀、语气、层级（warn / error / hint）、退出码

约定：**Message 只决定「说什么、用什么退出码」，不决定「怎么排版」**；
需要上色 / 表格时调 `RakuPM::UI`，不得自己拼 ANSI 转义。

### 任务
- [ ] 建立 `RakuPM::Message`（warn / error / hint / die 包装 + 退出码常量）
- [ ] 迁移 CLI 校验报错（未知旗标、互斥旗标、缺参数）
- [ ] 迁移 `doctor` / `verify` / `native` 的输出
- [ ] 明确并文档化退出码语义（0 成功 / 1 用法错 / 2 业务失败 …，**保持向后兼容**）
- [ ] 复用 `RakuPM::UI` 上色，不新增 ANSI 字面量

### 验收标准
- [ ] 常见提示风格一致（前缀、大小写、标点）
- [ ] 退出码语义与现状兼容（现有测试不改断言即通过）
- [ ] 不改变命令的核心行为
- [ ] 新增 `t/message.t` 覆盖退出码映射

---

## Issue 4：作者侧端到端教程

**标题**：`docs(authoring): add end-to-end publish tutorial`
**标签**：`docs` `authoring` `M2`

### 目标
让作者侧流程（`new → refresh → check → dist → publish`）可教、可复现。

### 改动范围
- `docs/authoring.md`（新增）
- `examples/minimal-dist/`（新增）

### 任务
- [ ] 编写作者侧端到端文档（含每步的**真实**输出）
- [ ] 提供最小示例仓库
- [ ] 验证「发布到本地目录仓库 → 被 `raku-pm install` 装回」闭环

### 验收标准
- [ ] 用户按文档可独立完成一次本地发布
- [ ] `examples/minimal-dist/` 可被 `raku-pm install ./examples/minimal-dist` 装上
- [ ] `raku-pm check` 对该示例通过

### 本版修正
补一条容易忽略的事实：`publish --remote` 已**真对 42.zef.pm 跑通**（返回 `{"success": true}`），
`login` 也已实测（裸用户名 + JSON body）。所以文档可以写真实远端流程，不必只写本地模拟。
但要提醒：**下架不可用** —— fez 的 `POST /remove` 对该部署恒返回 `{"message":"Not found."}`，
所以发布前务必用 `--dry` 确认，别指望事后删除。

---

## Issue 5：依赖解析诊断命令

**标题**：`feat(resolve): add explain/why diagnostic command`
**标签**：`feature` `resolver` `M2`

### 目标
让依赖解析过程可解释，不再是黑盒。

### 改动范围
- `lib/RakuPM/Resolver.rakumod`
- `lib/RakuPM/Client/Reporter.rakumod`
- `bin/raku-pm.raku`（命令注册；若 Issue 2 已做，则改 `RakuPM::CliSpec`）

### 任务
- [ ] 新增诊断命令（命名见修正）
- [ ] 输出候选版本及其来源仓库
- [ ] 输出被淘汰的候选与淘汰原因
- [ ] 输出冲突约束的双方（现成素材：冲突消息里已有 `A → Foo 0.0.25` 这类链路）

### 验收标准
- [ ] 正常安装行为不受影响
- [ ] 单模块可输出完整 explain
- [ ] 冲突依赖可输出双方约束（可复用 `t/conflict-msg.t` 的场景）

### 本版修正
命名建议直接用 **`why`**。`resolve` 目前并不是命令，
为一个诊断功能新增「动词 + 子旗标」的组合（`resolve --explain`），不如一个动词直白。
若坚持 `--explain` 形态，请与 Issue 2 的旗标表一起设计，别游离在表外。

---

## Issue 6：HTTP 可观察性增强

**标题**：`refactor(http): improve observability and fallback logging`
**标签**：`http` `refactor` `M2`

### 目标
增强 HTTP 层排障能力：明确后端选择与回落结果。

### 改动范围
- `lib/RakuPM/HTTP.rakumod`
- `lib/RakuPM/HTTP/Tinyish.rakumod`
- `lib/RakuPM/HTTP/HTTPTiny.rakumod`

### 任务
- [ ] 增加 debug 级日志（默认关闭）
- [ ] 统一「离线命中 / 缓存命中」的提示措辞
- [ ] 失败时明确报出**用的哪个后端**、以及**回落到哪个后端**
- [ ] 与 `RakuPM::Net.offline()` 的三出口口径对齐（HTTP / 生态索引 / git）

### 验收标准
- [ ] `--offline` 下的输出明确（绝不静默改成联网）
- [ ] 后端回落过程可观测
- [ ] 默认不刷屏（不开 debug 时输出与现状一致）

### 本版修正
补一条实现约束：后端可用环境变量 `RAKUPM_HTTP_BACKEND` 覆盖
（tinyish 首选、httptiny 兜底）。日志应把**覆盖来源**也报出来，
否则「为什么这次用的是 httptiny」永远查不清。

---

## Issue 7：平台行为矩阵与测试映射

**标题**：`docs(platform): add platform matrix and test mapping`
**标签**：`docs` `platform` `M3`

### 目标
把平台差异固化进文档与测试映射。

### 改动范围
- `docs/platform-matrix.md`（新增）
- `t/native-lib.t` / `t/native-search-path.t`
- `t/platform-centralized.t`（现状守护者，见修正）

### 任务
- [ ] 梳理 Windows / Linux / macOS 的行为差异
- [ ] 建立平台行为矩阵表
- [ ] 标注每个行为差异对应的测试与约束

### 验收标准
- [ ] 文档与测试可一一对应
- [ ] 三平台核心规则可查

### 本版修正
项目已有一条**硬规则**，矩阵必须把它写成第一条：

> **平台判断只允许写在 `RakuPM::Platform`** —— 全项目唯一读 `$*DISTRO` / `$*KERNEL` 的模块，
> 由 `t/platform-centralized.t` 强制。其他模块只能调它导出的 sub。

这条规则的**可测性**依赖一个技巧：`Platform` 的函数在**调用时**读 `$*DISTRO`，
因此测试可用 `my $*DISTRO = Distro.new(:name('linux'))` 遮蔽，从而在单机上跑三平台矩阵。
矩阵文档应把这套「遮蔽法」写清楚，否则后人无从复现。
另需记两个已知坑：`Distro.new(:name('win32')).is-win` 是 **False**（Rakudo 只认 `mswin32`）；
`'darwin'.contains('win')` 为真，判 win 必须排在 darwin 之后。

---

## Issue 8：关键链路 golden e2e

**标题**：`test(e2e): add golden end-to-end regression flows`
**标签**：`test` `e2e` `M3`

### 目标
固化关键安装链路，避免「单测绿、链路红」。

### 改动范围
- `xt/` 下新增 golden 用例（**先盘点，见修正**）

### 任务
- [ ] 本地仓库 `install → upgrade → rollback` 完整链路
- [ ] git URL 安装 + 依赖冲突
- [ ] `verify --fix` 的边界情形
- [ ] `uninstall` + `autoremove` 组合

### 验收标准
- [ ] 新增用例稳定通过（可本地重复执行）
- [ ] 全量 suite 通过

### 本版修正
**先盘点再动手**：`xt/` 已有 **32 个**集成测试，覆盖已相当广 ——
`atomic-install` / `generations` / `rollback-restore` / `skip-installed` / `upgrade-all` /
`git-install` / `fetch` / `repos` / `self-upgrade` / `tester-*` …

本条的真正价值是**把单点验证串成端到端链路**（单点绿 ≠ 链路绿），
所以任务应改写为「**只补『跨阶段串联』的缺口**」，
并在描述里说明「为何现有 `xt/` 覆盖不到」，避免重复造。

---

## Issue 9：安装参数收敛（扩展现有 InstallOptions）

**标题**：`refactor(installer): consolidate install options into context`
**标签**：`refactor` `installer` `M3`

### 目标
收敛 `install` / `uninstall` / `reinstall` / `self-upgrade` 的参数传递复杂度。

### 改动范围
- `lib/RakuPM/InstallOptions.rakumod`（**扩展，非新建**）
- `lib/RakuPM/Client.rakumod`
- 各安装入口

### 本版修正
原版写「建立统一 InstallContext」，但 **`RakuPM::InstallOptions` 已经存在并在用**：
`Client.install` 里就有

```raku
my $opts = RakuPM::InstallOptions.new(
    :$locked, :$dry, :$no-test, :$no-build, :$no-test-deps,
    :$no-native-check, :$force, :$allow-test-failure,
);
```

注释写着这是为了「链上 6 层不再各抄一遍」。所以本条应改为：
**把尚未纳入的策略（`--pin`、`--recursive`、`--keep-store`、`--test-jobs`、
`--test-timeout` 等）也收进 `InstallOptions`，并清除残余的零散布尔传参**。

### 任务
- [ ] 盘点仍在逐层手传的开关（`--pin` / `--recursive` / `--keep-store` / 测试并发与超时…）
- [ ] 纳入 `InstallOptions`，补默认值与校验
- [ ] 逐步替换零散布尔传参
- [ ] 注意**具名实参**：method 会静默忽略未知具名参数；改名后必须 grep 所有调用点
      （`tools/NamedArgCheck.rakumod` 会扫，但重命名仍需人工确认）

### 验收标准
- [ ] 现有安装命令行为不变（`t/install-opts.t`、`xt/install-opts.t` 全绿）
- [ ] 新增策略只改 `InstallOptions` 一处
- [ ] 关键路径有测试覆盖

---

## Issue 10：版本纪律与发布前检查自动化（**新增**）

**标题**：`chore(release): automate version discipline and preflight checks`
**标签**：`chore` `release` `M3`

### 为什么加这条
原版 9 条里**没有**版本纪律。但项目有一条**每次改动都要遵守**的约定：

> 改完必须 ——
> ① 递增 `META6.json` 版本号（semver：patch 修 bug / minor 新能力 / major 不兼容）；
> ② 同步 `README.md` 与 `README.en.md` 里的 `RakuPM:ver<x.y.z>` 示例；
> ③ 在 `Changes` 顶部加条目；
> ④ 新增模块要进 `META6.json` 的 `provides`。

目前这套**靠人记**（门禁只兜底校验，不替你改）。近几轮改动里它被反复手工执行，
一旦漏掉就得回头补提交 —— 值得固化成一条命令。

### 改动范围
- `bin/raku-pm.raku`（若 Issue 2 已做，则 `RakuPM::CliSpec` + 派发）
- `lib/RakuPM/Author.rakumod`（已有 `bump`，可复用）

### 任务
- [ ] 新增 `raku-pm release-bump <patch|minor|major> [--dry]`：
      一次完成版本号递增 + 两份 README 示例同步 + `Changes` 占位条目
- [ ] 新增 `raku-pm preflight`：跑文档纪律校验 + 具名实参检查 + `t/`，
      给出「可以提交了」的明确结论
- [ ] 与预提交钩子**复用同一份逻辑**，避免两套实现漂移

### 验收标准
- [ ] `release-bump --dry` 只打印将要改的内容，不落盘
- [ ] 漏改任一处时 `preflight` 必须报红（**变异验证**）
- [ ] 门禁逻辑只有一份实现（钩子与命令共用）

---

## 附：本版相对原版的校正一览

| # | 原版问题 | 本版处理 |
|---|---------|---------|
| 全局 | 通篇 GitHub 用语，实际远端是 Gitee | 全文改为 Gitee；附属说明流水线需绑自有主机 |
| 1 | 未提「版本号三处一致」门禁会一起红 | 写入改动范围与任务，并加变异验证验收 |
| 2 | 「抽取 `%CMD_FLAGS` / `%CMD_ALIASES`」像从无到有 | 改为「抽成独立模块」，给出判别标准（改一处 ≠ 改三处） |
| 3 | 未与 0.65.0 的 `RakuPM::UI` 划界 | 明确 Message 管措辞 / 退出码，UI 管排版，禁止自拼 ANSI |
| 4 | 只写本地发布 | 补充远端 `publish` / `login` 已实测跑通；提示下架不可用 |
| 5 | `resolve --explain` | 建议直接用 `why`；若保留需与 Issue 2 的旗标表一并设计 |
| 6 | 未提后端覆盖来源 | 补充 `RAKUPM_HTTP_BACKEND`（tinyish 首选 / httptiny 兜底）需一并报出 |
| 7 | 缺项目既有硬规则 | 补「平台判断只能在 `RakuPM::Platform`」+ 可测性依赖的 `$*DISTRO` 遮蔽法 |
| 8 | 直接新建 4 个 e2e | 改为「先盘点 32 个 `xt/`，只补跨阶段串联缺口」 |
| 9 | 「建立 InstallContext」（其实已存在） | 改为「扩展 `RakuPM::InstallOptions` + 清残余布尔传参」 |
| 10 | 缺版本纪律 | **新增 Issue 10** |
