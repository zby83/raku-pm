# `raku-pm precomp plan` 消费方对接指南（Precache C3 / P4）

面向 **Precache C3**（以及后续 P4 / Datum）：说明怎么调用 `raku-pm precomp plan`、
怎么读 `raku-pm/precomp-plan` v1 回执、怎么把它接到「一键写 META6 / 文件」与「差分基准」
两类场景。契约正文字段表见 [`docs/precomp-plan-contract.md`](precomp-plan-contract.md)。

- 契约标识：`raku-pm/precomp-plan`，`schema_version = 1`（字段冻结，新增字段只能走 v2）
- 输入建议载荷：`precache-suggest-1`（Precache `Precache::Suggest` 产出）
- 副作用：**零**。不写 META6、不生成文件、不建 `--target`、不装包；回执 `writes` 恒为 `[]`
- 样例夹具：
  - 输入 `precache-suggest-1`：`docs/fixtures/precache-suggest.sample.json`
  - 输出 `raku-pm/precomp-plan` v1：`docs/fixtures/precomp-plan.sample.json`
- 独立校验器：`tools/check-precomp-plan.raku`（可对文件或 stdin 校验，非零退出即不合契约）

---

## 1. 怎么调用

```bash
# 本地发行版目录（默认当前目录）
raku-pm precomp plan <目录> [--mode=auto|all|none] [--from-suggest=<suggest.json>] --json

# 已安装包（只读查 --target 的 ledger + store，不装包）
raku-pm precomp plan <包名> [--version=X] [--mode=auto|all|none] [--from-suggest=<json>] --json
```

- `--json` 时 **stdout 只有一份 JSON 对象**（无日志、无进度）；警告/诊断走 stderr。
  消费方应直接 `from-json` 整段 stdout，并把 `--from-suggest` 传**绝对路径**（相对路径
  按子进程 cwd 解析）。
- 成功 `ok=true` / `exit_code=0`；失败仍输出**完整同形信封**：`ok=false`、`exit_code=1`、
  `error` 为中文原因、`plan` 为空壳（所以 `--json` 下不要只看进程退出码，要同时看 `ok`）。
- 进程退出码与 `exit_code` 一致（成功 0，失败 1）；用法错误（未知参数等）不走 JSON，直接非零退出。

Raku 侧最小调用（Precache 可直接抄）：

```raku
use JSON::Fast;

my $p = run($raku, '-I', $raku-pm-lib, $raku-pm-bin,
            'precomp', 'plan', $project-dir,
            "--from-suggest=$suggest-abs-path", '--json',
            :out, :err);
my Str $out = $p.out.slurp(:close);
$p.err.slurp(:close);
my %r = from-json($out);          # 失败也是合法 JSON

die "契约版本不符：%r<schema_version>" unless %r<schema> eq 'raku-pm/precomp-plan'
    && %r<schema_version> == 1;
unless %r<ok> {
    note "precomp plan 失败：%r<error>";
    # 仍可读 %r<plan>（空壳）与 %r<suggestions>（consumed/schema 用于定位）
}
```

独立校验（建议 Precache 测试里常备，防止字段漂移）：

```bash
raku tools/check-precomp-plan.raku receipt.json        # 人读：ok / FAIL + 违规列表；rc 0/1/2
raku tools/check-precomp-plan.raku receipt.json --json # {file, ok, errors, schema, schema_version}
raku-pm precomp plan . --from-suggest=s.json --json | raku tools/check-precomp-plan.raku - --json
```

它校验：顶层/嵌套字段**冻结**（多一个少一个都 FAIL）、类型、`schema`、`schema_version==1`、
`writes == []`、`applied_fields` 字典序与格式、`ok`/`exit_code`/`error`/错误信封空壳、
`source.kind`/`request.mode` 枚举、时间戳 ISO-8601 等。Precache 自己再补一条
「`suggestions.draft` 与送入的 `meta6_draft` 一致」即可。

---

## 2. 回执怎么读

顶层（顺序无意义，键名冻结）：

| 字段 | 读法 |
| --- | --- |
| `schema`, `schema_version` | 先校验：`raku-pm/precomp-plan` + `1`，否则拒绝消费 |
| `ok`, `exit_code`, `error` | 先看 `ok`；失败时 `error` 是给人看的，**不要**解析其文本做分支 |
| `tool.name`, `tool.version` | 诊断/日志用（`RakuPM` / 版本号） |
| `source.kind` | `"directory"`（源目录）或 `"installed"`（ledger+store）；`name`/`version`/`auth`/`path` |
| `request.mode` | `auto` / `all` / `none`；`request.from_suggest` 回显传入路径（含无效路径） |
| `plan.entry` | 有效入口**文件路径**（项目根相对，如 `lib/MyProj/CLI.rakumod` / `bin/app`，**不是模块名**；须命中 `provides` 的 value 或 `bin` 的 source，否则告警并置空；消费 suggest 时可用草稿覆盖，否则来自 META6 `raku-pm.precache`） |
| `plan.req_mode` | 有效模式 |
| `plan.isolation` | `auto` / `none` / `process`（空串 = 未声明） |
| `plan.provides` | 模块 → 源文件映射（已合并草稿**新增**的 provides） |
| `plan.bins` | `[{name, source}]`（已合并草稿 bins；保持或新增） |
| `plan.profiles` | `{name: {adapter: {module, handler}, protocol, match: {...}, ...}}`，只含有效/草稿绑定的 profile |
| `plan.modules` | 本次会被预编译的模块集合（`auto` 按入口闭包/`provides`；`all` 全部；`none` 为空） |
| `plan.preload` | 预加载模块顺序（eager 闭包，含草稿覆盖） |
| `plan.warmup` | 声明式 warmup 模块列表（若有） |
| `plan.warnings` | 计划阶段警告（字符串数组） |
| `suggestions.consumed` | 是否读入了 `--from-suggest` JSON 对象（文件缺失/非 JSON 对象 = `false`；schema 不符仍 `true`） |
| `suggestions.schema` | 成功消费为 `"precache-suggest-1"`；未消费为 `""`；失败保留输入值（判 `ok` 为准） |
| `suggestions.confidence` | suggest `confidence` 透传（未消费 `""`） |
| `suggestions.draft` | 仅视图：`{write_ready, provides, precache}`，即送入的 `meta6_draft` 子集；未消费时 `false/{}/{}` |
| `suggestions.applied_fields` | 草稿相对**当前 META6** 会改动的点分路径，**全局字典序**（如 `provides.Fixture::Adapter`、`raku-pm.precache.preload`、`raku-pm.precache.profiles`）；未变化不列；空数组 = 已同步 |
| `suggestions.warnings` | suggest 顶层 `warnings` 透传 |
| `writes` | **恒为 `[]`**。若哪天非空即为契约破坏，消费方应直接报错 |
| `started_at`, `finished_at`, `duration_s` | ISO-8601 字符串 / 秒数（诊断用，**不要**纳入差分比较） |

判定草稿是否可用：

```raku
my Bool $usable = %r<ok> && %r<suggestions><consumed>
    && %r<suggestions><schema> eq 'precache-suggest-1'
    && %r<suggestions><draft><write_ready>;
```

> 注意：`plan.*` 是「叠加草稿之后」的视图（内存里合并，不落盘）；`suggestions.draft`
> 是草稿原文回显；`applied_fields` 是「落盘会改哪些键」的清单。三者配合即可闭环。

---

## 3. 场景 A：一键写 META6 / 文件（由 Precache 执行写盘）

`precomp plan` 永远不写盘。Precache 的「一键应用建议」流程建议：

1. 调 `precomp plan <dir> --from-suggest=<suggest.json> --json`，先校验契约与 `ok`；
2. 若 `suggestions.draft.write_ready` 为 `false`，向用户展示 `error`/`suggestions.warnings`，停止；
3. **写回范围以 `applied_fields` 为准**：只改草稿里列出的键，不整文件覆盖、不碰原文件其他字段；
   写入后 `META6.json` 重新序列化即可（保留 `provides` 里既有条目，按草稿合并新增/覆盖）；
4. 需要落盘的**源文件**只有两类（由 Precache 自己生成）：
   - `meta6_draft.provides` 里新增的 adapter 模块 → 写到对应 `lib/...rakumod`
     （路径在 `applied_fields` 中体现为 `provides.<模块>`，值即 `draft.provides<模块>`）；
   - 如有 `meta6_draft.bin` 新增脚本 → 写到对应 `bin/...`（值见 `draft.precache` 同源字段）。
   写入用**原子替换**（写临时文件再 rename），并在写入前检查目标是否存在（已存在则提示冲突，
   不静默覆盖用户代码）；
5. 写完后**重跑一次** `precomp plan <dir> --json`（不带 suggest）：此时若
   `suggestions.applied_fields` 为空且 `plan.*` 与上次带草稿的结果一致，说明写回已对齐；
6. 展示给用户：`applied_fields`（改了哪些键）、`plan.modules`/`plan.preload`
   （建议应用后预编译范围）、`suggestions.warnings`（如 lazy require 提示）。

伪代码：

```raku
my %r = plan-with-suggest($dir, $suggest);
die %r<error> unless %r<ok>;
die '草稿未就绪' unless %r<suggestions><draft><write_ready>;

# 1) 源文件：只写草稿新增的 provides 对应文件
for %r<suggestions><draft><provides>.kv -> $mod, $rel {
    next if %r<source><kind> eq 'installed';
    write-if-absent($dir.add($rel), render-adapter($mod));
}
# 2) META6：按 applied_fields 合并（provides/raku-pm.precache 两棵子树）
my %meta = read-meta6($dir);
merge-precache-draft(%meta, %r<suggestions><draft>);
atomic-write-json($dir.add('META6.json'), %meta);

# 3) 自检：重跑应显示 applied_fields == []
my %verify = plan($dir);
die '写回未对齐' unless %verify<ok> && %verify<suggestions><applied_fields>.elems == 0;
```

> 反例：不要把 `suggestions.draft.precache` 整个键直接 `%meta<raku-pm><precache> = ...`
> 覆盖——草稿里没有的既有字段（如用户自定义 warmup）会丢；本命令的合并语义是
> 「草稿键覆盖既有 + 既有未覆盖键保留」，写回时也应保持同一语义。
> `source.kind == 'installed'` 时没有源目录可写，只能展示计划，不能一键落盘。

---

## 4. 场景 B：差分基准（baseline vs candidate）

用于展示「建议前/后」或回归比较。做法：同一目录跑两次，**只比稳定字段**：

```bash
raku-pm precomp plan <dir> --json > base.json                       # baseline
raku-pm precomp plan <dir> --from-suggest=<suggest.json> --json > cand.json
```

比较时**排除**：`started_at`、`finished_at`、`duration_s`、`tool.version`、
`request.from_suggest`、`suggestions`（除需要展示的部分）、`source.path` 若为临时目录。

建议比较键：

- `plan.entry`、`plan.req_mode`、`plan.isolation`
- `plan.modules`（排序后比集合）、`plan.preload`（**顺序敏感**）、`plan.warmup`
- `plan.profiles` 的键集合与各 profile 的 `adapter.module`/`match`
- `plan.provides`（新 spec 是旧 spec 的超集时应只有新增键）
- `suggestions.applied_fields`（candidate 相对 baseline 的改动清单）

Raku 示例：

```raku
sub fingerprint(%r) {
    %(
        entry      => %r<plan><entry>,
        req_mode   => %r<plan><req_mode>,
        isolation  => %r<plan><isolation>,
        modules    => %r<plan><modules>.sort.List,
        preload    => %r<plan><preload>.List,        # 保序
        warmup     => %r<plan><warmup>.sort.List,
        profiles   => %r<plan><profiles>.keys.sort.List,
        provides   => %r<plan><provides>,
        applied    => %r<suggestions><applied_fields>.List,
        warnings   => %r<plan><warnings>.sort.List,
        writes     => %r<writes>.List,               # 恒 []
    )
}
my %base = from-json('base.json'.IO.slurp);
my %cand = from-json('cand.json'.IO.slurp);
my Bool $same-plan = fingerprint(%base) eqv fingerprint(%cand);
```

注意：

- `plan.modules` 在 `mode=auto` 下取决于 Reku 可达性分析；无 Reku 或 Reku 版本漂移时可能从
  `entry` 退化为 `provides` 全集，并可能伴随 `plan.warnings`（如「Reku 不可用/版本不符」）。
  差分时把 `plan.warnings` 一起比，避免把环境漂移误判成建议效果。
- 无 suggest 时 `suggestions` 是固定空壳（`consumed=false`、`schema=""`、`applied_fields=[]`、
  `draft={write_ready:false, provides:{}, precache:{}}`），可直接做 baseline 断言。
- `mode=none` 只影响 `plan.modules`（空），`plan.preload` 仍透传声明值——可用于校验
  「声明是否被正确合并」而不触发重编译。

---

## 5. 失败/边界速查

| 情况 | `ok` | `consumed` | 说明 |
| --- | --- | --- | --- |
| 未传 `--from-suggest` | true | false | 正常基线计划 |
| suggest 文件不存在 / 非 JSON 对象 | false | false | `error` 指出路径/解析问题 |
| suggest `schema != precache-suggest-1` | false | true | `suggestions.schema` 保留输入值 |
| suggest `ok=false` | false | true | `error` 透传 suggest 的 `error` |
| suggest 缺 `meta6_draft` | false | true | `error` 指出缺字段 |
| META6 缺/坏、目录不存在、未知包 | false | 视传入 | `plan` 为空壳，`writes=[]` |

失败回执同样是完整 v1 信封，`tools/check-precomp-plan.raku` 对错误信封也会判 ok
（它校验的是**形状**，不要求业务成功）。因此消费方流程应为：先过契约校验，再判 `ok`。

## 6. 版本与兼容约定

- 本次消费面为 **v1**：字段冻结。任何新增字段/语义变化都升 `schema_version=2`，
  届时消费方按 `schema_version` 分支并拒绝未知版本。
- `tools/check-precomp-plan.raku` 与 `t/precomp-plan-contract.t` 是 v1 契约的可执行定义，
  如有歧义以二者 + `docs/precomp-plan-contract.md` 为准。
- Precache 侧不需要改任何代码即可对接：本命令只读项目与 `--target`，不依赖 Precache
  内部模块；`precache-suggest-1` 的 `meta6_draft` 结构按 Precache `Precache::Suggest`
  当前输出即可（样例见 `docs/fixtures/precache-suggest.sample.json`）。
