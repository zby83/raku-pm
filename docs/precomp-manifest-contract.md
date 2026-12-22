# 工具链契约（T0.1）：预编译 manifest / semantic profiles / launcher 分派 / `precache exec`

> 状态：已实施（2026-12-17）。权威路线图：`Precache/docs/TOOLCHAIN-INTEGRATION-PLAN.md` §4、
> `Precache/docs/SEMANTIC-PROFILE-ROADMAP.md`。
> 实现：RakuPM `RakuPM::PrecompManifest` / `RakuPM::Precomp` / `ShellTemplates`；
> Reku `files`/`lint`/`fmt`/`check` 的 `--json`（Reku 1.6.0）；
> Precache `Precache::Manifest` / `Precache::ProfileWorker` / `Precache::Shim` / daemon
> `profile-exec` op（Precache 0.10.0）。

## 1. 作者扩展：`META6.json` 的 `raku-pm.precache`

```json
{
  "raku-pm": {
    "precache": {
      "entry": "lib/Rakuish/Tier1.rakumod",
      "mode": "eval",
      "preload": ["Rakuish::Audit", "Rakuish::Startup", "Rakuish::Tier1"],
      "isolation": "auto",
      "warm": true,
      "profiles": {
        "tier1-eval": {
          "adapter": { "module": "Rakuish::Precache", "handler": "exec-profile" },
          "protocol": 1,
          "match": { "argv": ["-e", { "bind": "code" }], "exact": true },
          "isolation": "shared",
          "warm": true
        }
      }
    }
  }
}
```

| 字段 | 类型 | 默认 | 约束 |
|---|---|---|---|
| `entry` | Str | 无 | 相对包根，必须存在且位于本包 `provides` 或 `bin` 入口范围内；无效时忽略并 warning |
| `mode` | Str | `eval` | 透传 Reku reach 的 `--mode` |
| `preload` | Array<Str> | `[]` | 模块名；安装后可校验但不致命 |
| `isolation` | Str | `auto` | `auto｜shared｜recycled｜isolated`，作者提示；Precache 可降级 |
| `warm` | Bool | `false` | 是否建议预热（记录在 manifest，不改变事实字段） |
| `profiles` | Object | `{}` | 可选语义 profile 表（见下）；空则不写入 manifest，旧 bundle_id 不变 |
| `warmup` | Array<Str> | `[]` | 可选安装期预热模块名清单；合法模块名在安装/晋升后用 `RAKULIB=inst#<site>` 在目标 CUR 编译一遍（写入 `site/precomp`，launcher 首跑直接命中预编译缓存；非法项 warning 忽略） |
| `warmup-code` | Str | `''` | 可选；在 `warmup` 模块 `use` 之后执行的 Raku 片段（如实例化 Session/触发懒加载闭包），失败只 warning 不阻断安装 |

每个 profile：`adapter.module/handler`（module 必须在 manifest `provides`，handler 为合法子名）、
`protocol=1`、`match.argv`（字面量 Str 或 `{ "bind": "name" }`，可选 `match.exact`，默认 true）、
`preload`（缺省继承顶层）、`isolation`（缺省继承顶层）、`warm`（缺省继承顶层）。

RakuPM `Store` 将 `raku-pm` 原样保留进 store 的 `META6.json`；zef/Rakudo 忽略未知键。

## 2. `precomp-manifest.json`（schema = 1）

位置：`<prefix>/precomp/<platform.tag>/<package>-<version>-<source_digest8>/manifest.json`，
同目录 `precomp/` 是预编译源码副本树（`precomp/lib/.precomp/...` 为 Rakudo 缓存），
`precomp_include` 通常为 `precomp/lib`。

最小字段见 `docs/fixtures/precomp-manifest.valid.json`：

- `schema`：`1`
- `package` / `version` / `auth`
- `bundle_id`：`sha1:<hex>`，对 `schema/package/version/auth/platform{raku,moar,backend,os,arch,tag}/source_digest/deps_digest/entry/mode/preload/isolation/provides/bins`（以及**非空**时的 `profiles`）的
  `JSON::Fast to-json(:sorted-keys)` 再 sha1；可复算，不含 `created_at`；无 profiles 时与旧口径完全一致
- `platform`：`raku`（去掉前缀 `v`）、`moar`（去掉 `v`）、`backend`（`moar`/`jvm`）、
  `os`（`win`/`linux`/`mac`）、`arch`（`x64`/`arm64`/`x86`）、
  `tag` = `raku-<raku>_moar-<moar>_<backend>_<os>-<arch>`
- `install_root`：安装前缀 site（仅校验/诊断；不得写入 `provides.source/precomp` 等必须路径字段）
- `source_digest`：`sha1:<hex>`，对包源树（排除 `.precomp/.git/.digest/.files.json/build.json/META.json`）的 `(相对路径, 文件内容 sha1)` 排序清单再 sha1
- `deps_digest`：`sha1:<hex>`，对 resolve 后的依赖 `[{name,version,digest}]` 按 name/version/digest 排序后的 JSON 再 sha1
- `entry` / `mode` / `preload` / `isolation`
- `provides`：`模块名 => { source: 相对包根路径, precomp: "precomp/<source>" }`
- `bins`：`[{ name, source }]`
- `profiles`：可选；规范化后的 `name => { adapter:{module,handler}, protocol, match, preload, isolation, warm }`
- `precomp_include`：可选，预编译 include 根（相对 bundle 根，如 `precomp/lib`）
- `precomp_ok`：Bool（默认 true；编译失败/`mode=none` 写 false，Precache 必须拒绝复用并回退现场编译/直跑）
- `precomp_error`：`precomp_ok=false` 时的原因
- `created_at`：ISO 时间

校验键（任一不等 = cache miss / 拒绝复用，回退现场编译或直跑，不报错中断）：
`raku`、`moar`、`backend`、`os`、`arch`、`source_digest`、`deps_digest`，另加 `bundle_id` 复算、
bundle 所在平台目录 tag 与 `platform.tag` 一致、`provides.*.precomp` 文件存在、`precomp_ok=true`。

写入原子性：临时目录写完副本/缓存 → `manifest.json` 最后写入临时目录 → 目录 rename 到最终路径。

两份 fixture：

- 合法（win-x64）：`docs/fixtures/precomp-manifest.valid.json`
- 平台不匹配（linux-x64，同一 win 环境必须拒绝）：`docs/fixtures/precomp-manifest.platform-mismatch.json`

## 3. bin launcher 分派（RakuPM 生成到 `<target>/bin/`）

启动器保留原有 `RAKULIB=inst#<target>/site`（保留用户原 RAKULIB）、store 入口缺失检查、
`RAKUPM_RAKU` 绝对路径回退；新增 `MANIFEST='<绝对路径>'` 与分派：

**策略（v1.14.0 实测后调整）：默认直跑；Precache 分派为显式 opt-in。**
原因：Rakuish 真实安装实测，`precache run --manifest` 的脚本子进程模式下
（shim 启动 + worker spawn 新 raku 子进程）warm 约 2.0 s，而直跑约 1.1 s；
对短命令/脚本形态 Precache 反而更慢。保留 opt-in 供需要预加载/预编译缓存的场景与后续
`eval` 路径使用。

1. 未设置 `RAKUPM_PRECACHE`，或 `RAKUPM_PRECACHE=0`，或 `PRECACHE_DISABLE=1` → 直跑 `raku "$SRC" "$@"`；
2. 显式启用：`RAKUPM_PRECACHE=<客户端路径>`（存在则可执行）或 `RAKUPM_PRECACHE=1`
   （按顺序找 `<target>/bin/precache(.bat/.cmd/.exe/.ps1)` → PATH `precache`）；
3. 启用且 manifest 存在、客户端存在 → `precache exec --manifest "$MANIFEST" --direct "$SRC" -- "$@"`；
   客户端按 manifest profiles 匹配原始 argv，命中走常驻语义 profile worker，否则/失败时
   直跑 `--direct` 指定的原入口一次（G5）；启动器不再二次直接运行（避免副作用重复）；
4. 否则直跑 `raku "$SRC" "$@"`。

环境变量语义汇总：`RAKUPM_PRECACHE` 空/未设 = 默认直跑；`0` = 强制直跑；
`1` = 启用并用默认查找；`<路径>` = 启用并指定客户端。`PRECACHE_DISABLE=1` 始终强制直跑。

Windows `.bat`：ASCII 注释、CRLF、`goto` 标签，避免括号块提前展开 `%errorlevel%`；
仅 `errorlevel 9009`（命令找不到）回退绝对路径 raku，`exit 1/42` 不重跑。
`.ps1` 用 `&` 与 `@args` 透传。

## 4. Precache 接口

### 4.1 `precache exec`（语义 profile 入口，launcher opt-in 使用）

```
precache exec --manifest <path/to/precomp-manifest.json> --direct <entry-script> -- <argv...>
```

- 客户端请求 daemon op `profile-exec`（带 manifest、原始 argv、cwd、client_tty、timeout）；
- daemon 校验 manifest → 按 `profiles.*.match.argv` 匹配原始 argv；
- 命中：按 adapter 模块生成 bootstrap，在 worker 编译期 `use <adapter>;` 绑定 handler，
  常驻复用；adapter 返回 `%( fallback => True, reason )` 或
  `%( fallback => False, exit, out, err )`，daemon 以 chunk/done 帧回传 stdout/stderr/exit；
- 未命中/校验失败/worker 启动失败/adapter fallback/daemon 不在 → 客户端只直跑
  `--direct <entry-script>` + 原 argv 一次（G5），并记 metrics；
- timeout/worker 异常退出 → 124/70，不重复执行；
- status/doctor 展示 `profile_workers` 与 bundle `hits/failures/last_reason`。

### 4.2 `precache run`（脚本入口，保留兼容）

```
precache run --manifest <path/to/precomp-manifest.json> -- <entry-script> [args...]
```

- 客户端解析 manifest 存在性；请求 daemon op `run-manifest`；
- daemon 不在/协议错/busy/校验失败/worker 无法启动（脚本尚未运行）→ 直接执行
  `raku <entry-script> [args...]`（保留 exit code；stdin 管道已预读时回放给子进程）并记 metrics；
- daemon 校验：manifest schema/字段/平台五键与 tag/目录 tag/bundle_id/`precomp_ok`/provides.precomp 文件/include；
- preload 合并：daemon 全局 preload（来自 Preload::resolve）+ manifest `preload`；
- worker 按 isolation（auto 取 manifest 提示，非法回落 shared）复用/启动；
  worker argv 带 `-I<manifest include>...` 与 preload CSV；子进程继承 include、cwd、stdin、args、exit；
- 脚本已开始执行后超时/worker 异常退出 → 返回 124/70，不重复执行副作用；
- status/doctor 展示 bundle 摘要：`bundle_id/package/version/platform/preload_count/hits/failures/last_reason`。

### 4.3 项目运行配置 `precache.json`

```json
{
  "manifest": "<可选：RakuPM precomp-manifest.json 路径>",
  "reach": { "entry": "lib/Rakuish/Tier1.rakumod", "mode": "eval" },
  "include": ["lib"],
  "precache": {
    "isolation": "shared",
    "autostart": false,
    "fallback": "direct",
    "preload": ["Rakuish::Audit", "Rakuish::Startup", "Rakuish::Tier1"]
  }
}
```

预加载来源优先级（`Precache::Preload::resolve`）：
`PRECACHE_PRELOAD` > `precache.json preload` > `precache.json reach` > RakuPM manifest
（`PRECACHE_MANIFEST` 或 `precache.json` 的 `manifest` / `precache.manifest` / `raku-pm.manifest`）> none。
`precache.autostart/isolation/fallback` 只影响本项目，不写入包 manifest 事实字段。

## 5. Reku CLI/JSON 契约（Reku 1.6.0）

| 命令 | JSON 字段（稳定） |
|---|---|
| `reku files [dir] --json` | `{ok, root, count, files:[相对路径/正斜杠]}` |
| `reku lint [dir] --json` | `{ok, files, findings:[{rule,file,line,col,msg}], baselined, baseline-written, ...}` |
| `reku fmt [dir] --json` | `{ok, files, changed, results:[{path,formatted,changed,error}]}` |
| `reku check [dir] --json` | `{ok, hard_lint, fmt_changed, fmt_errors, lint, fmt}` |
| `reku reach <entry> [dir] --mode=eval --json` | `{schema, entrypoint, mode, reachable_modules, unreachable_modules, confidence, unresolved, compile_time_effects, content_digest}` |

RakuPM adapter 查找顺序：`RAKUPM_REKU`（显式路径；不存在/空 = 禁用并返回 unavailable）→
`<target>/bin` → PATH；RakuPM 不 `use Reku`/`use Precache` 作为编译依赖。

## 6. 安装期 warmup 语义与 `install --json` 回执（1.18.0）

- **默认**：`raku-pm.precache.warmup` / `warmup-code` 非空时，安装/晋升后在目标 CUR::Installation
  上执行 `warmup-site`，写入 `site/precomp`（行为与 1.16.0 相同）。
- **`--precompile=none`**：视为「完全不预编译」，安装期 **不执行** `warmup-site`，`site/precomp`
  不产生新文件；`skip_reason = "precomp-mode-none"`。
- **`--no-warmup`**（`install`/`reinstall`/`upgrade`/`self-upgrade`）或环境变量
  `RAKUPM_NO_WARMUP=1`：即使 `--precompile=auto|all` 也跳过安装期预热；
  `skip_reason = "no-warmup-flag"`。两者同时成立时 `precomp-mode-none` 优先。
- **ledger**：实际预热写条目 `warmup`（`ok`/`warmed`/`modules`/`code`/`warnings`）；
  声明了 warmup 但被跳过写 `warmup-skipped`（`declared`/`reason`/`modules`/`code`），
  并清除旧 `warmup`。人类日志打印 `跳过安装期预热（<reason>）`。
- **`raku-pm/install` 回执的 `warmup` 摘要**（既有字段 `requested`/`ok`/`packages`/`warnings` 不变）：

| 字段 | 类型 | 说明 |
|---|---|---|
| `requested` | bool | 本次变更条目中是否有实际执行过预热的包；跳过时为 `false` |
| `ok` | bool | 实际预热项是否全部成功；没有实际预热时为 `true` |
| `packages` | array<object> | 实际预热的包（`name`/`version`/`ok`/`warmed`/`modules`/`code`/`warnings`） |
| `warnings` | array<string> | 所有实际预热项的告警合并 |
| `declared` | bool | 变更条目中是否声明了 warmup（含被跳过项） |
| `skipped` | bool | 是否存在被显式跳过的 warmup |
| `skip_reason` | string | 跳过的原因（`precomp-mode-none` / `no-warmup-flag`，多个用逗号连接）；无跳过为 `""` |
| `skipped_packages` | array<object> | 被跳过的包（`name`/`version`/`reason`/`modules`/`code`） |

Datum 的冷装/热装观测可继续读取 `precomp_mode` 与 `warmup.requested`/`warmup.ok`/`warmup.packages`；
新增字段只增不改，便于区分「未声明 warmup」与「已声明但被跳过」。
