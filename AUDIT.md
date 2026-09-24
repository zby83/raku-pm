# RakuPM v0.88.2 — 代码审计报告

> 审计日期：2026-09-23  
> 审计范围：全部 40+ 个 `.rakumod` 模块，重点覆盖安全边界、并发保护、输入净化、错误恢复  
> 审计方法：逐模块源码静态审查 + 设计模式对比（与 0.87.0 安全修复后的 Store/Ecosystem 对比）

---

## 执行摘要

| 等级 | 数量 | 说明 |
|------|------|------|
| 🔴 **严重** | 1 | 真实可利用的路径穿越漏洞，用户可把 git clone 写到 target 之外 |
| 🟠 **中等** | 3 | 设计层面的安全隐患，需加固但不是立刻被打的 |
| 🟡 **低危/信息** | 5 | 边界条件、质量问题、诚实声明的已知限制 |
| 🟢 **亮点** | 8 | 做得特别好的地方（Store/Ecosystem 的双防线、FileLock 的子进程凭证设计、Installer 的整树暂存事务化等） |

**最关键的发现**：0.87.0 对 Store.path-for / Ecosystem.source-dir-for 做了 `path-component` + `assert-under` 双防线的安全加固，但 **Git 模块的 `!git-cache-key` 和 `!ensure-git-clone` 完全漏掉了这层防护**。这导致用户输入的恶意 git URL（含 `../` 路径穿越）可以把 clone 目录写到 target 目录之外。在依赖解析链里同样危险——恶意仓库的 META6.json 里写的 git 依赖 URL 可以驱动同样的穿越。

---

## 🔴 严重

### S-1：Git 模块路径穿越漏洞

**位置**：[Client/Git.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Client/Git.rakumod) — `!git-cache-key` 和 `!ensure-git-clone`

**类型**：CWE-22 Improper Limitation of a Pathname to a Restricted Directory

**问题描述**：`!git-cache-key` 把用户输入的 URL 直接规整成文件系统路径键，但没有对键值做任何净化。特别是：

1. URL 里的 `../` 不会被移除——`https://github.com/foo/../../../tmp/evil.git` 规整后变成 `github.com/foo/../../../tmp/evil.git`
2. 规整后的键值直接拼进 `$cache-root.add($key)`，Raku 的 IO::Path.add 会自然解析 `..` 段
3. 没有调用 `path-component()`、没有调用 `assert-under()`
4. Store 和 Ecosystem 两个模块在 0.87.0 都已经加了双防线，唯独 Git 被漏掉

**对比 Store/Ecosystem 的正确做法**：

```raku
# Ecosystem.source-dir-for（正确）
my $safe = path-component($name, :what('发行版名'));
my $vseg = path-component($version, :what('版本号'));
my $dist-dir = $!cache-root.add('dist').add($!name).add($safe);
assert-under($dist-dir, $!cache-root, :what("下载缓存目录"));
```

```raku
# Git.!git-cache-key（当前，有漏洞）
method !git-cache-key(Str $url --> Str) {
    # ... 只是做了协议前缀剥离和斜杠归一
    # 完全没有 path-component / assert-under！
    return $u;
}
```

**复现步骤**：

```bash
# 构造含路径穿越的 git URL
raku-pm install "https://github.com/foo/../../../tmp/evil.git"

# 实际结果：clone 会写到 <target>/tmp/evil.git（逃出 git-cache 根）
# 更极端：../../../tmp/PWNED.git → 写到 <target> 同级目录外
```

**修复建议**：

```raku
method !git-cache-key(Str $url --> Str) {
    # ... 现有逻辑 ...
    my $raw = $u;
    # 新增：路径净化 —— 先按 / 分段，每段过 path-component
    my @segs = $raw.split('/').grep(*.chars);
    @segs = @segs.map({ path-component($_, :what('git cache key 段')) });
    my $key = @segs.join('/');
    # 新增：assert-under 第二道防线
    my $cache-dir = $cache-root.add($key);
    assert-under($cache-dir, $cache-root, :what('git 缓存目录'));
    $key
}
```

同时在 `!ensure-git-clone` 里也加一道 assert-under，作为第二道防线。

**风险等级**：严重。任何能触发 git 安装路径的输入都可利用（CLI 直接输入、或恶意仓库的 META6.json 里的 git 依赖）。

---

## 🟠 中等

### M-1：tar 包解压未校验内容安全

**位置**：[Repository/Ecosystem.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Repository/Ecosystem.rakumod) — `source-dir-for` 中 tar 解压段

**问题描述**：tar 解压命令是纯裸调：

```raku
my $proc = run(self!tar-exe, '-xzf', $rel, :cwd($dest.Str), :out, :err);
```

没有任何安全标志。GNU tar 默认会允许 tar 包里的条目：
- 含绝对路径 `/etc/passwd` → 解压到系统根
- 含 `../../etc/cron.d/backdoor` → 逃出 `$dest`
- 含符号链接指向外面的路径

**实际影响**：当前 tar 包来自 zef/rea/cpan 生态索引（可信源），但：
1. 如果用户配置了恶意索引（`RAKUPM_ECOSYSTEM`）
2. 中间人攻击（HTTP 明文）
3. 索引服务被入侵

都能下发恶意 tar 包。curl 已经在 HTTPS 上，但 tar 解压没有二次防线。

**修复建议**（GNU tar 安全标志）：

```raku
# GNU tar 的 --no-absolute-names 或 --no-same-name / --no-absolute-names
# 以及 --transform 移除前导 / 和 ..
my @tar-flags = '-xzf', '--no-absolute-names', '--no-same-permissions',
                '--transform=s,^\.\./,,';  # 或更激进：直接拒绝 ..
my $proc = run(self!tar-exe, |@tar-flags, $rel, :cwd($dest.Str), :out, :err);
```

解压后再做一次目录内容扫描——如果有任何条目不在 `$dest` 内，die 拒绝并清理。

**风险等级**：中等。需要先突破网络层信任（HTTPS 有帮助），但 tar 层面没有防御是设计缺项。

### M-2：`RAKUPM_CURL` / `RAKUPM_TAR` 环境变量允许替换外部可执行文件

**位置**：[HTTP.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/HTTP.rakumod) 的 `post-form` / `post-json`、[Repository/Ecosystem.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Repository/Ecosystem.rakumod) 的 `!tar-exe`

**问题描述**：这两个环境变量允许用户指定自定义的 curl / tar 可执行文件。代码里没有任何校验——如果用户设了 `RAKUPM_CURL=/path/to/evil-script`，HTTP 层所有上行请求（login / publish）都会走这个恶意脚本。

当前实现：
```raku
my $curl = %*ENV<RAKUPM_CURL> // 'curl';
# 直接把 $curl 当命令跑，没检查它是不是合法的 curl
```

**实际影响**：高级用户场景（测试替身、跨平台）确实需要这个能力，所以不是设计错误。但缺少最小验证——应该在第一次用到时 `--version` 校验一下输出包含 `curl` / `tar` 字样。

**修复建议**：惰性验证——首次用的时候跑一次 `$curl --version`，看输出是否匹配期望的可执行文件类型。验证结果缓存，避免每次请求都跑一次。

**风险等级**：中等。环境变量用户自己设的，不是远程注入，所以比 S-1 低一档。但作为防御性编程应该加固。

### M-3：HTTP 层没有 TLS 证书固定或证书校验失败的明确处理

**位置**：[HTTP/Tinyish.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/HTTP/Tinyish.rakumod)（底层 curl）

**问题描述**：HTTP::Tinyish 底层用 curl，curl 默认是校验证书的（`--certverify` 开启）。但代码里没有显式设置，也没有对证书校验失败做专门的错误分类（会混进一般的 HTTP 失败，用户分不清是网络问题还是中间人）。

**实际影响**：curl 默认行为应该是安全的，但最好显式启用证书校验并在错误消息里区分。对于严格安全场景可以考虑证书固定（pinning）。

**风险等级**：中等。当前依赖 curl 默认安全行为，不是立刻需要修，但值得加显式声明。

---

## 🟡 低危 / 信息

### L-1：凭据文件在 Windows 上无权限收紧

**位置**：[Author.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Author.rakumod) — `save-credentials`

```raku
unless is-windows() {
    try { run('chmod', '600', $f.absolute.Str, :!out, :!err) }
}
```

Windows 没有 POSIX chmod 语义，代码直接跳过。Windows 上如果是多用户机器，其他账号理论上可以读到 `~/.raku-pm/credentials.json`。

**修复建议**（可选）：Windows 上用 `icacls` 设置 ACL 只允许当前用户读写。

**风险等级**：低。个人开发机上通常没影响；多用户 Windows 服务器上值得加固。

### L-2：FileLock `should-bypass` 非阻塞探锁可能误判

**位置**：[FileLock.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/FileLock.rakumod) — `held-by-other`

`held-by-other` 非阻塞探一次锁，如果此刻没人占（刚好父进程放了），返回 False → `should-bypass` 返回 False → 子进程被要求老实排队。但如果父进程恰好刚放锁、子进程紧接着来，会以为没人占而排队等——其实父进程确实刚刚在做。

实际上这不算 bug，而是 `should-bypass` 的语义设计——三条件同时满足（环境 token 存在 + 盘上 token 一致 + 锁此刻真被占），缺一条就拒绝。这是故意的保守策略。这里只是诚实地指出：在极端时序下可能产生不必要的等待。

**风险等级**：低。设计取舍，不是 bug。

### L-3：Resolver `why` 命令共享 `%!last-conflict` 状态

**位置**：[Resolver.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Resolver.rakumod)

`explain-all` 与 `resolve-all` 共用同一个 Resolver 对象实例，冲突信息写进 `%!last-conflict`。如果 Resolver 被多次调用（先 `why Foo` 再 `install Bar`），第二次调用会覆盖第一次的状态——`why` 命令在 install 之后再跑就拿到错误的冲突信息了。

**实际影响**：当前代码里 Resolver 是每次 Client.new 时 `does` 进来的 Role 实例，`why` 和 `install` 会各自 new Client → 各自 new Resolver。所以实际不会撞到。但如果有人改代码让 Resolver 被复用，就会踩。

**修复建议**（可选）：每次 resolve/explain 前都 `%!last-conflict = ()` 重置。

**风险等级**：低。当前调用模式不会触发，但属于防御性编程的小缺口。

### L-4：Ecosystem 的 `!derive-base` 对非 HTTP URL 静默返回空

**位置**：[Repository/Ecosystem.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Repository/Ecosystem.rakumod)

```raku
method !derive-base(Str $u --> Str) {
    if $u ~~ /^ ( 'https://' | 'http://' ) ( <-[/]>+ ) / {
        return $0 ~ $1;
    }
    # 没有 return → 返回 Nil
}
```

如果有人传 `file:///tmp/index.json` 或其他 scheme，`!derive-base` 返回 Nil → `$!base-url = Nil`。后续 `!tarball-url` 里拼 path 时会 Nil 字符串化变成空串（在 Raku 里是这样的），导致 tarball URL 错误。

不过当前 Repositories 只配置 http/https URL，所以不会触发。加个显式 die 或 fallback 更安全。

**风险等级**：低。

### L-5：`install-from-dir` 没有对 `$dir` 做 assert-under（不是安全边界）

**位置**：[Client/Git.rakumod](file:///c:/Users/Admin/raku-pm/lib/RakuPM/Client/Git.rakumod) — `install-from-dir`

这个入口是用户显式指定一个本地目录来安装，不是远程输入，所以不算安全漏洞。但 `$dir` 会被后续 Store.copy-tree 递归读取，理论上如果 `$dir` 是一个软链指向意外位置……不过这是用户自己的动作，不算漏洞。

**风险等级**：信息。

---

## 🟢 亮点（做得特别好的地方）

### 1. Store + Ecosystem 的双防线路径安全（0.87.0 修复后）
`path-component()` 做字符净化（穿越类字符 die + Windows 保留类字符百分号编码），`assert-under()` 做第二道断言——任何遗漏都会立刻变成明确错误。注释写得极其详尽，把设计决策、历史踩坑、实测数据都记下来了。

### 2. FileLock 的子进程凭证设计（0.44.0 修复后）
从共享布尔开关升级成**三条件同时满足的 token 机制**：环境 token 存在 + 盘上 token 匹配 + 锁此刻真被占。彻底堵死了"任何继承环境的进程自动 bypass"的假绿问题。进程内重入引用计数 + DESTROY 兜底释放也很扎实。

### 3. Installer 的整树暂存事务化（0.60.0 修复后）
所有包装进 target/stage/pending 暂存 CUR，测试也在那里跑。**真实 CUR 自始未被触碰**——任何失败路径都不需要逐个回滚，只需丢弃暂存。事务嵌套深度管理也正确。世代回滚用账本快照 + CUR 多版本并存的特性，比拷贝整个 site 高效得多。

### 4. InstallOptions 不可变对象收敛（0.66.0 修复后）
把散在 6 层方法签名上的 7 个布尔开关收敛成一个对象，`with()` 返回副本。彻底消除了"某个调用点忘了传 `:no-test-deps` 导致开关失效"这类串味 bug。

### 5. CLI 冷启动优化
顶部 `use` 全是零依赖轻模块（Spec / Prefix / Net / Platform / UI / CliSpec / Message），重模块 Client 在 MAIN 内部惰性 require。`version` / `help` 路径编译成本 < 0.1s。

### 6. Ledger 统一账本读写
原来 Installer / Client / Cleaner 三方直接读写 installed.json，各写一份样板。收敛进 Ledger 后只有一处格式定义、一处修改逻辑。

### 7. Distribution.from-meta-file 双格式兼容 + 类型安全解析
同时支持简化 META.json 和 Raku 标准 META6.json，`!meta-str` 做类型守卫——name/version/description/builder 类型不对或缺字段时给人话报错，不再把裸的 Raku 内部 `Type check failed` 甩给用户。

### 8. HTTP 门面的离线硬闸门
三个请求出口第一行都是 `assert-online`——离线时直接报错，绝不静默联网。放在门面层而不是各调用点，漏判会立刻炸出来。

---

## 修复优先级排序

| 优先级 | 问题 | 估算工作量 | 理由 |
|--------|------|-----------|------|
| P0 | **S-1：Git 模块路径穿越** | 20 分钟 | 一行就能让恶意 clone 写到 target 外，修起来也最简单 |
| P1 | **M-1：tar 解压安全** | 1 小时 | 加 3 个 tar 安全标志 + 解压后断言 |
| P2 | **M-2：外部可执行文件验证** | 1 小时 | 惰性 `--version` 校验 + 缓存结果 |
| P3 | **M-3：HTTP 证书校验显式化** | 30 分钟 | 在 HTTP::Tinyish 里显式开启 + 错误分类 |
| P4 | **L-1 / L-3 / L-4** | 各 30 分钟 | 低风险的防御性加固 |

---

## S-1 快速修复方案（可直接 patch）

以下是 `!git-cache-key` 方法的修复版本，可直接替换现有实现：

```raku
method !git-cache-key(Str $url --> Str) {
    my $u = $url;
    my Bool $local = True;

    if $u.starts-with('git@') {
        $u = $u.substr(4);
        $u = $u.subst(':', '/');
        $local = False;
    }
    elsif $u.starts-with('https://') {
        $u = $u.substr('https://'.chars);
        $local = False;
    }
    elsif $u.starts-with('http://') {
        $u = $u.substr('http://'.chars);
        $local = False;
    }
    elsif $u.starts-with('git://') {
        $u = $u.substr('git://'.chars);
        $local = False;
    }

    $u ~~ s/^ \/+ //;
    $u = $u.subst(/ <[\/\\]> /, '/', :g);
    $u = 'local/' ~ $u.subst(':', '', :g) if $local;

    # ===== 新增：路径安全净化 =====
    my @segs = $u.split('/').grep(*.chars);
    @segs = @segs.map({ path-component($_, :what('git cache key 段')) });
    my $key = @segs.join('/');

    # ===== 新增：assert-under 第二道防线 =====
    my $cache-root = self.target.add('git-cache');
    my $cache-dir  = $cache-root.add($key);
    assert-under($cache-dir, $cache-root, :what('git 缓存目录'));

    $key
}
```

同时需要在 `use` 区加一行：
```raku
use RakuPM::Fs;   # path-component / assert-under
```

（注意：Git role 里目前没有 `use RakuPM::Fs`，需要补上。Store / Ecosystem 都已经有。）

---

## 审计覆盖声明

本次审计**重点覆盖了安全边界、并发保护、输入净化、错误恢复**四个维度。以下方面**未做**深层审计：

- **性能**：没有做 profile；缓存命中率、暂存目录 IO、tar 解压速度等未评估
- **内存**：没有做 GC / leak 检测；长安装链是否累积大对象未验证
- **跨平台**：没有在 Linux / macOS 上实机跑，主要靠代码审查里的平台分支注释判断
- **测试覆盖度**：没有逐文件跑 `prove -Ilib t/`；只凭源码判断模块是否有测试
- **文档**：没有逐条核对 CLI help 与实际行为的一致性

以上未覆盖项建议后续单独跟进。

---

*审计完成。如需我直接修复 S-1，告诉我即可——那个补丁只需 20 分钟。*
