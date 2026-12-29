# raku-pm 交接摘要

## 0. Wave 1 快照（1.18.0，2026-12-22）

- **M1 `raku-pm precomp plan`**：只读计划/建议接口，输出 `raku-pm/precomp-plan` v1（字段冻结）；契约见 `docs/precomp-plan-contract.md`；实现 `RakuPM::PrecompPlan` + CLI `precomp plan`（目录或已安装包、`--mode`、`--from-suggest`、`--json`）；不写 META6/target/bundle，`writes` 恒空；测试 `t/precomp-plan.t`。
- **M2 冷安装与 warmup 语义**：`--precompile=none` 自动跳过 `warmup-site`（不写 `site/precomp`）；新增 `--no-warmup`（install/reinstall/upgrade/self-upgrade）与 `RAKUPM_NO_WARMUP=1`；`install --json` 的 `warmup` 摘要新增 `declared`/`skipped`/`skip_reason`/`skipped_packages`（既有字段不变）；测试 `t/warmup-semantics.t`；默认 warm 路径与 Datum `t/14`、`t/16` 兼容。
- 契约消费方：Precache P4 读 `suggestions.draft`/`applied_fields`/`plan`，Datum 读 `source`/`request.mode`/`plan.modules`/`plan.warmup` 与 install 回执 `warmup.*`。

## 0b. Wave 2 快照（1.18.2，2026-12-22）

- **M4 `precomp plan` 契约固化 + Precache C3 对接**：契约可执行定义 `tools/PrecompPlanContract.rakumod`（`validate-receipt` / `validate-suggest`）+ CLI `tools/check-precomp-plan.raku`（文件/stdin，`--json`，非零退出）；契约级测试 `t/precomp-plan-contract.t`（154 断言，含 20 项变异负向校验）；样例夹具 `docs/fixtures/precache-suggest.sample.json`、`docs/fixtures/precomp-plan.sample.json`；消费方指南 `docs/precomp-plan-consumer-guide.md`。
- **修复**：`suggestions.applied_fields` 改为跨分组全局字典序（此前只组内排序，与契约不符）。
- Precache / Datum 均未改动；Datum `t/14`、`t/16` 只读复跑通过。

## 0c. 文档快照（1.18.3，2026-12-22）

- README / README.en 顶部导航加入《Raku 工具链使用手册》入口：<https://gitee.com/skyter10086/datum/blob/main/docs/TOOLCHAIN-MANUAL.md>（Datum 维护，串起 Datum / Rakuish / RakuBench / Prof / Precache / raku-pm / Reku 七仓的协作方式与本仓命令）。
- 仅文档 + 版本号变更（1.18.3），无行为变化。

## 0g. 修复快照（1.18.7，2026-12-24）

- **补 1.18.6：启动器脚本路径同样统一**。复查生成的 6 份启动器（自装 wrapper /
  分发 launcher × bash/.bat/.ps1）：`.bat` / `.ps1` 生产产物已全反斜杠；补掉三处：
  - 分发 bash 启动器 `{$bin-dir}/precache` 混合 → 三平台模板的 precache 统一用
    `IO::Path.add` 拼（与 `$bin-dir` 同分隔符）；
  - 自装 bash wrapper fallback `$STORE/$LATEST/bin/...` 混合 → 用 `SEP` 变量
    （Windows `\` / Unix `/`）拼接；
  - `.bat` / `.ps1` 模板对 `C:/…` 输入不设防 → 新增 `win-path`，四个 Windows 模板
    的路径参数统一反斜杠（`$label` 不动）。
  - 测试：`t/installer-shell-templates.t`（62）、`t/wrapper-rakulib.t`（15）、
    `xt/bin-and-sort.t`；端到端实际执行 `.bat`/`.ps1`/Git Bash 均通过。

## 0f. 修复快照（1.18.6，2026-12-24）

- **Windows 输出路径全局统一反斜杠**：
  - 现场：本地库检查里 `C:/Windows/System32/kernel32.dll` 与
    `C:\rakudo\bin\sqlite3.dll` 同屏。`Platform.library-search-paths` 的 win32
    内置候选（System32 / SysWOW64 / vcpkg）原写成正斜杠，已改反斜杠原生形态。
  - 环境变量：`Platform.env-dirs` / `path-dirs` 在 Windows 上把条目经
    `native-path` 统一（`C:/…` 与 Git Bash `/c/…` 都归一，`/usr/bin` 原样）；
    `native-path` 新增可选 `$os` 参数。`native --paths`、`env` 的 PATH 候选随之统一。
  - 入口字符串：`Author.credentials-file` / `!probe-remote`（`RAKUPM_TARGET`）、
    `Tester`（`RAKUPM_TEST_LOG_DIR`）、`CLI lint --write-baseline`、
    `CLI precomp plan --from-suggest`、installed「来源」列、`Repositories`
    读配置 / `repos add|remove` / `RAKUPM_REPO` 的本地仓库路径（`repos list`
    与 `local:<路径>` id）统一走 `native-path` 或 `.absolute`；
    `Repository::Local` 构造 root 时也走 `native-path`。
  - 生成物：`ShellTemplates` 的分发 `.ps1` precache 路径与 `.bat` 一致改反斜杠；
    `Repository::Ecosystem!tar-exe` 的 Git tar 候选改反斜杠。
  - 测试：`t/platform.t`（内置搜索路径 / `native-path('C:/…')` / `env-dirs`
    三平台）、`t/repositories-default.t`（本地仓库路径载入与 `describe`）、
    `t/installer-shell-templates.t`（`.ps1` precache 路径分隔符）。

## 0e. 修复快照（1.18.5，2026-12-24）

- **native 误报修复：Windows 系统自带 DLL 裸名（kernel32 等）不再拦截 Linux/macOS 安装**。
  Rakuish 1.38.2 在 Windows 专属模块（Sys/WinJob、Sys/Term、Sys/Console、
  Snapshot）里声明 `is native('kernel32')`，`runtime-native-libs` 无差别扫出裸名
  `kernel32`，而 `normalize` 的「平台专属扩展名」规则只拦带 `.dll/.so/.dylib` 尾巴
  的名字，裸名漏网 → Linux/WSL 误报缺 `libkernel32.so` → 整链回滚。
  - 新增 `%WIN-SYSTEM-LIBS`（kernel32/user32/gdi32/… 约 30 个纯 Windows 系统 DLL 裸名），
    `normalize` 在非 win32 平台直接丢弃；win32 上保留（系统自带，无需安装）。
  - 测试 `t/native-normalize.t` 新增三平台 + 大小写变体 4 个断言（plan 8→12）。

## 0d. 修复快照（1.18.4，2026-12-23）

- **launcher 悬空引用修复（Rakuish 1.38.0 事故现场）**：`clean` / `uninstall`
  删除 store 条目时，现在连坐删除指向它的 raku-pm launcher（bash/.bat/.ps1 三份），
  并给 `.bat`/`.ps1` 模板补入口缺失守卫（store 被清时人话提示 + exit 127）。
  新增 `t/launcher-recycle.t`；`Installer` 新增 `launcher-files-for` /
  `remove-dist-wrappers`；`Cleaner` 新增 `launcher` 回收类别。

> 面向接手的新开发者 / 新 AI Agent。写于 2026-10-15。
> **详细文档已有**：`docs/internal/CODEBUDDY.md`（含全部未结事项清单，
> 是本项目的权威交接材料）。本文只补充它没有覆盖的「当前快照」。

---

## 1. 三十秒速览

`RakuPM` —— 仿 zef 分层架构的**教学用** Raku 包管理器。

```
位置：本仓库（raku-pm）
远端：git@gitee.com:skyter10086/raku-pm.git  （master）
版本：1.18.7（以 META6.json 为唯一事实来源）
测试：t/ 120 个 + xt/
规模：约 1 万行 Raku（lib/），30 个模块 + 1 个 CLI
```

不是玩具壳子：依赖解析、内容寻址存储、事务/世代回滚、
`:from<native>` 跨系统探测、多索引合并都是真跑通的实现。

---

## 2. 环境

```
raku：PATH 里的 raku（Windows 上的 Rakudo）
     或 WSL 的 MoarVM：/home/zby/.rakubrew/versions/moar-2026.09/install/bin/raku
zef：用于 zef install .
```

⚠️ Windows Git Bash 里跑 raku 会带 MSYS 路径转换，影响 `--libpath`
与 `Distribution::Path`。**测 Platform 非 Windows 分支要去 WSL。**

---

## 3. 常用命令

```bash
# 跑源码（推荐，比 zef install . 稳：预编译落在项目本地 lib/.precomp）
raku -Ilib bin/raku-pm.raku <command> [args]
raku -Ilib bin/raku-pm.raku help

# 回归门禁（唯一判定口径，CI 也只调它）
raku tools/run-suite.raku                   # t/ + xt/ + 文档纪律
raku tools/run-suite.raku --no-xt           # 跳过 xt/
raku tools/run-suite.raku --docs-only       # 只验版本号与 provides 一致性
raku tools/run-suite.raku --filter=native   # 按文件名过滤
raku -Ilib t/version.t                      # 单个测试（退出码是唯一可信信号）
```

**⚠️ 不要用 `prove6` 判成败** —— 它会把
「Subtest N doesn't have a plan」这类无害告警判成失败。

---

## 4. 交接时的工作区状态

```
git status：干净（无未提交改动）
分支：master（另有 backup-pre-sync 备份分支）
最新提交：
  715292d 修复 normalize 归并缺陷：自装 raku-pm 在 OpenSSL 3.0 系统仍误报缺失 libcrypto.so.1.1
  07f7651 修复运行时本地库检查的跨平台误报
  99467c9 fix(install): 修正 unless 接 elsif 的编译错误
  7646559 fix(install): 自装 raku-pm 时自动跳过自身回归测试
  02f472b feat: help 横幅（title）旁显示当前版本号
```

**接手第一步建议**：先 `raku tools/run-suite.raku --no-xt` 确认基线绿，
再动代码。当前 HEAD 的 libcrypto.so.1.1 修复是在 WSL/Linux 上验证过的
（用户在 WSL 跑 `install .`），这一点不要重复踩。

---

## 5. 未结事项

**完整清单见 `docs/internal/CODEBUDDY.md` 末尾的「已知缺口」段**，
这里只摘最值得优先处理的：

1. **`xt/` 在 Linux 上从未跑过**。`install .` 只跑 `t/`。
   若接手后要动 xt/ 里的用例，先在 WSL 跑一遍建基线。

2. **TMPDIR 测试残骸**。TMPDIR 里有几百个 `rakupm-*` 与十几个
   `raku-pm-new-xt-*` 目录是历次测试留下的。0.46.0 只给
   `xt/new-scaffold.t` 补了清理，**其余测试未普查**。
   它不只是脏，还会制造偶发失败（PID 重用撞上残留目录）。
   → 值得单独立项。

3. **入口体检的作用域偏窄**（0.48.0 登记，两点没做）：
   - 只在一个目录（全局 site/bin）按命令名检查，不处理
     「PATH 更靠前的别的目录里也有同名命令」
   - 不处理 `~/.raku-pm/site/bin` 里 CUR 自己生成的 `<name>.exe`
     被加到 PATH 前面导致的多版本共存
   → 两条都属于「改用户环境边界」，先不在顺手做的范围内。

4. **`mkdir-p` 在 Linux 上逐级创建需实测确认**：Windows 的
   `CreateDirectoryW` 会自动建父目录，本机无法区分 `.mkdir` 与 `mkdir-p`。

---

## 6. 项目约定（用户明确要求，改动前必读）

1. **每次改动都要递增 `META6.json` 的版本号**，遵循 semver：
   - patch = 修 bug
   - minor = 新能力
   - major = 磁盘布局或行为的不兼容变更

2. **改版本号时同步两份 README** 里的 `RakuPM:ver<x.y.z>` 示例
   （`README.md` 第 137 行附近、`README.en.md` 第 167 行附近）。
   两份文档要保持同步、顶部互链，改了其中一份要检查另一份。

3. **测试判定只认 `tools/run-suite.raku` 的退出码**，不要另立口径。

4. 远端是 gitee（不是 GitHub）。**推送后务必单独核对**
   `git rev-parse HEAD` 与 `origin/master` 是否一致。

---

## 7. 与 Rakuish 的关系

Rakuish（同机的另一个项目，WSL `~/Rakuish`）在开发期用 raku-pm
把自身装到 `~/.raku/bin/raku-pm.raku`。`~/Rakuish/raku-pm.lock`
就是本项目的 lock 产物，可删。

Rakuish 的交接文档在其仓库的 `HANDOFF.md`。
