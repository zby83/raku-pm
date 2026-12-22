# CODEBUDDY.md

This file provides guidance to CodeBuddy Code when working with code in this repository.

## 仓库是什么

`RakuPM`（`META6.json` 里的 `name`；**版本号以 `META6.json` 为唯一事实来源，别在本文里硬编码**）——仿 Raku 官方包管理器 zef 分层架构的**教学用**包管理器。分两半：**消费侧**（找包/解析/下载/构建/测试/安装/升级/卸载/回收）与**生产侧**（作者侧，面向一个发行版目录，目前只有 `refresh`）。约 1 万行 Raku（`lib/`），模块清单以 `META6.json` 的 `provides` 为准（当前 30 个）+ 1 个 CLI。远端 `gitee.com/<发布者>/raku-pm`（master，公开仓库）。

不是玩具壳子：依赖解析、内容寻址存储、事务/世代回滚、`:from<native>` 跨系统探测、多索引合并都是真跑通的实现。README.md（中文）/ README.en.md（英文）是主要设计文档，架构、目录布局、设计取舍都写在里面，动手前先读对应章节。

## 常用命令

跑源码（**推荐**，比 `zef install .` 稳：预编译落在项目本地 `lib/.precomp`，与当前 raku 自洽，多 raku 版本环境不会指纹不匹配）：

```bash
raku -Ilib bin/raku-pm.raku <command> [args]     # 如 list / installed / search Foo / install .
raku -Ilib bin/raku-pm.raku help
```

装成命令：`zef install .`（Windows 下得到 `raku-pm.exe`）。依赖：`zef install --deps-only .`（JSON::Fast / HTTP::Tinyish / URI）。

测试（**一律走回归门禁脚本**，本地与 CI 共用同一条代码路径）：

```bash
raku tools/run-suite.raku                   # t/ + xt/ + 文档纪律（提交/推送前跑这个）
raku tools/run-suite.raku --no-xt           # 跳过 xt/（网络 / 重测试）
raku tools/run-suite.raku --docs-only       # 只验版本号与 provides 一致性（秒级）
raku tools/run-suite.raku --filter=native   # 只跑文件名含 native 的用例
raku -Ilib t/version.t                      # 单个测试（唯一可信的成败信号：进程退出码）
```

**不要用 `prove6` 判成败** —— 它会把「Subtest N doesn't have a plan」这类无害解析告警判成失败（exit=1），真实失败数为 0 也照样红。

## 回归门禁（`tools/run-suite.raku`）

这是**唯一**的测试判定口径。`.workflow/master-pipeline.yml` 里 CI 也只调它，避免出现「本地绿、CI 红」而让人怀疑门禁本身。

| 检查 | 内容 |
|---|---|
| `t/` | 逐个 `raku <file>` 取**真实退出码**；且强制**洁净**（输出含 `⚠` / `[RakuPM]` 即判失败，因为 zef install 会跑这一批，喷警告会让安装日志看着像崩溃） |
| `xt/` | 逐个取退出码，不判噪音（含重 / 网络 / 故意失败的集成测试） |
| 具名实参检查 | 扫 `lib bin t xt tools`，报出「具名实参名不在任何 routine 形参或 `has` 属性里」的调用点。**必要性**：`method` 会**静默忽略**未知具名实参（`sub` 会报错），编译器和运行时都不提示。实现 `tools/NamedArgCheck.rakumod`，CLI `tools/check-named-args.raku` |
| 文档纪律 | META6 版本 ↔ `README.md` / `README.en.md` 的 `RakuPM:ver<>` 示例 ↔ `Changes` 顶部条目三者一致；`provides` 与 `lib/` 下 `.rakumod` **互为全集**；`bin` 清单文件存在；`depends.runtime.requires` 无空项 |
| 暂存编译（`--precommit`） | `raku -Ilib -c` 编译本次 `git add` 的 `.rakumod` / `.raku` / `.pm6` / `.t` |

- **默认按 CPU 核数并行**（上限 8）：并发会让多个 raku 子进程同时**首次编译**同一份 `lib/*.rakumod`，偶发触发预编译缓存竞态（假失败 `===SORRY!=== Error while compiling`）；raku-pm 用两道安全网兜住（① 并发前串行预热 precomp；② 失败用例串行复验），故可默认并行。强制串行用 `--jobs=1`。
- 预提交钩子：`raku tools/install-hooks.raku` 把 `tools/git-hooks/pre-commit` 装进 `.git/hooks/`（跑 `--precommit`，秒级）。临时跳过：`git commit --no-verify`。
- `t/run-suite-docs.t` 是门禁自身的守护测试：文档纪律一旦漂移，`zef install` 的测试阶段就会红。
- 改了门禁脚本本身，**必须做变异验证**：人为破坏一处（改版本号 / 多加一个未声明的 lib 文件），确认它真的变红再恢复 —— 一个不会变红的门禁等于没有门禁（这是本项目 5 起「假绿测试」教训的直接对策）。
- **具名实参检查的白名单 `%ALLOWED`**（`tools/NamedArgCheck.rakumod`）：只放**项目外 API** 的具名参数，每条都写理由。新增前先问「这个名字能不能在项目源码里找到声明」—— **能就别加**，那说明扫描器漏收（漏收才是该修的）。加错会让真实的拼写错误被静默放行。
- 同理，**加扫描范围**（`:@dirs`）时要确认新目录里的代码确实会被正确解析；本检查器报的是「名字集合里没有」，集合是全项目的、不按被调方区分，所以抓的是**拼写 / 记忆错误**这类高发致命的，抓不到「名字合法但用错对象」的语义错误。
- **`xt/` 里有几个用例需要联网**（如 `xt/fetch.t` 要拉生态索引）。在无网 / 沙箱环境里它们会以 `HTTP::Tinyish … status=599` 失败。**别急着改代码**：把同一份测试在未改动的旧代码树上跑一次对比（`git archive HEAD | tar -x -C <tmp树>`，再 `raku -Ilib xt/<x>.t`），两次表现一致就是环境问题。这条「两边跑同一份诊断」的纪律来自 `CompUnit::Repository::Staging` 那次的教训。
- 本机沙箱还会拦 `reg.exe`（wrapper 代码要读 `HKCU\Environment` 判断 `PATHEXT`），表现为 `PROGRAM BLOCKED BY SECURITY POLICY` —— 同样是环境限制，真机不受影响。

## 架构

```
bin/raku-pm.raku    CLI：解析命令行 + 分发（延迟 require Client，version/help 不拖起模块图）
     │
RakuPM::Client      编排器，本身 does 四个 role：SelfManager / Tester / Git / Reporter
     │              （拆分只为避免上帝类，对外行为不变）
     ├─ Repositories      仓库【列表】：repositories.json 持久化、别名、环境变量
     ├─ Resolver          递归解析 + 冲突检测 + 拓扑排序 → 自底向上安装顺序
     │    ├─ Repository (role)  ── Local（本地目录，目录即索引）/ Ecosystem（远程 JSON 索引）
     │    │                      + Matching（「关键词↔发行版」匹配的唯一实现处；
     │    │                        search/store/installed 共用，纯函数、可离线单测）
     │    ├─ Version            语义化版本与约束匹配
     │    └─ Spec               规格串解析（Foo:ver<1.2.3> / Foo@1.2.3），零依赖，install 与查询共用
     ├─ Store        包存储（多版本共存 + MD5 内容指纹）
     ├─ Installer    store → CompUnit::Repository::Installation（target/site）+ 事务/世代 + bin wrapper
     │    ├─ InstallOptions   安装链的选项载体：7+ 个布尔开关收成一个对象往下传
     │    │                   （原先要在 6 层签名里各抄一遍，漏一处就「开关不起作用」）
     │    ├─ Ledger           账本 installed.json 的【唯一】读写入口
     │    │                   （格式/排序/损坏报错/序列化选项只有一处定义）
     │    ├─ Fs               递归删除 / 复制 / 遍历 / 体积的单一实现处
     │    │                   （急切收集目录句柄 + 统一跳过 .git/.precomp + 稳定排序）
     │    ├─ Installer::Generations      <target>/generations/ 的格式与生命周期
     │    │                   （id 分配 / before.json / meta.json / manifest.json / current / 裁剪）
     │    └─ Installer::ShellTemplates  bin wrapper 的三段平台 shell 模板（纯字符串函数）
     │                        （bash / cmd .bat / PowerShell .ps1；不碰文件系统与 CUR，可单独单测）
     ├─ Platform     平台差异的【唯一】出处（系统判别/路径分隔符/可执行后缀/MSYS 路径/
     │               强杀进程/库搜索路径/md5 命令与格式）。函数一律在【调用时】读 $*DISTRO，
     │               所以测试能用 `my $*DISTRO = Distro.new(:name('linux'))` 遮蔽，在任意
     │               机器上把三个平台的分支真跑一遍（t/platform.t）；t/platform-centralized.t
     │               禁止别处再直接写 $*DISTRO（要新分支就加到这里来）
     ├─ NativeLib    :from<native> 系统库探测（逻辑名 → 各系统文件名/搜索路径/安装命令）
     │               平台知识全部委托给 Platform；公开方法名保持不变
     ├─ FileLock     跨进程 flock，写命令串行化（可重入、超时报错、进程被杀自动释放）
     ├─ Cleaner      clean/gc，默认只试算，--yes 才删
     └─ Lock         锁文件（精确版本 + 指纹 + native-libs）

RakuPM::Author      生产侧（作者侧）：面向【一个发行版目录】。CLI 在构造 Client
                    **之前**直接分发它 —— 不进 Client 树、不碰 target、不进写锁
     └─ refresh     以磁盘为准重建 META6.json 的 provides（等价 mi6 的 AutoScanPackages）
```

安装流水线（`Client.!install-chain`）：resolve → fetch → build → store → test → install → lock。其中 build/store/test/install/lock 整体包在一个**事务**里，任一包失败就回滚 target，全成功才落一个世代。

git 安装走同一条流水线，唯一差别是「目标包源码从哪来」——`!install-chain` 接一个 `%source-override`（键 `"<name>\0<version>"`）指向 clone 目录，其余逐字相同。

## 磁盘布局

`$RAKUPM_TARGET/`（默认 `~/.raku-pm`）：`cache/`（索引 + 下载 tar 与解压目录，`dist/<发行版>/<版本>/`）、`store/<发行版>/<版本>/`（META.json + META6.json + lib/ + resources/ + `.digest` + `build.json`）、`site/`（★CUR::Installation，唯一模块搜索路径）、`git-cache/`、`installed.json`（账本，记 `reason: explicit|dependency`）、`raku-pm.lock`、`generations/`（回滚世代）。

`build.json` 是**构建痕迹旁车**（0.44.0 起）：记构建阶段做了什么 + 声明过却没生成的资源。
它**不进内容指纹**（`!fingerprint` 里与 `.digest` 同级跳过）—— 是「条目怎么产出的」的
记录而非发行版内容，带时间戳，计入会让每次重算都漂移。它存在的唯一理由：`Store` 只声明
磁盘上真实存在的资源（否则 `CUR::Installation` 装不上），于是「构建没跑成功 → 资源没生成」
在 `META6.json` 里被**静默剔除**、查无可查；旁车把被剔掉的原样留证，`verify` 才报得出来。

写锁落在 `<目标目录>/.raku-pm.run.lock`，旁边两个旁车：`.owner`（谁/在干什么/何时开始，
纯给人看）与 `.token`（**锁凭证**，0.45.0 起：持锁时下发随机 token 供子进程核对，释放即删）。
两者都另开文件而不写进锁文件本身 —— Windows 的 `LockFileEx` 是强制锁，持锁期间连【读】
锁文件都会被拒，而这两个恰恰是别人需要读的信息。

`store/` 是缓存，`site/` 是运行环境（仿 cargo 的 registry/cache + src）。包在 `site/` 里，要让 raku 找得到必须设 `RAKULIB="inst#$RAKUPM_TARGET/site"`（`raku-pm env` 生成；`inst#` 前缀不能省）。

## 环境变量

| 变量 | 作用 | 默认 |
|---|---|---|
| `RAKUPM_TARGET` | 安装根（store/site/git-cache/锁文件） | `~/.raku-pm` |
| `RAKUPM_REPO` | 本地仓库根（**调用级**，显式指定会覆盖配置里存的 local 路径） | `.` |
| `RAKUPM_ECOSYSTEM` | 生态索引兜底（逗号/分号分隔多个，URL 或别名） | zef |
| `RAKUPM_REPOS_FILE` / `RAKUPM_INDEX_TTL` | 仓库配置文件 / 索引缓存 TTL | — |
| `RAKUPM_NO_LOCK` / `RAKUPM_LOCK_FILE` / `RAKUPM_LOCK_TIMEOUT` | 写锁相关。`RAKUPM_NO_LOCK` 是**用户**逃生舱（设了就跳过锁，别写进自动化） | — |
| `RAKUPM_LOCK_TOKEN` | **内部**：持锁进程给子进程下的锁凭证（见下「锁凭证」），不手工设置 | — |
| `RAKUPM_RAKU` / `RAKUPM_TAR` / `RAKUPM_NO_GIT` / `RAKUPM_DEBUG` | 子进程与外部命令覆盖 | — |
| `RAKUPM_CI_XT` | CI 里设 `0` 可跳过 xt/ | 1 |

仓库配置优先级：`$RAKUPM_TARGET/repositories.json` > `RAKUPM_ECOSYSTEM` > 默认（0.36.8 起默认挂 **zef + cpan + rea** 三个索引 + `local`）。

## 扩展点

- `RakuPM::Repository`（role，`lib/RakuPM/Repository.rakumod`）：实现 `find-providers` / `all-distributions` / `available-versions` / `fetch-distribution` / `source-dir-for` / `id`；`versions-providing` 有基于 `available-versions` 的默认实现。`t/resolve-provides.t` 对「扫索引快路径」和「role 通用兜底」跑同一组断言，新增实现要过这两套。
- `RakuPM::HTTP::Backend`（role）：`get-text` / `download` / `get-text-conditional`（`ConditionalResponse` 也在这个文件里）。`RakuPM::HTTP` 是门面，**0.82.0 起单后端**（`RakuPM::HTTP::Tinyish`，底层系统 curl）：门面持一个后端实例（首次用到懒建；测试可用构造器 `:backend` 注入替身），加指数退避重试（±25% 抖动）。原先的 `%REGISTRY` / `@.order` / `RAKUPM_HTTP_BACKEND` / `register-backend` / 「加载失败自动回退」已全部移除。**请求头（如 `If-None-Match`）必须传给 `.get()`，不能塞进 `.new()`** —— 见《踩坑清单》。

## 测试约定

- `t/`（数量以目录为准，另有 `t/file-lock-helper.raku` 助手）是 `zef install` 会跑的那批，必须**安静**：任何往外喷 `⚠` / `[RakuPM]` 生产级警告的测试都要移到 `xt/`，否则安装日志看着像崩溃。`tools/run-suite.raku` 与 CI 都有洁净度守卫钉死这条。
- `xt/` 放重/网络/故意失败的集成测试，只判成败不判噪音。
- **改 if/else 或 fallback 分支，必须有人为触发该分支的测试**。本项目 5 起「假绿」全命中同一判据：**bug 存在时那条测试也是绿的**（`run(:env)` 假绿、`.bat` fallback 分支从未被执行、`$bad-bat ~~ s///` 是 no-op、单反斜杠夹具、锁内 env 污染）。写新分支时自问：如果把这个分支永远关掉，我的测试会红吗？
- **新增依赖类字段只需改两处**（0.42.0 起）：`Distribution.clone-with`（派生/克隆字段清单）
  与 `Distribution.from-index-row`（索引行归一）。**不要**再手工挑字段重建 Distribution ——
  历史上那样做过 3 处，于是 resources / git-deps / builder / build-depends / test-depends
  依次漏传。`t/distribution-fields.t` 是反射式守护：新增属性却没同步 `clone-with` 会立刻红。
- **新增安装开关只需加进 `RakuPM::InstallOptions`**（不要再往链上各层加 `Bool :$xxx` 参数）：
  链上 6 层只传这一个对象，漏传在结构上不可能发生。`xt/install-opts.t` 会验证开关真的
  传到了依赖（build/test/git）子链。
- **账本读写一律走 `RakuPM::Ledger`**（`entries` / `save` / `modify` / `modify-existing` /
  `remove` / `set-git-sha`）。不要在别处直接 `spurt(to-json(...))` installed.json ——
  `t/ledger.t` 覆盖主键、upsert 语义、semver 排序与损坏报错。
- **文件系统操作一律走 `RakuPM::Fs`**（`rm-tree` / `copy-tree` / `walk-files` / `dir-size`）。
  别再写本地 `for $d.dir { ... }` 递归：惰性迭代在 Windows 上会持住目录句柄让后续 rmdir 失败。
- **新增 CLI 命令/选项要登记进 `bin/raku-pm.raku` 的 `allowed-flags`**：CLI 会按白名单
  校验未知旗标（拼错必须报错，不能静默忽略）。`t/cli-flags.t` 覆盖两种位置的报错与生效。
- **构建阶段只走 `Client.!build-phase`**（0.44.0 起）：它返回「构建事实」交给
  `Store.put(..., build => %facts)` 落成 `build.json` 旁车。加字段只改这一处 ——
  此前 readmit 与新装两个分支各写一遍 `needs-build`/`ensure-phase-deps`/`run`/`die`。
  `t/build-trace.t` 覆盖六种情形（构建成功 / 资源缺失 / `--no-build` / 无需构建 /
  旧条目无痕迹 / 旁车不参与指纹）。改 `build.json` 的字段或 `verify` 的判定，
  必须同步这份测试。
- **`verify` 的构建类检查全部 `fixable=False`**：这类问题只能重装或看构建日志；
  凭空补一条痕迹只会把问题藏起来。别为了「让 `--fix` 看着更有效」而把它们标成可修。
- **平台判断只许写在 `RakuPM::Platform` 里**（0.47.0 起）：别处再直接用 `$*DISTRO` /
  `$*KERNEL` 会被 `t/platform-centralized.t` 拦下。加一个平台维度＝加到 Platform +
  在 `t/platform.t` 补**三平台**断言（那里用 `my $*DISTRO` 遮蔽，非当前平台的分支也能真跑）。
  该文件末尾还有一条「遮蔽不泄漏」的验收断言，别删。
- **读外部元数据做字符串比较前必须 `// ''`**（0.47.0 起）：`meta<name> eq 'X'` 这种写法
  会被 `t/meta-definedness.t` 静态拦下。那条测试同时用「同一份探针只差一行守卫」证明
  这行守卫是承重的 —— 它自己也做过阴性对照（注释里提到不该误报）。

## 踩坑清单

按类别整理，都是实际现场换来的（`.workbuddy/memory/2026-09-*.md` 有原始记录，代码里也有对应注释）。动手前扫一遍相关类别；踩到新坑请补进这里。

### Raku 语言级

- **`/` 是全局保留字符**：`$s.subst('/', X, :g)` 报 "Unrecognized regex metacharacter /"；`m{^/ (<[a..z]>) /}` 报 "Couldn't find terminator }"。正则里要写 `'/'` 或 `<[\/]>`。
- **正则补遗**：没有 `(?:...)` 非捕获组（`s/ \. raku (?: mod )? $//` 报 "Quantifier quantifies nothing"，拆成两条 `s///`）；`/.../` 里的 `"..."` 是**插值语法不是字面量**，要字面匹配用单引号 `'...'`；量词 `?` 必须写在引号外 —— `'https?://'` 才是「s 可选」，`'https?'` 里的 `?` 是字面问号，永远匹配不上。
- **数组里的 Hash 会被展平（踩过三次）**：`[%(a=>1,b=>2)]`、`[%rec]`、`@rows = ( %(a=>1) )` 全部摊成一堆单键 Hash / 独立 Pair，`%s<module>` 拿到 Nil。可靠写法只有**尾逗号单元素** `(%rec,)` 或 `.push(%(...))`。
- **单元素字面量退化**：`(<Adopted>)` 是 Str 不是 Positional（`Distribution.new(:provides(<Adopted>))` 报 expected Positional but got Str）→ 写 `['Adopted',]`；`:provides<Foo>` 同理退化成 Str → `:provides(['Foo'])`。同理 `{...}` 在 `[ { name => ... } ]` 里被解析成 **Pair 不是 Hash**，造索引数据要用 `from-json` 或 `%(...)`，否则 `$x ~~ Hash` 为 False 会误判「解析还有 bug」。
- **`my %h = <返回 Hash 类型对象的方法>` 在赋值语句本身就抛** "Odd number of elements found where hash initializer expected"，后面的 `unless %h` 根本执行不到；带 `--> Hash` 的方法里 `return Nil` 会被强转成 Hash 类型对象。找不到时返回空 Hash `{}`。
- **类型对象在 `//` / `without` 下算「未定义」**：查注册表要写 `%REGISTRY{$name}:exists`（`%REGISTRY{$name} // ...` 会漏掉注册的类型对象），区分类型/实例用 `~~ Mu:D`。**类型对象不能当「未找到」哨兵** —— `IO::Path` 类型对象调 `.e` 抛「Invocant must be an object instance」，要返回确定实例如 `IO::Path.new('___not-found___')`。
- **本 Rakudo 里 `try` 失败返回的是【Nil】而不是 Failure（守卫写成 `~~ Failure` 就是死代码）**：`my $r = try { die "x"; 'ok' }` → `$r` 是未定义的 Any，`$r ~~ Failure` 为 **False**、`.defined` 为 False、`// ` 兜底才生效。项目里曾有 `return Nil if $class ~~ Failure;` 这种守卫，结果「后端加载失败不回落、直接崩」（0.36.20 修）。判 try 结果一律用 `.defined` / `//` / `.so`；要区分「加载成功」与「失败」，让 try 块显式返回一个 True（`my $ok = try { require ::($v); True }`），因为类型对象也是未定义的。
- **Nil 在方法链上被静默吞噬**：`try { run('cygpath',...).out.slurp(:close).trim } // $cand` —— cygpath 不存在时 run 返回 Failure、`.out` 得 Nil、`.slurp` 得 `""`、`try` 只捕 Exception 不捕 Nil/空值，而 `""` 是 defined 所以 `//` 兜底不触发，最后 `$w.IO` 报 "Must specify a non-empty string as a path"。修法：显式查退出码 + `.chars` 判空。
- **IO 四连**：`.d` 对不存在的路径会抛 `X::IO::DoesNotExist`（只有 `.e` 安全返回 False），判断「目录不存在」一律用 `.e`；**`IO::Path.absolute` 返回的是 `Str` 而不是 `IO::Path`**（0.49.0 实测确认：`.^name` 就是 `Str`，`--> IO::Path` 的返回位置会当场报 "Type check failed for return value; expected IO::Path but got Str" —— 旧笔记记的「Windows 上触发条件未明」其实就是这个普遍行为）→ 拿回 IO::Path 要 `.IO` 或 `IO::Path.new(...)`；这版 Rakudo **没有 `IO::Path.relative-to`**，只有 `relative($base)`；**Raku 的 `/tmp` 解析成 `C:/tmp`**，与 bash（cygwin 映射 `$TMPDIR`）不是同一个目录，测试要用 `$*TMPDIR` + `cygpath -u`。
- **`IO::Path` 不会展开前导 `~`**（0.49.0 实测）：`'~/.raku-pm'.IO.absolute` → `<当前目录>/~/.raku-pm`，真的会去建一个字面叫 `~` 的目录。用户输入的路径（如 `--target=~/myenv`、`RAKUPM_TARGET`）必须在入口自己展 `~`（见 `RakuPM::Prefix.expand-tilde`；只认 `~/` 与 `~\`，`~user` 跨平台语义不一致故不猜）。
- **字符串插值陷阱（生成代码/脚本时高发）**：双引号里 `"use $name:ver<$target>"` 会把 `:ver<>` 当成 `$name` 的 adverb、整串被解析成一个变量名；双引号里 `%*ENV<RAKULIB>` 被 hash 插值成空、未声明的 `$v` 直接编译报错、`"...HKCU\Environment..."` 里的 `\E` 报 "Unrecognized backslash sequence"。**生成 wrapper / 模块源码 / heredoc 一律用单引号 `q:to/.../`**。
- **签名与声明**：可选/必需位置参数不能排在命名参数之后（`method m(Bool :$x, %h)` 编译错）；`Hash %out` 是 `Associative[Hash]`（值也必须 Hash）不是普通哈希参数；`unit class` 文件里裸 `sub` 会变成 method；`unit role X;` 后直接接 body 不是 `{...}`，同文件还要放 class 时必须写在 `unit role` **之前**且 role 改用 block 形式（否则报「unit 太晚」/「类型未声明」）；**单行 class 里写两个 method 报 `Strange text after block`**，method 必须各占一行；`require` 是语句前缀不能放在赋值右侧，`my $x = require Foo` 报 "Undeclared routine" → 写 `(require Foo)`；三元是 `?? ... !!`；`<1.0>` 是 Rat 不是 Str，传进 `--> Str` 的位置拿到类型对象。
- **`try` **没有** `else` 分支**（0.49.0 踩到）：`(try { $x.foo } else { $x })` 直接编译报
  `Strange text after block (missing semicolon or comma?)`。`try` 失败返回的是 **Nil**
  （见上），所以兜底只能配 `//`：`(try { $np.absolute } // $np)`；要真正「区分成功与失败」
  就让 try 块显式返回 True（类型对象也是未定义的）。
- **`Bool` 是原生类型：属性「省略」与「显式传未定义值」不是一回事**（0.49.0 踩到）：
  `has Bool $.x;` 读出的是未定义的 Bool（`.defined` 为 False，可当「未指定」哨兵用），
  但构造时**显式**传一个未定义的 `Any`（例如 `sub f(:$x?) { C.new(:$x) }` 在 `$x` 没传时）
  会报 `Type check failed in assignment to $!x; expected Bool but got Any (Any)`。
  → 透传这类可选布尔要用 `*%extra` + `|%extra`，不要在中间层写 `:$x`。
- **其它杂项**：`<1.0 >1.0>` 这种带 `>` 的词引用会被第一个 `>` 提前闭合 → 用显式引号列表；`fmt('%02s')` 是**空格**填充且 `.base(16)` 大写 → hex 用 `.fmt('%02x')`；**带连字符的 named 简写 `:$site-abs` 在 6.d 不被识别，接收端拿到 undef，必须写全 `site-abs => $site-abs`**；`|@(...), (...)` 展开成多参数报 "Too many positionals"（外层再套一层括号）；`@attr = List-return` 不展平，`| $r` 长度 1 时返回单值会违反 `--> List`（用 `$r.List`）；Pair 赋给 `($a,$b)` 不解构（用 `.key`/`.value` 或 `.kv`）；`!build-index` 遍历写 `-> $row { my %row = $row }`，写 `-> %row` 会把 Hash 解构成单 pair（内层 key 变空串）；`is export` 的子例程在 `Pri::EXPORT` 里，use 之后要用**词法** `who()` 调用 —— `Pri::who()` 报 "Could not find symbol"，而 **`Pri.who()`（点号形式）报 "No such method 'who' for invocant of type 'Pri'"**（0.49.0 又在 `RakuPM::Prefix.resolve` 上踩了一次：全限定名会被当方法调用；`use` 之后直接用导入的词法名最省事）。

- **`for $标量变量` 对容器值只迭代【1 次】**（0.37.7 踩到）：`my $l = ('a','b','c').List; for $l -> $x {...}` 只跑**一轮**、`$x` 是**整个 List** —— 本该三行的输出会挤成一行（字符串插值把 List 拼成空格分隔）。`Array` / `Seq` / 列表字面量放进标量同样如此；只有 `@` 数组变量（`for @a`）才逐元素。方法调用结果**不受影响**（`for $out.lines` 正常，因为外面没有 Scalar 容器）。**解法：`for $x.list -> ...`（或 `.map`）**。顺带：`my @a = $l` **也不会**展平 —— `@a` 会变成「单元素 = 那个 List」。
- **`is-deeply` 按容器类型严格比较**（0.37.6 踩到）：`my @got = <返回 List 的方法>` 会把结果装成 `Array`，`is-deeply @got, ('a','b')` 因 `Array eqv List` 为 False 而**假失败**（内容明明一样）。接 List 用标量（`my $got = ...`）。
- **`/<[0-9]>/` 报 `Unsupported use of - as character range`**：Raku 字符类里的范围用 `..` 不是 `-` → 写 `/<[0..9]>/`（项目里既有写法如 `<[A..Za..z0..9._-]>`，注意那里的 `-` 在末尾才是字面量）。
- **role 不能访问「宿主的属性」**（0.43.0 踩到）：`role R { method m { $!target } }` 直接编译报
  `Attribute $!target not declared in role R` —— role 只认**自己在 role 内声明**的 `has`。
  （`self!private-method` 反过来是允许的：role 里调 `self!install-chain` 能命中
  `Client.rakumod` 里定义的私有方法，本项目 Client 的四个 role 就这么用。）
  所以拆分「共享私有状态的代码」时**不要用 role**：要么把状态提炼成**值对象**
  （本项目 `Installer::Generations` 拿一个 `$.dir` 就够），要么把纯逻辑提炼成
  **无状态函数**（本项目 `Installer::ShellTemplates` 只收几个已算好的路径串）。
  Client 的 role 之所以能工作，是因为它们一律只走**公开访问器**（`$.store` / `$.repos`）。
- **`[ %h ]` 会把 Hash 展平成 Pair 列表（0.46.0 踩到）**：`[...]` 内部是列表上下文，
  `[ %(a => 1, b => 2) ]` 得到的是**两个 Pair** 而非一个 Hash（`elems` 为 2）。
  `f(*@x)` 传 Hash 同样展平。要装 Hash 用 `( %h, )`（圆括号 + 尾逗号）。
  **`push` 反而安全** —— `Array.push` 用的是不展开的 `**@values`，所以项目里大量
  `@x.push({...})` 都没问题。这个坑让具名实参检查器第一版的测试直接炸
  （`check-texts([ %(...) ])` 进去的其实是两个 Pair），最后把接口改成收 Pair 才躲开。
- **双引号串里的 `{ }` 是插值块，空块返回 Nil 并打警告（0.46.0 踩到）**：
  `"...) { }\n"` 会输出 `Use of Nil in string context`。要写字面大括号就 `\{ \}`，
  或改用 `q:to/END/`。
- **`eq`/`ne`/`~~` 是字符串比较，操作数为 `Nil` 会喷 `Use of Nil in string context`（0.47.0 踩到）**：
  用户现场就是它 —— Linux 上每次 `raku-pm version` 都多一行警告。根因是 `bin/raku-pm.raku`
  里 `if $d.meta<name> eq 'RakuPM'`，而某些已装发行版的 meta 里没有 `name` 字段。
  **读【外部】数据（CUR 的 `$d.meta<...>`）做字符串比较前一律 `// ''` 兜 undefined**。
  项目里 20+ 处本来就都写了，只有 CLI 这一处漏了 —— `t/meta-definedness.t` 现在静态守着。
  另注意：**Rakudo 报的行号是那条【语句】的起始行**，不是出错那一行。若语句是跨行的
  （`return X\n if Y eq Z;`），报的是 `return` 那行 —— 现场因此指到一个看起来毫无插值的
  行号上。排查这类警告时先把可疑的多行语句展开成单行再看行号。
- **`is export` 的 sub 不能用全限定名调用（0.47.0 实测）**：`use RakuPM::Platform;` 之后
  `resolve-os('x')` 正常，但 `RakuPM::Platform::resolve-os('x')` 报
  `Could not find symbol '&resolve-os' in 'RakuPM::Platform'`（`is export` 把 sub 放进
  `EXPORT` 包，模块自身命名空间查不到）。当调用方**有同名方法**（NativeLib 就有
  `os-key`/`os-label`/`package-key`）而无法裸写时，正解是**在类定义之前**存词法别名：
  `my &plat-resolve-os = &resolve-os;`，方法体里调 `plat-resolve-os(...)`（本项目
  `NativeLib.rakumod` 就这么做，并附了注释说明为什么不能全限定）。
- **method 会【静默忽略】未知具名参数（0.44.0 实测确认，最危险的一条）**：
  ```
  sub    s(:$x = 1) { }  ;  s(:zzz(9))      # 报 Unexpected named argument 'zzz'  ✅
  method m(:$x = 1) { }  ;  $o.m(:zzz(9))   # 静默忽略！$x 取默认值，无任何提示     ❌
  ```
  私有方法、role 方法同样静默；形参有没有默认值都一样；形参表里一个具名都没有时也静默。
  **后果：方法调用点上具名实参的名字拼错，编译器和运行时都不会告诉你，参数凭空失效**
  —— 正是「开关传了但不起作用」那一类缺陷的温床。已经因此栽过两次：
  `uninstall($name, :$ver)`（形参叫 `version` → `--version` 约束消失、**整包被删**）、
  `self-upgrade(:$src)`（形参叫 `source` →「在仓库里跑则 pull 当前仓库」永不走到；
  该形参 0.83.0 已随那条路径一并删除，故不再是当前风险点）。
  **写法约定**：方法调用一律写显式具名 `name => value`，而不是 `:%x` 简写
  （除非形参确实同名）；改方法签名时用 `grep` 核对**所有调用点**传的名字。
  其中 `uninstall` 那处已由 `t/named-arg-wiring.t` 钉死（变异验证过：退回旧写法会红）。
  「全域静态检查」想做但**没做成可靠实现**（手工解析签名时形参表收不上来 → 假绿，
  比没有检查更糟），已撤下 —— 见文末「遗留项」。

### Windows / 跨平台

- **平台判断一律走 `RakuPM::Platform`（H9，0.47.0 起）**：`if $*DISTRO.is-win { ... }
  else { ... }` 在当前平台上是**单向短路**的 —— 非当前平台那一半代码在开发机上永远跑不到，
  错误也就永远测不出来。真实事故：`MD5.system-md5` 写了 `$*DISTRO.is-macosx`（`Distro`
  根本没这方法），Windows 上 `is-win` 为真、`elsif` 短路，全套测试全绿；一到 Linux 就崩在
  Store 的内容指纹计算上。所以：差异全部收进 Platform，**别处再写 `$*DISTRO` 会被
  `t/platform-centralized.t` 拦下**；加新分支＝加到 Platform + 在 `t/platform.t` 补三平台断言。
- **`Distro` 只有 `is-win`**（方法表里没有 `is-macosx`/`is-linux`/`is-unix`）；macOS 判
  `$*DISTRO.name` 含 `macos|darwin|osx`。测非 Win 分支用 `my $*DISTRO = Distro.new(:name('linux'))`
  词法遮蔽 —— **Raku 的动态变量查找是运行期的，能穿透进被调模块的方法**（实测：
  遮蔽后 `NativeLib.os-key` 真的返回 `linux`），所以一条遮蔽测试能覆盖所有消费方。
  两条实测坑：① **`Distro.new(:name('win32')).is-win` 是 False**（Rakudo 只把 name `mswin32`
  判成 win）→ 只信 `is-win` 的话，按本项目自己的平台键 `win32` 遮蔽会被静默判成 linux，
  于是遮蔽测试验的是错的那一支（Platform.os-key 因此额外看 name）；
  ② **`'darwin'.contains('win')` 为真**（da-**rwin**）→ 判 Windows 必须排在 darwin 之后。
- **遮蔽不会泄漏**：`my $*DISTRO` 的作用域一结束就恢复（`t/platform.t` 末条专门验收），
  但**报错行号容易误读** —— 见「Raku 语言级」里多行语句那条。
- **规格串在 cmd 下会被重定向解析**：`:ver<>` / `:auth<>` 不安全，用 `Foo@1.2.0`、`Foo@1.2.3#zef:x` 简写（`t/spec.t` 覆盖）。
- **cmd 的 `&&` 和 `||` 是绑定的**：`A && B || C` 实际是 `(A && B) || C`，不是 `if A then B else C` —— A 失败时 C 也不执行，wrapper 直接退 A 的退出码、fallback 永远不触发。要真 if/else 用 `if errorlevel N (...)` 块结构。**`where.exe` 不认 Git Bash 风格 POSIX 路径**（`/c/Users/...`），找不到就非 0，别用它做探测。
- **wrapper 生成**：`.ps1` 模板里裸 `\r\n` 写在双引号字面量中会 Confused（词法器吃 `{\r\n}` 挂掉）→ 先 LF-only 拼、最后再换 CRLF（PS 本身不挑换行符，CRLF 只为与 .bat 对齐）；PS 传参用 `'entry' @args` 安全；要跑 `.ps1` 需 `PATHEXT` 含 `.PS1`（`reg query HKCU\Environment` 用单引号）。**.bat 与 .ps1 都要写**。
- **wrapper 必须自包含**：子进程（尤其 zef 安装流程里的 bash）不继承 raku 所在目录的 PATH，`exec raku` 直接 exit 127。所以 wrapper 里保留 `RAKUPM_RAKU` 硬编码兜底，别指望用户自己配 PATH。
- **Windows 解析命令名走 `PATHEXT`：`.EXE` 优先于 `.BAT`，且无扩展名文件根本不会被执行**
  （0.48.0 实证）。这制造了一类很隐蔽的故障：`<rakudo>/site/bin` 里 zef 时代留下的
  `raku-pm.exe` 会**永久遮蔽** raku-pm 自己写的 bash/`.bat` wrapper —— self-upgrade 把新版
  装进 store、账本与 lock 都更新了，用户敲 `raku-pm` 跑的还是旧版。推论：
  ① 别拿 `which`/`where` 的**输出顺序**当「谁会被执行」（`where raku-pm` 实测按
  「无扩展名 → .bat → .exe」列，与实际解析正好相反）；一律走 `Platform.pick-command-file`
  （唯一判定处，`env` 与 `Installer.ensure-bin-entry` 共用）。
  ② `exec-suffixes` 在 Windows 上读真实 `PATHEXT`，**不含无扩展名**（旧实现把 `''` 排第一
  = Unix 语义，会让自查工具指错）。
  ③ **目录顺序优先于扩展名优先级**：靠前目录里的 `.bat` 胜过后一个目录里的 `.exe`；
  只有**同一目录内**才轮到扩展名说话。
- **Windows 本地库**：库名一般**不加 `lib` 前缀**；搜索路径第一条是**可执行文件所在目录**（rakudo/bin），已放在 `NativeLib.search-paths` 最前；路径去重必须同时处理 `/` 与 `\`。
- **`git commit` 超长中文 `-m` 会被 SIGTERM 打断**（文件已 stage 但提交没生效）→ 用 `git commit -F <消息文件>`。

### 子进程 / 管道 / 锁

- **`kill` 类操作的第一个参数必须是 Proc::Async，不能是 `start()` 的 Promise（0.47.0 踩到）**：
  `my $p = $proc.start(:cwd(...))` 返回的是 **Promise**，它**没有 `.kill`**。而超时看门狗里
  `try $p.kill(9)` 会把「方法不存在」也一并吞掉 → **静默不杀**。0.46.1 及以前 Unix 分支写
  的正是这个，所以**超时看门狗在 Linux/macOS 上从未生效**；Windows 分支只用 `$pid`（走
  taskkill）、碰都不碰这个参数，于是开发机上永远发现不了。现在 `Platform.kill-tree` 的
  签名是 `$proc where *.can('kill')` —— **约束检查发生在平台分支之前**，传错对象在任何
  平台都立刻失败（`xt/tester-async.t` 场景 3 会红）。推广：**凡是"错误对象会被 try 静默
  吞掉"的入口，都要把约束写进签名**，否则这个错在某一半平台上是不可见的。
- **`run(:out, :err)` 后必须 `slurp(:close)` 关闭管道**，无论成败、即使 exitcode==0 也不能提前返回。Windows 上句柄泄漏会导致后续 `run()` 或父进程永久挂死（Prompt::Hidden 现场）。注意：**「卡死/网络请求错误」不都是这个原因** —— 0.36.14 那批 `external-deps.t / fetch.t / repos update / search` 的挂起，真凶是下面两条（且 WSL 同样复现）。
- **别用 exitcode 一刀切扔 stdout**：`return () unless exitcode == 0` 会丢掉命令非 0 退出但仍有效的输出（cygpath/which 场景）。要么不看 exitcode，要么「stdout 有内容就用 + exitcode 只告警」。
- **锁凭证：子进程免锁必须「校验」而不是「广播」（H6，0.45.0 修）**：`Build.pm` 里再调 `raku-pm install X` 是常态，那种子进程不该等自己父进程手里的锁（会自锁到 600s 超时）。0.44.0 之前的做法是持锁期间设 `RAKUPM_NO_LOCK=1` 广播给子进程 —— 一个**设了就开门**的全局布尔开关，后果两层：① 任何继承了该变量的进程都自动拿到免锁权限，**用户随手 export 一下就绕过了锁**；② 装 raku-pm 自己时会跑它自带的 `t/`，子进程继承该变量 → `t/client-write-lock.t` 真锁从未持起、三个断言恒真（假绿）。0.45.0 起改为**凭证制**：持锁时下发随机 token（锁旁 `.token` 文件 + `RAKUPM_LOCK_TOKEN` 环境变量），`FileLock.should-bypass` 要求「盘上 token 一致」**且**「锁此刻确实被占」才放行 —— 伪造不了，且凭证随锁作废（父进程一放锁，晚到的子进程照样排队）。`RAKUPM_NO_LOCK` 保留但**只作**用户逃生舱，程序内部**不再设置它**。回归：`t/file-lock-token.t`（20 例，含跨进程「正确凭证放行 / 伪造凭证被挡」）；另做过 5 个变异验证（弱化判定→⑤红、退回广播→④红、不校验锁被占→⑦红、不删凭证文件→⑥相关红）。
  同族两个坑：**同进程嵌套不该走旁路**（否则内层绕过 `acquire` 的引用计数，外层 release 会把锁提前交出去）—— `should-bypass` 首行就用 `%HELD` 挡掉，交给计数处理；**测试里给子进程设环境变量不能用 `run(:env(...))`**（Windows 不生效，见上条），要临时改自己的 `%*ENV` 再恢复。涉及锁/环境变量的测试，除洁净环境外还要在**模拟污染环境**下再跑一遍（`RAKUPM_NO_LOCK=1 raku -Ilib t/client-write-lock.t` 本地即可复现）。
- **`.bat` 启动器「拆包」必须连环境变量一起搬（1.18.1）**：raku-pm 生成的 `.bat` 里 `set "RAKULIB=inst#<前缀>/site"` 才是模块（预编译件）的入口。`RakuPM::Reku!argv-for` 为绕开 cmd 直接拿当前 raku 跑它包装的 `.raku` 时若不补 RAKULIB，子进程只剩 `store/` 里的散装源码——Reku 1.24 现场表现为 `use Reku::AST::Stats` 编译失败（`New type Stash for Scalar is not a mixin type`）→ `version` 拿到空串 → 被误判成「Reku 1.6+ 不可用」→ precomp 计划退化成无模块。现在 `!launcher-env` 解析 `set "NAME=value"`、`set "ALIAS=%VAR%"` 与 `if defined X set "VAR=base,%X%"` 的追加语义，`run` 在 `start` 前写 `%*ENV`、`LEAVE` 还原（`:env` 在 Windows 不生效，见上）。回归：`t/reku-adapter.t` 的 `.bat` 探针（RAKULIB 缺失就 `exit 3`，修前必红）；另 `version()` 超时 10s→30s（Reku 1.24 冷启动实测 5–20s）。**`~/.raku-pm/bin/reku.bat` 本身没坏**——直接跑它 5s 出 `reku 1.24.0`，别再把这类失败归给全局环境。
- **Tester 子测试失败输出要加 `  | ` 缩进前缀**再转发，否则 CI 的 `2>&1` 会被原始 TAP 里的 `not ok` 误导（原始输出仍要传给 `!hint-missing-tool`）。

### 仓库 / 索引 / 解析

- **索引拉取失败的韧性：任何情形都不许让整条命令失败**（0.49.5）：解析器会把**每个**
  仓库都问一遍，所以只要一个索引不可达，整条 `install` / `fetch` / `search` 就崩 ——
  哪怕答案本来就在可达的仓库里（本地目录仓库、或 zef 索引）。`Ecosystem.!refetch-index`
  原先只在「有旧缓存」时兜底，「无缓存」时直接 `die`，与本文件自己写的原则
  「单点网络抖动不应升级成安装失败」矛盾。现在两种情形统一为**降级 + 一行 `⚠`**：
  用旧缓存（可能过期）/ 按空索引（结果可能不完整），并置公开属性 `Ecosystem.degraded`
  供测试断言 —— **警告要能被断言，别让测试 grep stderr**（一改文案就假绿，
  这与 `Client.did-self-shadow-warn` 同一手法）。
  现场指纹：国内网络下 `raw.githubusercontent.com` 上的 cpan/rea 不可达 →
  整条命令崩在「生态索引拉取失败且本地无缓存」，而报错里要装的那个包其实在本地仓库里。
- **测试自称「离线」就必须真的离线**（0.49.5）：`xt/fetch.t` 注释写着「不去网络」，
  但 `Client.new` 只传了 `:repo-root`、没传 `:repos` → Client 照样按
  `repositories.json` > `RAKUPM_ECOSYSTEM` > 默认三索引的顺序挂上远程索引，
  于是离线环境必红、门禁随网络抖动。**写「离线/确定性」的测试时要把传染路径一节节查完**，
  不显式注入 `:repos` 就一定会碰网络。现在显式 `:repos([Local…])`。
- **读内存索引的公共方法必须带自加载守卫**（`self.refresh unless $!loaded`）。0.36.12 根因：`search-rows` / `find-providers` 直接读 `%!by-nv` / `%!provides` 却没守卫，在上游没先 refresh 的调用方（如 `Reporter.search`、`search` 子命令）下索引永远空、静默返回空；install/解析链因为 `Repositories` 开头统一 refresh 过才没暴露。新增任何读内存索引的公共方法都要加同款守卫。
- **默认索引覆盖不足 ≠ 解析代码回归**（0.36.8）：默认挂 **zef + cpan + rea** + local；`Terminal::Spinners` 只在 cpan/REA 有，zef 里查不到。首次多下 cpan(~2.6M)/rea(~18M) 是**一次性**的，但慢机器上可能撞上 `max-time=120s` 超时（看着像失败，实际只是慢）。用户可 `repos remove cpan|rea` 精简或用 `RAKUPM_ECOSYSTEM` 覆盖。
- **索引字段差异**：tar 地址优先用 `source-url`（zef 给的是相对 `path` 要拼主机）；REA 有些记录顶层无 `auth`，身份写在 `dist` 串里（`ADT:ver<0.5>:auth<github:timo>`），`!auth-of` 要回退解析。**索引缓存与解压目录按仓库名隔离**（rea/cpan 同在 `raw.githubusercontent.com`，按 host 命名会互相覆盖）。
- **本地索引走 URI**：`file://` 用 URI 模块解析 scheme → 本地转 `IO::Path`、网络走 HTTP；**单字母 scheme 是 Windows 盘符误判**，要当本地处理；Windows 上要剥掉 URI 路径开头的 `/` 得到 `C:/...`。**路径拼接一律用 IO::Path 方法，不手拼字符串**（规避 `/` 与 `\` 不一致）。HTTP 层彻底不管 `file://`。
- **`Test` 是核心模块，不在任何生态索引里**：`test-depends:["Test"]` 被 Resolver 当可安装包去找 → die → 整轮升级回滚。`Resolver.!is-core-module`（`CORE-MODULES=set<Test>`）与 `!is-compiler` 同构跳过。**bootstrap 陷阱**：只改源码救不了卡在旧版的进程（下载的源码仍由带 bug 的旧进程解析依赖），逃生法是 `raku-pm install <git-url> --no-test` 或 `self-upgrade --no-test`（跳过 test 相关的 `ensure-phase-deps` 即不解析 Test）。
- **挑版本的三个真实坑**：① `provides` 会随版本漂移，必须**按版本校验**该版本是否真的提供此模块；② 不同发行版的版本号没有可比性（跨发行版别比版本）；③ `pick-best` 必须返回仓库里的**原始版本串**（"0.2"），返回规范化的 "0.2.0" 会与 `available-versions` 对不上而「找不到模块」。
- **`RakuPM::Version` 只实现了 `cmp`，没有 Numeric/Real**：用 `>` 比较报 "Cannot resolve caller Real(...)" → 一律 `.cmp(...) == More`。`Version.from-string` 必须**容忍脏版本串**（生态里有 `v0.2`、`2rc1`，而 pick-best 会对所有候选调用它，一个坏串拖垮整个解析）：去 v 前缀 + 每段只取开头数字，取不到当 0。
- **Distribution 字段漏传（同一类错误犯过三次）**：新增「依赖类字段」要**六处同步**（`Distribution`、Ecosystem.fetch-distribution、Git 两分支、`Client.!ensure-*-deps`、CLI 开关）；能 `from-meta-file` 就别手工 `Distribution.new(...)` 挑字段（漏 `builder` / `build-depends` 会让构建阶段被整个跳过，且症状表现为 GDBM 那种「资源找不到」，极难联想）；`depends` 可能是 Array 或 Hash，取嵌套键前先 `~~ Hash`；`Git.!distribution-from-git` 重建 Distribution 时曾把 git-deps / native-libs / resources / build-depends 全丢了。
- **Local 仓库 `!index` 只扫 `$!root.dir.grep(*.d)`**：不能拿 `RAKUPM_REPO=<发行版根目录>` 当代餐（发行版的 META6.json 就在自己根目录，扫不到）。要装当前目录用 `install .`。
- **`repos add` 传目录必须识别成 `local` 并存绝对路径**：旧版存成 `{type:'ecosystem', url:'./repo'}` 不报错，但之后当 JSON 索引去 HTTP 拉，必失败 —— 静默坑。`local:.` 的相对路径是刻意跟随 cwd 的，用户 add 的不该漂移。
- **HTTP 现状**：单后端 `RakuPM::HTTP::Tinyish`（HTTP::Tinyish，底层系统 curl）。0.82.0 起移除了纯 Raku 的 `HTTP::Tiny` 兜底后端与 `RAKUPM_HTTP_BACKEND` / `register-backend` 可插拔机制；测试要替身用构造器 `:backend` 注入。沙箱里 `HTTPS_PROXY` 会让请求报 `status=599` / `sslv3 alert handshake failure`（不带 CONNECT 隧道的客户端如此）—— **这是环境产物不是代码 bug**，真机直连正常。
- **请求头塞进 `.new()` 会被静默丢弃（条件 GET 曾因此完全失效）**：`HTTP::Tiny.new(headers => {...}).get($url)` 发出的请求里**没有** `If-None-Match`；HTTP::Tiny 的构造选项叫 `default-headers`，请求头要传给 `request/get`：`HTTP::Tiny.new(...).get($url, headers => {...})`。`HTTP::Tinyish` 完全同款（实测一样丢）。本地起 socket 服务器抓请求头即可复现 —— 后果是 ETag/304 增量更新形同虚设，TTL 一过就全量重下 zef 9.8MB + cpan 2.6MB + rea 18MB。
- **HTTP::Tinyish 的超时选项叫 `timeout`，不是 `max-time`**：内省 `HTTP::Tinyish::Curl` 属性为 `$!async $!curl $!timeout $!max-redirect $!agent %!default-headers $!verify-ssl`。实测（本地 accept 但不应答的假服务器）：`new(max-time => 3)` **59s 仍不返回**；`new(timeout => 3)` 3.1s 返回 `status=599`。给它传 `max-time` 等于没设超时。
- **（⚠ 0.82.0 起 HTTPTiny 后端已移除，本条随之作废，保留作历史记录）HTTP::Tiny 0.2.6 自己没有超时，靠 `HTTPTiny.!with-timeout` 在调用侧兜（0.36.21 起）**：它的 `timeout` 只在内部 `my class Handle` 里声明（`has Int $!timeout is built = 180`）且**全文零读取**，也不是 `.new` 的公开选项 —— 连接一停流就会无限等（实测 >400s）。当时每个请求都丢进线程 + 轮询等待，超 `max-time` 抛错让门面重试/回落（`max-time <= 0` = 不限）。**代价：被放弃的线程杀不掉**（卡在 socket 读上，Raku 无线程取消），会挂到进程退出；实测不妨碍正常进程退出，但**会挂住测试进程**，所以 `t/http-wire.t` 用「响应很慢」的假服务器而不是「永不响应」。（现单后端 Tinyish 自带 `timeout`，无此问题。）
- **HTTP 层的测试盲区**：`t/eco-conditional-get.t` / `xt/http.t` 用**鸭型假 HTTP 直接注入 Ecosystem**（只实现 `get-text` / `get-text-conditional`），只验 Ecosystem 侧逻辑，**从不经过 `Tinyish` 后端**。所以「请求头没发出去」「超时没生效」这类问题套件全绿也抓不到。新增 HTTP 行为要补「真走后端 + 本地假服务器」的用例（见 `t/http-wire.t`）：抓请求头断言 `If-None-Match` 真的发出、用挂起服务器断言超时真的生效。

### 安装 / 资源 / 世代

- **`%?RESOURCES` 只在 CUR 加载（或源码目录已预编译）时才填充**，`-I lib` 平铺首次加载时为 Nil → native 包 `use NativeCall` 拿不到资源。安装链事务进行中，包先经 `Installer.install-pending` 进【整树共享暂存 CUR】`target/stage/pending`，`Builder`/`Tester` 把 `pending-lib-spec`（=`inst#<pending>`）放到 `@inc` 最前（让 `use <本包>` 与依赖优先从暂存 CUR 解析），`raku-lib-spec`（=`inst#<site>` 真实 CUR）紧随其后。事务未开启（standalone `build/test .`）时 pending 为空串、不注入 —— 不让 native 的坑连累普通包。报错时看 traceback 路径定位：pending/ 正常、site/ = 暂存未生效（多半是 site 里上一轮留下的半截包被 `use` 命中）、cache/dist/ = `-I lib` 平铺、`libresources.so` = 资源键不存在回退成 resources 目录。**注意 `raku-lib-spec` 与 `pending-lib-spec` 必须是【两条独立 `-I`】，绝不能空格拼成一个串**（Rakudo 不会把含空格的 `-I` 拆成两条路径，0.60.0 踩过）。
- **CUR::Installation 预编译缺 core 链**：装 native 包报 `Could not find NativeCall`（清空 site/store/precomp 仍现，是真 bug）→ 用 `install($d6, :force, :precompile(False))` 跳过。它是**内置类型不能 `use`**（写了报 "is a builtin type"）。
- **store 里的 META6.json 要额外写一份标准格式**：CUR::Installation 只认它，且 `provides` 是「模块名 => 相对路径」，而 `RakuPM::Distribution.provides` 只有模块名（路径在解析生态索引时就丢了）→ 入库时**扫 lib/ 反推路径**（Foo::Bar → lib/Foo/Bar.rakumod，兼容 .pm6/.rakudoc），**统一正斜杠**（Windows 的 `\` 会让 Distribution::Path 拼错），文件不存在的模块跳过。**必须在算 `.digest` 之前写**（指纹覆盖目录下所有文件）。
- **`.precomp` 必须从指纹里排除**：`!copy-tree` 收进 store 时跳过 `.precomp`，但 `!fingerprint` 没跳过 → 包被加载后 Rakudo 在 store 目录重新生成 `.precomp` → 指纹变了 → 复用同名版本时 `verify` 报「内容已被修改」（只在 WSL 复现，Windows 没暴露，`t/store-verify.t` 锁死）。
- **库资源声明无扩展名**：META6 里声明逻辑名 `libraries/<name>`（不带 lib 前缀、不带扩展名），Rakudo 安装时按平台找实际文件（Windows `<name>.dll`、Linux `lib<name>.so`、macOS `lib<name>.dylib`），所以**声明名本身在磁盘上不存在，直接 `.e` 会把它漏掉**。`Store.!resource-exists` 只对 `libraries/` 子树做平台形状匹配，其余目录保持严格 `.e`。**lib 前缀必须加在叶子名上**：`"lib$name.so"` 会拼出 `libraries/liblibraries/mydemo.so`（WSL 上踩过），要先按 `/` 拆成目录部分与叶子名。
- **世代回滚只回滚账本** `installed.json`（旧版本本来就在 CUR 里并存，世代因此只是几 KB 的 JSON）；`!restore-missing-from-store` **只补激活版本**，不能按 `versions[]` 逐版本补 —— `versions[]` 是历史不是「当前装着什么」，逐版本补会让 raku-pm 自己每次 self-upgrade 的老版本被反复重装。
- **`adopt-from-cur` 默认用【自己这个 CUR】，不能用 `$*REPO.repo-chain`**（会把 zef 的 site/home/vendor 全收养进来）；只有显式传 `:$chain` 时才按前缀只认自家 site。
- **`install .`（install-from-dir）不记录 git 提交号**（只有 install-from-git 记）→ 账本里 RakuPM 的 git-shas 为空，导致「已是最新版却仍提示重装」。
- **测试文件 `.t` 与 `.rakutest` 都要收**（zef 生态新包主流是 `.rakutest`，只认 `.t` 会导致测试静默不跑）。
- **`stage()` 旧每包独立暂存已被收敛进整树事务化路径**：原先 `Installer.stage` 写 `Str :$source = ''` 而调用方传 `IO::Path` → 类型检查失败挂掉两个测试（参数根本没用）；0.60.1 已把 per-package 的 `stage`/`cleanup-stage`/`purge-cur-entry` 整段删除，暂存统一走 `install-pending` + `pending-cur-spec`（共享 `target/stage/pending` 一个 CUR），清理走 `cleanup-stage-all`/`discard-pending`。教训沿用：**用不上的参数就删，别硬改类型去迁就**。

### 测试基建

- **门禁跑测试必须带 `-I<工作树>/lib`**（0.49.3 事故，5 个红的根因）：
  `tools/run-suite.raku` 的 `run-one` 以前是 `run($raku, $rel, :cwd($root))` —— **没有 `-I`**。
  于是**任何没写 `use lib` 的测试都在测「系统里已安装的 RakuPM」**。
  实测对照（`raku -e 'say $*REPO.repo-chain.head.Str'`）：带 `-Ilib` 时链首是本仓库
  `lib/`；**不带时链首是用户的 `RAKULIB` 目录，本仓库 `lib/` 根本不在链上**。
  危险之处在于它是**假绿**：开发机上已安装副本恰好自洽，于是看着全绿；用户机器上那份
  与当前代码版本不一致，就报出「旧版的 bug」，极难往「加载错了代码」上联想
  （现场指纹：`xt/repos.t` 报 `123.foo.example.com → foo`，正是修复前的返回值）。
  现在：启动参数收敛成唯一的 `test-args`（自检与真实运行共用），并在跑之前用
  `tests-see-worktree` 自证「链首 == 本仓库 lib/」，否则**直接中止**而不是继续假绿。
  **变异验证**：从 `test-args` 拿掉 `-I` → 自检立刻中止（exit=1）。
  审计：**14 个测试文件没有 `use lib`**，完全依赖运行器传 `-I` —— `t/` 的
  author-check / clean / known-test-failure / resolver-core-modules / store-lock /
  store-precomp / store-provides-ext / test-depends / version，`xt/` 的
  check-preflight / http / new-scaffold / repos / self-upgrade。
- **`t/` 里的测试【不得依赖宿主平台】**（0.49.2 事故）：`t/bin-path-order.t` 0.48.0
  加进来时把 **Windows 语义当成宿主事实**（断言里放 `.bat`/`.exe`）又没注入平台，
  于是只在 Windows 上过；**Linux 上 `raku-pm install .` 跑到它必红 → 整次安装回滚**，
  用户装不起来。两种正确写法：
  ① **注入平台**（首选）：把 `$os` 做成可传参数往下透传
     （`detect-bin-on-path(:$os)` → `pick-command-file($d,$name,$os)` /
     `exec-suffixes($os)`），测试里 `:os('win32')` / `:os('linux')` 各验一套 ——
     好处是**任何宿主上都能验两个方向**，Windows 分支不再只能靠「恰好在这台机器上」。
  ② 词法遮蔽 `my $*DISTRO = Distro.new(:name('linux'))`（做法见 `t/md5.t`；函数一律在
     调用时读 `$*DISTRO`，所以能穿透进被调模块）。
  反面参考：`if $*DISTRO.is-win { 断言 A } else { 断言 B }` 只验了宿主那一支，
  另一支永远是「没跑过的代码」—— 审计方法：`grep -n '\.exe|\.bat|\.ps1|is-win' t/ xt/`。
  **审计要同时覆盖 `t/` 与 `xt/`**：0.49.2 只扫了 `t/`（结论「只此一处 offender」），
  于是漏掉 `xt/entry-check.t`（第二处，Linux 上同样红），到 0.49.3 才修。
- **失败必须报全，不能死在第一条**：候选数组为空时 `@got[0]<path>` 会**抛异常**而不是
  干净失败，于是文件在第一条断言就中断、后面几条根本不跑（报告只剩半截，还不知道
  别处有没有问题）。取值一律走安全助手（如 `base-at(@got, $i)` 返回 `'<缺>'`）。
  写这个助手时又踩一次 Raku 陷阱：**`A && B` 短路求值成 `False`，而 `False` 是
  defined 的** → `(... ) // '<缺>'` 兜不住 → 返回值是 Bool → `--> Str` 当场类型检查
  失败（`//` 只兜未定义，和 `try` 那条约同一类坑）。
- **`try { … } CATCH { … }` 里的 CATCH 是死代码**（0.50.0 踩到）：`try` 会把异常
  **吞掉**（返回 Nil），所以后面那个 `CATCH` 永远不会执行 —— 于是「捕获消息」的变量
  恒为空串，断言假红且极难看出原因。要拿异常消息就**只用 `CATCH`**（放在同一个块里：
  `{ …危险调用…; CATCH { default { $err = .message } } }`）。
- **`||` 链里夹着 `~~` 时，返回值可能是 Match 而不是 Bool**（0.50.0 踩到）：
  `$a eq 'x' || $b eq '/' || $c ~~ /re/` 里 `~~` 求值出 **Match 对象**，而 `||` 返回
  「第一个真值」→ 子例程返回 Match，撞上 `--> Bool` 报
  `Type check failed for return value; expected Bool but got Match`。修法：整个表达式套 `so(...)`。
  （同族：`A && B` 短路时返回 `False` —— 是 defined 的，`//` 兜不住。）
- **`Seq.sort({ … })` 会把 Seq 本身喂给比较块**（0.50.0 踩到）：
  `$dir.dir.sort({ .basename })` 报 `No such method 'basename' for invocant of type 'Seq'`。
  先急切收进数组再排：`my @e = $dir.dir; @e .= sort({ .basename });`
  —— 这一步在「马上要 rmdir 这个目录」的场景里本来也必须做（Windows 目录句柄）。
- **字符类区间不能倒序**（0.50.0 踩到）：`<[a..Z]>` 报
  `Illegal reversed character range in regex: a..Z`（`a`=97 > `Z`=90）。
  大小写都要就写 `<[A..Za..z]>`。
- **`prove6` 的退出码不可信**（会把无害的 subtest-plan 解析告警当失败）；判成败用 `raku -Ilib <file>.t` 的退出码。
- **`t/` 必须安静**：喷 `⚠` / `[RakuPM]` 生产级警告的测试一律移到 `xt/`。审计方法：逐个 `raku t/<x>.t 2>&1` 后 grep `HTTP 请求失败|你正在自装 raku-pm 自身|另一个 raku-pm 正在写入|安装未全部成功，正在回滚|索引拉取失败|⚠|\[RakuPM\]`，命中的移走；移完用 `prove6 t/` 复查。
- **`t/` 个别文件没有 `use lib` 是良性的**（如 `t/resolver-core-modules.t`）：`prove6` 默认带 `-Ilib` 能编译，裸 `raku t/<x>.t` 会误判为回归。一律用 `raku -Ilib t/<x>.t` 判。
- **造 fixture 的注意点**：`spurt` 造含 `::` 的模块文件（lib/HTTP/Client.rakumod）前必须 `$file.parent.mkdir`，否则报 No such file or directory；造模块源码用 `q:to`/单引号（双引号会插值未声明变量）；造本地 git 仓库时裸环境（WSL/CI）常没配 `user.email`/`user.name` → commit 报 "Author identity unknown" 退出非 0，要先配好；git 测试传**相对路径** `'repo'`（避免 Windows 上 cache-key 带 `:` 建目录失败），且**不要**给它套 `RAKUPM_NO_GIT=1`（会强制 `!has-git` 返回 False，`install-from-git` 直接 die）。
- **断言「测试跑了几遍」**用测试文件自己往计数文件追加行（比外部计时可靠）。
- **私有方法测试**：`X.HOW.find_private_method(X, 'name')` 取出来调用。
- **上游 Windows 已知失败软通过**：如 Log::Async 0.0.17 的 `t/12-context.rakutest`（它用 `.contains('Log/Async')` 过滤自身调用帧，Windows 路径是 `Log\Async` 匹配不上）。`Tester.is-known-windows-test-failure` 门控要**够窄**：包名 + 测试文件名 + 失败特征 + `$*DISTRO.is-win`。

### 调试纪律与工程流程

- **症状「旧版的 bug 被当成当前代码的失败」→ 先查仓库链首，不要先怀疑代码**（0.49.4）：
  典型现场是用户报「`xt/repos.t` 说 `123.foo.example.com` 应返回 `example` 却返回 `foo`」——
  而 `foo` 恰恰是**修复前**的返回值。根因：链首挂着过期的 RakuPM 副本
  （实测数据：`[0] ~/.raku-pm/site` = 0.36.14、`[1] ~/.raku` = 0.46.1、`[2] <rakudo>/site` = 0.46.1）。
  比「整份旧版」更阴的是**逐模块混用**：`RakuPM::Author` 0.36.14 里还没有（0.41.0 才加）
  → 落到 [1] 的 0.46.1；`RakuPM::Distribution` 从 [0] 的 0.36.14 拿 → 报
  `No such method 'scan-provides'`，看起来像「新代码调了不存在的方法」，其实两边版本不同。
  三步定位：① `raku -e 'say $*REPO.repo-chain.head.Str'` 看链首；
  ② `raku-pm which RakuPM::Version` 看链上谁赢、谁被遮蔽；
  ③ 同一份代码**带 `-Ilib` 与不带**各跑一遍比对结果。
  注意 `-I` 永远排在 `RAKULIB` 之前 —— 所以 `-Ilib` 是「强制看工作树」的开关。
- **报错里点名的模块不一定是根因**（`CompUnit::Repository::Staging` 缺失是典型障眼法：同一台 Windows 上它同样「不存在」却跑得好好的）。诊断要**在两边跑同一份诊断脚本对比**，别只盯着报错里那个类。
- **二分法定位**：隔离复现正常 → 复刻测试流程复现 → 探针 → 查数据（有过「怀疑 CUR 哈希映射错位，实际是测试脚本字符串拼接把文件名写成 `libdemodll` 丢了点号」的教训，先怀疑自己的脚本）。
- **基线对比用 `cp` 到临时目录**，不用 `git stash`（曾搞崩 `.git/refs/`）；复杂脚本写成临时 `.raku` 文件跑，别用 `raku -e` 套多重引号；少插 DBG `note`，必须插时给文件访问加 `.e` 守卫、用完即删。
- **必须生效的写入要 assert + 事后校验**，只 `print` 不算（有过版本号脚本 print 了却没写进文件、提交信息却声称已递增）。**同一文件的多处编辑必须串行**，改完读回/grep 验证关键改动仍在（并行编辑会静默丢改动；有过 META6 provides 登记被版本号编辑覆盖丢失、三个断言只生效一处）。
- **改方法签名必须全链路核对透传**：`self-upgrade --force` 曾只在方法签名与文档里加了，CLI 派发行漏传 `:force` —— 文档说了不等于接线了。
- **推送后必须核对远端**：本机 `git push ... | tail -3` 曾被沙箱静默拦截（stdout 空、无报错、origin 没动）→ 用 `git ls-remote` 显式比对远端 HEAD 与本地。多条命令用 `&&` 串联时中间失败会让后续验证不执行，容易误判「已推送」。
- **多 raku 版本环境**：zef 是纯文本脚本，靠**第一行 shebang** 决定用哪个 raku；zef 用的 raku 与运行时 PATH 上的 raku 不一致时，site 预编译指纹不匹配（清缓存没用，重编还是老 raku 的指纹）。这正是「直接跑 `raku bin/raku-pm.raku`」更稳的原因（预编译落在本地 `lib/.precomp`，与当前 raku 自洽）。诊断 `Missing or wrong version of dependency` 类问题先查这条。

### 0.42.0 重构新增

- **逐行扫描器看不出「这行在字符串里」**：`NativeLib.runtime-native-libs` 原先只要
  一行（去空白后）以 `=` 开头就当 POD 指令。heredoc 正文里嵌 Markdown/配置片段时
  会误判成「缩写 POD」——而缩写块按 Raku 规则要到**空行**才结束，于是紧随其后的真实
  `is native(...)` 被一起吞掉（漏报 → 不报缺库 → 运行期才崩）。现在：① POD 指令必须
  **顶格**；② 先识别 heredoc 起始（`q:to/…/`、`:to<…>`、`裸 to/…/`）并整段跳过。
  教训：**任何「靠行首特征判断语法上下文」的启发式，都要先问「这行会不会在字符串里？」**
- **「漏传一个参数」是结构问题，不是纪律问题**：加开关要改 6 处、加字段要改 3 处，
  迟早漏（本项目漏过 resources / git-deps / builder / build-depends / test-depends /
  no-native-check / allow-test-failure）。对策不是「多检查一遍」，而是**让漏传不可能**：
  收成一个对象（`InstallOptions`）、单一构造入口（`clone-with` / `from-index-row`）、
  唯一读写入口（`Ledger`），再配反射式守护测试。
- **账本的主键必须由账本自己保证**：`Ledger.modify` 在调用 `&fn` 前后都把 `name` 写死。
  否则调用方漏设 name 会写出一条「读得出来但按名字找不到」的条目，后续 modify 会当新
  条目追加 —— 账本静默长重影（实测踩到）。
- **`$!` 未被设置时是 `Any`，不是 `Nil`**：`my $ok = False; try { ... }; $ok = False
  unless $! ~~ Nil;` 这种写法**永远**会把 `$ok` 置假（`Any ~~ Nil` 为 False）。判
  「刚才的 try 有没有出错」要显式初始化一个局部变量在 `CATCH` 里赋值，或直接不用 try
  包（让错误自己炸出来更诚实）。
- **`.raku` 比对要统一容器形态**：`('a',).raku` 是 `("a",)`，而 `.sort`/`.grep`/`.map`
  的结果是 **Seq**（`.raku` 带 `.Seq` 后缀），`has @.x` 的访问器返回 **Array**
  （`["a"]`）。列表断言两边都 `.List.raku` 才不会假失败。
- **`done-testing` 必须写在文件末尾**：写在开头会先输出 `1..0`，看起来像「没跑测试」。
- **tar 的路径形态随实现而变**：GNU tar 把 `C:` 当远程主机（要 `/c/…`），Windows 自带
  bsdtar 认原生 `C:/…`。**不要在任何测试里硬编码转换**，用 `Author.tar-archive-list`
  （内部走 `!tar-path` 自动探测）。
- **CLI 的旗标位置**：`sub MAIN(*@args, *%early)` —— 命令位之前的 `--flag` 会被 Raku
  MAIN 收进 `%early`（不接住的话，某些形态会抛 "rindex search target requires a
  concrete string, but got null" 这种莫名其妙的内部错误）。接住后并入 `%opts`，
  两个位置等价。

### 0.43.0 重构新增

- **拆「大文件」看的是职责层级，不是行数**：`Installer` 1029 行里有 5 类职责，但真正该走的是
  两处**抽象层级明显不同**的东西 ——
  ① 三段平台 shell 模板（约 150 行）：属于「怎么让用户敲得到命令」，与「把发行版交给 CUR」
     不是一回事 → 提成无状态函数 `Installer::ShellTemplates`；
  ② `<target>/generations/` 的目录格式（约 120 行）：属于「历史版本存储」→ 提成值对象
  `Installer::Generations`。抽出后 1029 → 923 行，但更重要的是**这两块各自可独立单测**了
  （`t/installer-shell-templates.t` / `t/installer-generations.t`，都不需要 CUR 或 store）。
- **拆分重构的验收标准是「输出逐字节相同」，不是「测试还是绿的」**：wrapper 是用户可见契约
  （内嵌绝对路径、`RAKULIB`、fallback 分支），测试只断言了"文件存在"。做法：`git archive HEAD`
  取旧版树 → 用**固定的 target 路径**在新旧两棵树上各跑一次生成 → 比 md5。三轮 wrapper
  （bash/.bat/.ps1）全部 `IDENTICAL` 才算拆对。改动这类"生成用户可见文本"的代码，都该这么验。
- **`next-id` 按「磁盘上还剩的最大 id」递增，所以 discard 掉的号会被复用**：这是刻意的 ——
  世代编号不留空洞，`raku-pm generations` 看到的是 1..N 而不是带缺口的一串。
  不要把"编号复用"当 bug 去修。
- **`[%(a=>1, b=>2)]` 会摊成两个单键 Hash**（老坑，0.43.0 又在测试夹具里踩到一次）：
  `finish(installed => [%(name=>'A',version=>'1.0')])` 里的 `name`/`version` 会各自成对，
  插值出 `("A ", " 1.0")` 并喷 `Use of Nil in string context`。造 fixture 一律
  `my @l; @l.push(%(...));`。

### 0.48.0 新增

- **入口体检**（`Installer.ensure-bin-entry`，公开方法以便单测）：安装/升级结束时按平台
  解析规则算出「敲这个命令名实际会执行哪份」，若不是 raku-pm 写的那三类 wrapper，就改名
  备份为 `<名字>.zef-old`（可逆、不删数据）。幂等；**自己那份没写进去时绝不接管** ——
  否则会把唯一入口改名走，用户连命令都没有，比遮蔽更糟。
- **`Platform.pick-command-file`**：唯一的「命令名 → 实际执行文件」判定，`env` 与入口体检
  共用（两处各写一套正是 0.47.0 `env` 给出错答案的原因）。
- **`Installer.global-site-bin-dir`**：promote 的目标必须是**全局 site/bin**。别退回用
  `site-bin-dir` —— 它取链上第一个 basename 为 `site` 的仓库，而 raku-pm 自己的
  `~/.raku-pm/site` 也叫 `site`，于是通过 raku-pm 的 wrapper（`RAKULIB` 已设）启动时会把
  wrapper 写进一个**不在 PATH 上**的目录，用户永远敲不到（`.ps1` 以前也只生成不推广）。
- **`raku-pm which [模块名]`**：不给参数 = 跨仓库冲突总览；给模块名 = 解析归属 + 被遮蔽的
  份数。数据层是 `Reporter.repo-conflicts`；`detect-bin-on-path(:@dirs)` 可注入目录以便测试。
- **wrapper 保留用户已有的 `RAKULIB`**：先存原值 → 设 raku-pm 的 site（排最前，保住
  「raku-pm 装的包优先」）→ 原值非空则追加。三个平台模板都要改；`xt/wrapper-rakulib-run.t`
  真跑 Git Bash 验 shell 语义（`t/wrapper-rakulib.t` 只断言文本 —— 那是两层，别只留一层）。
- **写测试时的两个坑**（都在这轮踩到）：把含 `%*ENV<...>` 的代码当**字符串**写进文件要用
  `q{}`（双引号会在写文件时就把变量插值掉）；`:dirs($a, $b)` 传给 slurpy 数组要写成
  `:dirs([$a, $b])`，否则类型检查失败。

## 项目约定

- **每次改动都要递增 `META6.json` 的版本号**（semver：patch=修 bug / minor=新能力 / major=磁盘布局或行为不兼容变更）。改版本号时同步两份 README 里出现的 `RakuPM:ver<x.y.z>` 示例 —— 这三处 + `Changes` 顶部条目的一致性由 `run-suite.raku` 的文档纪律校验强制。
- **提交/推送前跑 `raku tools/run-suite.raku`**（或先 `raku tools/install-hooks.raku` 装预提交钩子，它自动跑文档纪律 + 暂存文件编译）。推送后单独核对 `git rev-parse HEAD` 与 `origin/master` 是否一致。
- **文档双语**：`README.md` 与 `README.en.md` 保持同步、顶部互链，改一份要检查另一份。

## CI

`.workflow/master-pipeline.yml`（Gitee Go）：`zef install --deps-only .` → `raku tools/run-suite.raku`（同一个门禁脚本，本地跑什么 CI 就跑什么）。跳过 xt/ 在流水线里设 `RAKUPM_CI_XT=0`。**Gitee Go 没有 Rakudo 托管插件**（只有 Maven/Node/Python/PHP/Go），必须 `shell@agent` 绑自有主机组，且 `hostGroupID` 需手动改成实际主机组 ID —— 所以 CI 在配好主机前**实际不会跑**，提交前请本地跑 `raku tools/run-suite.raku`。

## 遗留项（想做但没做成 / 尚未做）

按「别留半成品」的原则登记在这里，而不是塞一个不合格的实现进去。

- **`Reporter.detect-bin-on-path` 的 `&key` 无条件折小写（Linux 上不严谨）**：
  `my &key = -> $p { $p.absolute.Str.subst('\\','/',:g).lc }` —— 小写折叠只在
  Windows/macOS（大小写不敏感）上正确；Linux 上 `${prefix}/bin` 与 `/Home/User/.../bin`
  这类只差大小写的路径会被误判成同一处，于是 `raku-pm env` 可能把别处的候选标成
  「← 自装的（本次）」。**后果纯属显示层**（不影响解析与安装），且要触发得先在 PATH 上
  真的存在只差大小写的两个目录，所以一直没碰。真要修就照 `RakuPM::Prefix.canonical`
  的做法**按平台折叠**（`is-windows()` 决定折不折），并补一条「遮蔽成 linux 时
  大小写不同**不算**同一处」的测试。

- **在真 Linux 上跑一次完整 `t/` + `xt/`（0.47.0 之后的第一优先）**：开发机是 Windows，
  而本轮新收进 Platform 的非 Windows 分支虽然都有遮蔽断言，但**有几件事遮蔽验不了**：
  ① `kill-tree` 在 Unix 上 `SIGKILL` 的**真实效果**（`t/platform.t` 的「真杀一次」用的是
  当前平台，在 Windows 上验的是 taskkill 那条）；② `md5sum` / `md5 -q` 真的存在且输出格式
  与 `parse-md5-output` 的样本一致；③ `mkdir-p` 逐级创建（Windows 的 `CreateDirectoryW`
  会自动建父目录，本机无法区分）；④ `native-path` 的「不做 MSYS 转换」在 Linux 上是否真的
  不误伤。**用户环境是 WSL/Linux，这条最容易在那里结掉** —— 跑 `raku tools/run-suite.raku`
  即可（结果里 `xt/` 若有失败，先按「与基线树对照」的办法区分环境问题与真回归）。
  **进度（0.49.2）**：用户在 WSL 上跑 `bin/raku-pm.raku install .`，**等价于在真 Linux 上
  完整跑了一遍 `t/`** —— 66 个用例里 65 过、1 红（`bin-path-order.t`，宿主依赖，已修）。
  其中 `t/platform.t` 那条「真杀一次」没有 `skip`，所以 ① 确实拿到了真实 Linux 覆盖且通过；
  ②③④ 相关的测试也都在这一轮跑过并通过。**仍未做**：`xt/` 在 Linux 上没跑过
  （`install .` 只跑 `t/`）；以及「`md5-file` 在 Linux 上到底调用了系统 `md5sum` 还是走了
  回退」这类「走的是哪条分支」的逐条确认（现测试只断言结果一致，不保证路径）。
  **教训**：这次能一次命中，靠的正是「发布物必须在真目标平台上跑一遍」——
  `install .` 会跑 `t/`，等于把测试套件变成了发布前的最后一道真实平台闸门。

- **具名实参名的全域静态检查** —— 0.44.0 未做成，**0.46.0 已落地**
  （`tools/NamedArgCheck.rakumod` + `tools/check-named-args.raku`，已接入门禁）。
  实现关键是**全程字符级扫描**，不碰命名捕获。0.44.0 那版失败的三个原因记在这里
  以免重蹈：
  ① Raku 正则里 `[$%@]` 是**分组不是字符类**（`%` 会被当量词直接编译错），
     字符类必须写 `<[$%@]>`；词边界是 `<|w>` 不是 `\b`；
  ② 更致命的是命名捕获配字符类时**匹配上了但捕获是 `Nil`** → `~Nil` 得到 `""`
     → `%declared` 里只留下一个空串键 → 所有命中都被误判成「已声明」而跳过
     → **检查器变成假绿**（比没有检查更糟，正是本项目反复强调的坑）；
  ③ 所以改用字符级扫描：手写「配平括号 + 逐字符取 `:` + sigil + 名字」。
  白名单 `%ALLOWED` 容纳项目外 API 的具名参数（核心 IO / Proc / 正则副词、CPI、
  `Distribution::Path`…），每条写理由 —— 它就是审查记录。另外 `%(...)` Hash 字面量的
  **键**要豁免（用 `balanced-end` 找出 `%(` 的区间）。
- **平台适配层 `RakuPM::Platform`（P1-7 / H9）—— 0.47.0 已落地**。
  所有 `$*DISTRO` / `$*KERNEL` 判断都收进了 `lib/RakuPM/Platform.rakumod`，
  且**由 `t/platform-centralized.t` 强制**（lib/ 别处再直接用这两个动态变量就报错）。
  三平台分支的可达性由 `t/platform.t`（88 例，遮蔽 + 消费方跟随 + 真实 md5 输出样本）
  保证；两个守卫都做过变异验证（含「注释里提到不该误报」的阴性对照）。
- **H9 之后仍留在原地的两类「平台相关」代码（有意为之，不是漏做）**：
  ① `RakuPM::Author` 的 tar 路径处理 —— 它判的是**工具种类**（`tar --version` 探 GNU vs
  BSD libarchive），不是 `$*DISTRO`：在 Git Bash 里跑的 `tar` 与原生 Windows 的 `tar`
  完全不同，用平台判会判错，所以**探测工具比查平台更正确**，保持现状。
  ② `Installer::ShellTemplates` 的三段 shell 模板 —— 那是**内容**不是判断，
  已是无状态纯函数、可单独单测（`t/installer-shell-templates.t`），无需再抽。
  真要做的是给非当前平台**生成出来的产物**补断言（现在靠逐字节比对旧版本保证等价）。
- **`mkdir-p` 需要在 Linux 上实测确认**：Windows 的 `CreateDirectoryW` 会自动建父
  目录，所以本机**无法区分** `.mkdir` 与 `mkdir-p` —— 这也正是那个隐患一直没被发现的
  原因。逐级创建的逻辑本身与平台无关，但要在 Linux/CI 上跑一次真安装才算验证过。
  （用户环境是 WSL/Linux，这条最容易在那里结掉。）
- **TMPDIR 里的测试残骸**：十几个 `raku-pm-new-xt-*` 与几百个 `rakupm-*` 是历次测试
  留下的（多数测试没清理临时目录）。0.46.0 只给 `xt/new-scaffold.t` 补了 `LEAVE` 清理
  与更唯一的目录名，**其余测试还没普查**。它不只是脏，还会制造偶发失败
  （PID 重用撞上残留目录，见 `xt/new-scaffold.t` 那次），值得单独立项。
- **`Store.put` 的 `:%build` 兼容性**：`put` 新增的是可选具名参数，旧调用点不受影响；
  但**别用 `:%build` 简写去传名字不同的变量**（那就撞上面那条 gotcha 了）——
  调用点一律写 `build => %xxx`。
- **入口体检的作用域（0.48.0，两点没做）**：① 它只在**一个目录**（全局 site/bin）里按命令名
  检查，不处理「用户 PATH 更靠前的**别的目录**里也有同名命令」——那是 PATH 顺序问题；
  ② 不处理 `~/.raku-pm/site/bin` 里 CUR 自己生成的 `<name>.exe`（该目录默认不在 PATH，但
  用户若把它加到 PATH 前面，就会出现「同一命令多份、指向不同版本」）。两条都属「改用户
  环境边界」的事，先登记、不在顺手做的范围内。
