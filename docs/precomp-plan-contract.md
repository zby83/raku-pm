# `raku-pm precomp plan` 契约（`raku-pm/precomp-plan` v1）

面向 Precache P4 与 Datum 的只读计划接口。命令读出「按当前规则将会怎样预编译」，
供上游消费 / 生成建议 / 做校验，**自身不产生任何副作用**。

## 命令

```
raku-pm precomp plan [<目录>|<已安装包名>] [--version=X]
                     [--mode=auto|all|none] [--from-suggest=<JSON 文件>] [--json]
```

- 位置参数省略时等于 `.`。若它是存在的目录，则读该目录的 `META6.json`（`source.kind = "directory"`）；
  否则按已安装包名在 `<target>/installed.json` + `<target>/store/` 里查找
  （`source.kind = "installed"`）。`--version` 只用于已安装包名查找。
- `--mode` 默认 `auto`（`auto` / `all` / `none`）；与 `precomp --mode` 同义。
- `--from-suggest=<文件>` 消费 Precache 的 `precache-suggest-1` JSON：把
  `meta6_draft.raku-pm.precache` 与 `meta6_draft.provides` 叠加到 META6 的**内存副本**上
  计算计划；**不会**写回 `META6.json`，也不会把草稿里的建议模块落到磁盘。
- `--json`：stdout 只输出一份 `raku-pm/precomp-plan` v1 JSON；人类日志/错误走 stderr。
  不带 `--json` 时输出人读摘要（退出码语义相同）。

## 保证

1. **只读 / 无副作用**：不写 `META6.json`、不写 `target` 下任何目录（store/site/precomp/
   installed.json/缓存）、不生成 bundle、不跑 `warmup-site`、不取写锁、不构造 `Client`。
   项目 META6 与计划计算前的字节完全一致。
2. **字段冻结**：下面 v1 字段名、类型、语义在本 schema_version 内不改名、不删除、不改类型。
   新字段只能在 `schema_version` 升级时加入；下游解析器必须忽略不认识的字段。
3. **与安装/预编译同一套规则**：`plan` 直接来自 `RakuPM::Precomp::plan-precomp`，不另写
   一份规则。`--no-warmup` 只影响安装期预热，不改变本计划（计划只描述预编译闭包）。
4. 退出码：`0` = `ok=true`；`1` = `ok=false`（`error` 给出原因；`--json` 时仍输出完整回执）。

## 顶层字段

| 字段 | 类型 | 说明 |
|---|---|---|
| `schema` | string | 固定 `"raku-pm/precomp-plan"` |
| `schema_version` | int | 本契约为 `1` |
| `command` | string | 固定 `"precomp plan"` |
| `ok` | bool | 成功为 `true` |
| `exit_code` | int | 0 / 1 |
| `error` | string | 失败原因；成功为 `""` |
| `tool` | object | `{name: "RakuPM", version: "<raku-pm 版本>"}` |
| `source` | object | 计划的发行版来源（见下） |
| `request` | object | 本次请求参数（见下） |
| `plan` | object | 预编译计划（见下） |
| `suggestions` | object | Precache 建议草稿消费情况（见下） |
| `writes` | array | **恒为空数组**；显式声明本次没有写任何文件 |
| `started_at` | string | ISO-8601 起始时间 |
| `finished_at` | string | ISO-8601 结束时间 |
| `duration_s` | number | 耗时（秒，毫秒精度） |

### `source`

| 字段 | 类型 | 说明 |
|---|---|---|
| `kind` | string | `"directory"` 或 `"installed"` |
| `path` | string | 发行版根目录绝对路径（目录本身或 store 里的来源目录） |
| `name` | string | META6 `name` |
| `version` | string | META6 `version` |
| `auth` | string | META6 `auth`（缺省 `""`） |

### `request`

| 字段 | 类型 | 说明 |
|---|---|---|
| `mode` | string | 生效的 `--mode`：`auto` / `all` / `none` |
| `version` | string | 请求的 `--version`（未给为 `""`） |
| `from_suggest` | string | 请求的 suggest 文件绝对路径（未给为 `""`；文件不存在时仍回显请求路径） |

### `plan`

与 `RakuPM::Precomp::plan-precomp` 的产出对齐（键名转 snake_case）：

| 字段 | 类型 | 说明 |
|---|---|---|
| `entry` | string | 入口**文件路径**（项目根相对，如 `lib/MyProj/CLI.rakumod` / `bin/app`；须命中 `provides` 的 value 或 `bin` 的 source，**不是模块名**；来自 `raku-pm.precache.entry` 或草稿覆盖，无效/无则 `""`） |
| `req_mode` | string | 作者在 `raku-pm.precache.mode` 里写的模式（无则 `""`） |
| `isolation` | string | 隔离设置（无则 `""`） |
| `modules` | array\<string\> | 本次计划要预编译的模块顺序列表（由 mode + entry/preload + Reku reach 得出） |
| `preload` | array\<string\> | 生效的 preload 列表（作者声明原样保留；`--mode=none` 时 `modules` 为空但作者 preload 仍透传） |
| `provides` | object | 模块 → 源文件相对路径（生效的 provides） |
| `bins` | array\<object\> | 每个元素 `{name: string, source: string}` |
| `profiles` | object | profile 名 → 原始 profile 定义（值结构由 META6 作者提供，原样透传） |
| `warmup` | array\<string\> | 作者声明的 warmup 模块（安装期预热用；计划本身不执行） |
| `warmup_code` | string | 作者声明的 `warmup-code`（无则 `""`） |
| `warnings` | array\<string\> | `plan-precomp` 的告警（非法项、fallback 等） |

`entry` 的取值是项目根相对的文件路径（源码模块文件或 `bin` 脚本），**不是**模块名；实现会在
计划阶段校验它必须存在且命中 `provides` 的 value 或 `bin` 的 source，否则告警（`warnings`）
并置为 `""`。

失败时 `plan` 仍保留全部键，列表为空、字符串为空、对象为空。

### `suggestions`

| 字段 | 类型 | 说明 |
|---|---|---|
| `consumed` | bool | 是否读入了 `--from-suggest` JSON 对象（未传/文件缺失/非 JSON 对象为 `false`；schema 校验失败时仍为 `true`，以 `ok`/`error` 为准） |
| `source` | string | 同 `request.from_suggest` |
| `schema` | string | 输入的 suggest schema（成功消费时为 `"precache-suggest-1"`；否则 `""`） |
| `confidence` | string | suggest 的 `confidence` 透传（无则 `""`） |
| `draft` | object | 仅视图：`{write_ready: bool, provides: object, precache: object}`；未消费时三者为 `false`/`{}`/`{}` |
| `applied_fields` | array\<string\> | 草稿相对当前 META6 会改动的点分路径，按字典序排序。形如 `raku-pm.precache.entry`、`raku-pm.precache.preload`、`raku-pm.precache.profiles`、`provides.Foo::Adapter`；未变化的不列出 |
| `warnings` | array\<string\> | suggest 顶层 `warnings` 透传 |

`applied_fields` 是「如果现在把草稿写回 META6，会动哪些键」的精确清单；本命令只报告、
不落盘。空数组表示草稿与当前 META6 一致。排序是**跨分组全局字典序**（不是先分组再排）。

可执行定义：`tools/PrecompPlanContract.rakumod`（校验器，`validate-receipt` /
`validate-suggest`）、`tools/check-precomp-plan.raku`（CLI 校验器，可对文件/stdin 运行，
不合契约非零退出）、`t/precomp-plan-contract.t`（契约级测试）。消费方对接说明与示例见
[`docs/precomp-plan-consumer-guide.md`](precomp-plan-consumer-guide.md)。

## 示例（成功 + 消费 suggest 草稿）

```json
{
  "schema": "raku-pm/precomp-plan",
  "schema_version": 1,
  "command": "precomp plan",
  "ok": true,
  "exit_code": 0,
  "error": "",
  "tool": { "name": "RakuPM", "version": "1.18.0" },
  "source": {
    "kind": "directory",
    "path": "C:/work/MyProj",
    "name": "MyProj",
    "version": "0.1.0",
    "auth": "zef:me"
  },
  "request": { "mode": "auto", "version": "", "from_suggest": "C:/work/suggest.json" },
  "plan": {
    "entry": "lib/MyProj/CLI.rakumod",
    "req_mode": "auto",
    "isolation": "auto",
    "modules": ["MyProj::CLI", "MyProj::Core"],
    "preload": ["MyProj::CLI"],
    "provides": { "MyProj::CLI": "lib/MyProj/CLI.rakumod", "MyProj::Core": "lib/MyProj/Core.rakumod" },
    "bins": [],
    "profiles": {},
    "warmup": ["MyProj::Core"],
    "warmup_code": "",
    "warnings": []
  },
  "suggestions": {
    "consumed": true,
    "source": "C:/work/suggest.json",
    "schema": "precache-suggest-1",
    "confidence": "high",
    "draft": {
      "write_ready": true,
      "provides": { "MyProj::Adapter": "lib/MyProj/Adapter.rakumod" },
      "precache": { "entry": "lib/MyProj/CLI.rakumod", "preload": ["MyProj::Adapter"] }
    },
    "applied_fields": ["provides.MyProj::Adapter", "raku-pm.precache.preload"],
    "warnings": []
  },
  "writes": [],
  "started_at": "2026-12-22T10:00:00.123456+08:00",
  "finished_at": "2026-12-22T10:00:00.234567+08:00",
  "duration_s": 0.111
}
```

## 错误回执

失败（目录不存在 / 无 `META6.json` / 找不到已安装包 / suggest schema 不是
`precache-suggest-1` 等）时：`ok=false`、`exit_code=1`、`error` 为中文原因，`plan` 为空壳，
其余字段保持同形（`--json` 仍输出整份回执）。

## 给下游消费者

- **Precache P4**：`suggestions.applied_fields` + `plan` 可用于展示「建议应用后预编译计划」；
  若要落盘，由 P4 自己决定并显式执行，`precomp plan` 永不改 META6。
  `suggestions.draft` 原样回显草稿，便于核对。
- **Datum**：`plan.modules` / `plan.entry` / `plan.warmup` / `request.mode` 是稳定字段；
  `writes` 恒为 `[]`，可用于断言只读。Datum 的安装期观测仍走 `raku-pm install --json`
  回执（`warmup.requested` / `warmup.ok` / `precomp_mode`）。
