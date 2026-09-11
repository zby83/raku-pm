# RakuPM::Installer — 把 store 里的包「激活」到 Raku 能找到的地方
#
# 【为什么不是简单地往 lib/ 里复制文件】
# Raku 的 `use Foo:ver<1.2.3>` 是要按版本挑模块的，而一个平铺的
# `target/lib/*.rakumod` 目录**没有任何版本元数据**——Raku 的
# CompUnit::Repository::FileSystem 只能从文件路径推出模块名，推不出版本，
# 于是 `:ver<>` 约束会被无条件满足：
#
#     lib/ 里是 2.0.0，写 `use MultiVer:ver<1.1.0>` 会【静默加载 2.0.0】。
#
# 这是最糟的一类失败——不报错，只是给你错的版本。
#
# 正确做法是用 Raku 官方的 **CompUnit::Repository::Installation**
# （也就是 zef 装包用的那套机制，site / home / vendor 都是它）：
#   · 它按「发行版」存元数据，同一模块的多个版本可以并存；
#   · `use Foo:ver<1.1.0>` 由 Rakudo 自己解析，挑不到就报错；
#   · 预编译（.precomp）由它管理，不用我们自己调 raku -M；
#   · 卸载有原生支持。
#
# 所以「安装」= 把 store 里的发行版交给 CUR::Installation 装进
# `$RAKUPM_TARGET/site/`；raku-pm 自己的 installed.json 只作账本用。

use RakuPM::Distribution;
use RakuPM::Store;
use RakuPM::Version;
use JSON::Fast;

unit class RakuPM::Installer;

has IO::Path $.target is required;       # 安装根目录，如 ~/.raku-pm
has RakuPM::Store $.store is required;   # 包存储
has Bool $.promote-bin = False;          # 装完把 wrapper 复制进 rakudo site/bin
                                         # （zef 同款：site/bin 在 PATH 上，装完即用）。
                                         # 默认关：库调用方（测试/嵌入）不该动系统目录，
                                         # 只有 CLI（bin/raku-pm.raku）显式开启。
has $!cur;                               # CompUnit::Repository::Installation（惰性创建）

# ---- P6：原子安装 + 世代回滚 ----
# 事务是可嵌套的：install-chain 里装 git 依赖时会递归回到 install-chain，
# 只有最外层那一次真正开世代 / 提交 / 回滚。
has Int  $!tx-depth = 0;     # 嵌套深度（>1 表示内层复用外层事务）
has      %!tx;               # 当前事务：{ id, dir, label, before(账本快照) }
has      @!tx-installed;     # 本次事务装进 CUR 的 { name, version }
has      @!tx-bins;          # 本次事务新建的 bin 文件（回滚时删掉）

# ============ 对外接口 ============

# Raku 侧的仓库目录，也是用户要加进 RAKULIB 的那个路径
method repo-prefix(--> IO::Path) { $!target.add('site') }

# 用户要把这个串加进 RAKULIB 才能 use 到装好的包。
# `inst#` 前缀是必须的：它告诉 Rakudo「按 Installation 仓库解析这个目录」，
# 否则会被当成普通文件仓库，多版本元数据就读不出来了。
method raku-lib-spec(--> Str) { 'inst#' ~ self.repo-prefix.absolute }

# zef 同款 bin 目录：仓库链上 basename 为 site 的 Installation 仓库的 bin/。
# zef 装包时把 bin wrapper 放进 <rakudo>/share/perl6/site/bin/ —— 这个目录在
# rakudo 安装时就进了用户的 PATH，所以 zef 装完命令立即能用。我们也把
# wrapper 复制一份过去，达成同款效果。找不到 site 仓库时返回空。
# :$chain 可注入（测试用）；生产路径不传，走进程仓库链。
method site-bin-dir(:$chain = $*REPO.repo-chain --> IO::Path) {
    for @$chain -> $repo {
        next unless $repo.defined && $repo ~~ CompUnit::Repository::Installation;
        my $prefix = (try { $repo.prefix.absolute }) // '';
        next unless $prefix.chars;
        my $io = $prefix.IO;
        return $io.add('bin') if $io.basename eq 'site';
    }
    # 兜底：第一个 Installation 仓库的 bin（如没有名为 site 的）
    for @$chain -> $repo {
        next unless $repo.defined && $repo ~~ CompUnit::Repository::Installation;
        my $prefix = (try { $repo.prefix.absolute }) // '';
        return $prefix.IO.add('bin') if $prefix.chars;
    }
    IO::Path.new('')
}

# 从 store 激活某个包到 CUR::Installation。
# :source 记录包的来源目录（本地目录/git clone 的那份）—— 账本里带上它，
# `raku-pm installed` 才能告诉用户「这个包的源码在哪」，重装/修改有迹可循。
method install(RakuPM::Distribution $dist, Str :$source = '',
               Str :$reason = 'dependency' --> Nil) {
    # 校验 store 中确有该版本且内容完整
    die "store 中没有 {$dist.name} {$dist.version}" unless $!store.has($dist.name, $dist.version);
    unless $!store.verify($dist.name, $dist.version) {
        die "完整性校验失败：{$dist.name} {$dist.version} 内容已被修改";
    }

    my $dir  = $!store.path-for($dist.name, $dist.version);
    my $meta = $dir.add('META6.json');
    die "{$dist.name} {$dist.version} 缺少 META6.json（老版本 store，请重新入库）" unless $meta.e;

    # Distribution::Path 会自己按 META6.json 里的 provides 把 lib/ 下的文件收进来
    my $d6 = Distribution::Path.new($dir, :meta-file($meta));
    # :force —— 重复安装同一版本时覆盖，而不是抛「已安装」。
    # :precompile(False) —— 关键：CUR::Installation.install 的预编译只把【目标
    # CUR 自身】当加载上下文，不含 rakudo core 仓库。native 包 `use NativeCall`
    # 在预编译期就因 core 不在链上而「Could not find NativeCall」崩溃，导致
    # 整个安装失败。跳过安装期预编译，让模块在用户首次 `use` 时（那时 core
    # 在 $*REPO 链上）再懒预编译 —— 与 zef 装 native 包同源机理（zef 把目标
    # CUR 注册进仓库链，所以它能预编译；这里退一步用懒预编译，效果等价）。
    # 同版本重装前先摘掉 CUR 里的旧条目。
    # 理由（zby 的 GDBM 现场）：上一次安装可能留下「sources/<hash> 还在、
    # dist/<id> 却没了」的半截条目。这时 use 会解析到那份旧源码，而
    # %?RESOURCES 指向已不存在的 site/dist/<id> → 报 "Failed to open file
    # .../site/dist/<id>"。install(:force) 并不总能覆盖干净这种残缺状态，
    # 所以显式先摘后装，保证这一版是干净写进去的（同版本，不影响多版本共存）。
    for self!repo.installed.grep({
            (.meta<name> // '') eq $dist.name && (.meta<version> // '') eq $dist.version
    }) -> $old {
        try self!repo.uninstall($old);
    }

    self!repo.install($d6, :force, :precompile(False));

    # P6：事务开着就把这次装进去的 (name, version) 记下来 —— 回滚时按这张清单
    # 从 CUR 摘掉。CUR 支持多版本并存，所以摘掉新版本不会动到旧版本。
    @!tx-installed.push(%( name => $dist.name, version => $dist.version )) if $!tx-depth;

    # bin 字段（CUR::Installation 不处理它，zef 也是另起一个 ExtractBin 服务）
    self!install-bin($dir);

    self!record($dist, :$source, :$reason);
}

# 把某个包标记为「用户点名要的」（explicit）。依赖回收永远不会动它。
# 自底向上的安装顺序里，@order 最后一个就是本次的目标包（依赖在前），
# 所以 Client 在链跑完后拿它来标 explicit。
method mark-explicit(Str $name --> Nil) {
    my $installed = $!target.add('installed.json');
    return unless $installed.e;
    my $j = try from-json($installed.slurp);
    ($j ~~ Failure || ! $j.defined) and die "安装账本 {$installed} 解析失败（可能已损坏）：{$!.message}";
    my @list = $j.List;
    my $idx = @list.first({ ($_<name> // '') eq $name }, :k);
    return unless $idx.defined;
    return if (@list[$idx]<reason> // '') eq 'explicit';
    @list[$idx]<reason> = 'explicit';
    $installed.spurt(to-json(@list, :sorted-keys));
}

# 测试用「暂存安装」：把包装进一个【临时 CUR】（target/stage/<name>-<ver>），
# 返回它的 inst# 前缀串。目的：让测试用例能像 zef 那样从 CUR 加载模块，
# 于是 %?RESOURCES 被填充，native 包才能找到 resources/libraries/* 下的动态库。
# 平铺 -I lib 加载时 %?RESOURCES 是 Nil → is native(Nil) 在调用时报
# Slip (Empty)。这是 GDBM 在 raku-pm 下测试崩溃的根因，zef 靠「先装 CUR 再测」
# 绕开。本方法只装 CUR、不写账本、不装 bin、不进锁；装失败返回空串（调用方
# best-effort 退回 -I lib 旧行为，非 native 包完全不受影响）。
# 摘掉 CUR 里【同名同版】的旧条目。返回是否真摘掉了东西。
#
# 为什么要在「测试之前」就摘：site 里可能留着上一轮的半截副本
#（sources/<hash> 在、dist/<id> 已丢，或资源根本没生成）。那份会被 `use`
# 解析到，于是 %?RESOURCES 指向已经不存在的 site/dist/<id> —— 报
# "Failed to open file .../site/dist/<id>"，而实际上我们刚建好的暂存 CUR 里
# 那份是好的（zby 的 GDBM 现场）。先摘掉旧副本，测试才会打到新装的这份上。
# 只摘同版本，不影响多版本共存。装着再写回（install 里还有一次同款清理）。
method purge-cur-entry(RakuPM::Distribution $dist --> Bool) {
    my $n = 0;
    for self!repo.installed.grep({
            (.meta<name> // '') eq $dist.name && (.meta<version> // '') eq $dist.version
    }) -> $old {
        try { self!repo.uninstall($old); $n++ }
    }
    $n > 0
}

method stage(RakuPM::Distribution $dist --> Str) {
    return '' unless $!store.has($dist.name, $dist.version);
    my $dir  = $!store.path-for($dist.name, $dist.version);
    my $meta = $dir.add('META6.json');
    return '' unless $meta.e;

    my $stage-prefix = $!target.add('stage').add("{$dist.name}-{$dist.version}");
    # 【每次都从空目录重建】上一轮可能留下半截的 CUR（cleanup-stage 没删干净、
    # 或上次进程被中断）。CUR::Installation 在残缺目录上 new + install 会抛，
    # 抛了就被下面的 try 吞掉、返回空串 → 调用方退回 -I lib → native 包的资源
    # 又取不到，甚至解析到 site 里那份老的、坏的副本上去（GDBM 在 zby 的
    # 0.31.9 现场就是这样：明明 stage 上一版还好用，这一版却加载了
    # site/sources/… 并报 site/dist/<id> 不存在）。先清空可让结果可复现。
    try self!rm-tree($stage-prefix);
    try {
        $stage-prefix.mkdir;
        my $cur = CompUnit::Repository::Installation.new(prefix => $stage-prefix.absolute);
        my $d6  = Distribution::Path.new($dir, :meta-file($meta));
        # :precompile(False) —— 与 install 同款理由（CUR 预编译缺 core 链会
        # 让 native 包 use NativeCall 在预编译期崩）。懒预编译即可。
        $cur.install($d6, :force, :precompile(False));
        # 自检：暂存 CUR 里必须真有这个发行版。「spec 给了、里面却没有」会让
        # 测试静默打到 site 的旧副本上 —— 那是最难查的一类问题。
        return 'inst#' ~ $stage-prefix.absolute
            if $cur.installed.first({ (.meta<name> // '')    eq $dist.name
                                   && (.meta<version> // '') eq $dist.version });
    }
    # 暂存失败：best-effort 退回 -I lib 旧行为。但【必须】说出来 —— 静默失败
    # 会让 native 包的报错指向完全不相干的地方（比如 site 里那份旧副本），
    # 排查成本极高。
    note "  ⚠ 无法为 {$dist.name} 建立暂存 CUR，测试将退回 -I lib"
       ~ "（声明了 resources/native-libs 的包可能取不到资源）";
    return '';
}

# 删掉某包的暂存 CUR（测试跑完、最终也装好了之后清理，避免 target/stage 累积）。
method cleanup-stage(RakuPM::Distribution $dist --> Nil) {
    my $sp = $!target.add('stage').add("{$dist.name}-{$dist.version}");
    self!rm-tree($sp);
}

# 递归删目录树（Raku 没有内置的 rm -rf；best-effort，忽略单文件失败）。
method !rm-tree(IO::Path $p --> Nil) {
    return unless $p.e;
    if $p.d {
        for $p.dir -> $child { self!rm-tree($child) }
        try $p.rmdir;
    }
    else {
        try $p.unlink;
    }
}

# ============ P6：原子安装 + 世代回滚 ============
#
# 借鉴 Nix 的「原子世代」：一次 install 要么完全生效、要么完全不生效；
# 每次成功落地都留一个世代（installed.json 的快照 + 本次装了什么），
# 随时可以 `raku-pm rollback` 退回上一世代。
#
# 【为什么用「账本快照」而不是拷贝整个 site】
# CUR::Installation 天然支持多版本并存：装新版本不会抹掉旧版本。所以
# 「回滚」= 把本次装进去的版本从 CUR 摘掉 + 把账本恢复成事务前那份 ——
# 旧版本本来就还在 CUR 里，不需要从别处搬回来。世代因此只是一份几 KB 的
# JSON，不用复制几百 MB 的 site/。这是 Raku 的 CUR 设计送的便宜。
#
# 【边界（诚实声明）】
#   · build / test 阶段发生在源码目录，不碰 target，本来就是原子的；
#     本事务保护的是「激活进 target CUR + 写账本 + 放 bin」这一段。
#   · 同版本 --force 重装被回滚时，CUR 里那份会被摘掉，此时若 store 里还有
#     该版本会重新装回（见 rollback-transaction 末尾的补齐）。

method generations-dir(--> IO::Path) { $!target.add('generations') }

# 开事务（可嵌套）。返回事务哈希。
method begin-transaction(Str :$label = 'install' --> Hash) {
    $!tx-depth++;
    return %!tx if $!tx-depth > 1;      # 内层：复用外层事务

    @!tx-installed = ();
    @!tx-bins      = ();
    my $dir = self.generations-dir;
    $dir.mkdir;
    my $id  = self!next-generation-id($dir);
    my $ledger = $!target.add('installed.json');
    %!tx = (
        id      => $id,
        dir     => $dir.add($id),
        label   => $label,
        started => DateTime.now.Str,
        # 事务前的账本快照 —— 回滚的真值来源（没有账本就视作空安装）
        before  => $ledger.e ?? $ledger.slurp !! '[]',
    );
    %!tx<dir>.mkdir;
    %!tx<dir>.add('before.json').spurt(%!tx<before>);
    %!tx
}

# 提交：把「提交后」的账本存成这个世代的 manifest，设为当前世代，裁剪老的。
method commit-transaction(--> Nil) {
    return unless $!tx-depth;
    $!tx-depth--;
    return if $!tx-depth > 0;           # 内层：等最外层一起提交

    my %tx = %!tx;
    return unless %tx<id>.defined;

    # 本次其实没装任何东西（全是「已安装，跳过」）→ 不留世代，
    # 否则 `raku-pm install` 反复敲会刷出一堆内容相同的空世代。
    if @!tx-installed.elems == 0 {
        try self!rm-tree(%tx<dir>);
        %!tx = (); @!tx-installed = (); @!tx-bins = ();
        return;
    }

    %tx<dir>.add('meta.json').spurt(to-json({
        id         => %tx<id>,
        label      => %tx<label>,
        created-at => DateTime.now.Str,
        started-at => (%tx<started> // ''),
        installed  => @!tx-installed.map({ "{.<name>} {.<version>}" }).List,
    }, :sorted-keys));

    my $ledger = $!target.add('installed.json');
    %tx<dir>.add('manifest.json').spurt($ledger.e ?? $ledger.slurp !! '[]');

    self!set-current-generation(%tx<id>);
    self!prune-generations();

    %!tx = (); @!tx-installed = (); @!tx-bins = ();
}

# 回滚：把 target 恢复成事务开始前的样子。
method rollback-transaction(--> Nil) {
    return unless $!tx-depth;
    $!tx-depth = 0;                     # 一旦回滚就是整条链作废
    my %tx = %!tx;
    return unless %tx<id>.defined;

    note "⚠ 安装未全部成功，正在回滚到本次操作前的状态…";

    # 1) 删掉本次新建的 bin
    for @!tx-bins -> $p { try $p.IO.unlink if $p.IO.e }
    # 2) 从 CUR 摘掉本次装进去的版本（旧版本仍在 CUR 里，不受影响）
    for @!tx-installed.reverse -> %d {
        try self.uninstall(%d<name>, :version(%d<version>));
    }
    # 3) 恢复账本（放最后：uninstall 会改账本，最终态必须与快照一致）
    $!target.add('installed.json').spurt(%tx<before>);
    # 4) 补齐：快照里有、但 CUR 里已经没了的版本（同版本 --force 重装的回滚）
    #    从 store 装回，避免「账本说装了、实际加载不到」。
    self!restore-missing-from-store(%tx<before>);
    # 5) 丢弃这个半成品世代
    try self!rm-tree(%tx<dir>);

    %!tx = (); @!tx-installed = (); @!tx-bins = ();
}

# 账本里有、但 CUR 里没有的版本 → 从 store 装回（best-effort）。
#
# 【只补「激活版本」，绝不按 versions[] 逐个补】
# 账本的 versions[] 是「这个包装过的所有版本」的【历史】，里面很多版本早就不在
# CUR 里了 —— 最典型的就是 raku-pm 自己：每次 self-upgrade 都往里加一条。
# 若按 versions[] 逐个装回，就会把历史上每个版本都重装一遍：
#   · 每装一次就重写一遍 bin wrapper（自包含 wrapper 带版本号）→ 输出刷屏，
#     看着像死循环（zby 的 LibXML 现场：构建失败后回滚，刷了几十行
#     "bin/raku-pm ← 自包含 bash wrapper"，只能 ^C）；
#   · 更糟的是 wrapper 最后可能指向一个【旧版本】的 raku-pm。
# 回滚的目标是「恢复成事务前的样子」，而那个样子就是当时的【激活版本】。
method !restore-missing-from-store(Str $ledger-json --> Nil) {
    my @entries = (try from-json($ledger-json)) // ();
    return unless @entries.elems;
    for @entries -> %e {
        my $name = %e<name> // next;
        my $v = self!active-version-of(%e);
        next unless $v.chars;
        next if self.cur-has($name, $v);
        next unless $!store.has($name, $v);
        my $meta = $!store.path-for($name, $v).add('META6.json');
        next unless $meta.e;
        try self.install(RakuPM::Distribution.from-meta-file($meta));
    }
}

# CUR 里是否已装了某个包的某个版本
# CUR（site）里是否已装了某个包的某个版本。
# 公开：回滚/世代回滚都靠它判断「要不要装回」，测试也要能查。
method cur-has(Str $name, Str $version --> Bool) {
    so self!repo.installed.first({
        (.meta<name> // '') eq $name && (.meta<version> // '') eq $version
    })
}

# ---- 世代的读写 ----

method !next-generation-id(IO::Path $dir --> Str) {
    my @ids = $dir.dir.grep(*.d).map(*.basename).grep(/^ \d+ $/).sort;
    (@ids ?? @ids[*-1].Int + 1 !! 1).fmt('%06d')
}

method !set-current-generation(Str $id --> Nil) {
    self.generations-dir.mkdir;
    self.generations-dir.add('current').spurt($id);
}

# 当前世代 id（没有世代则空串）
method current-generation(--> Str) {
    my $f = self.generations-dir.add('current');
    $f.e ?? $f.slurp.trim !! ''
}

# 所有世代（按 id 升序），每条含 id / created-at / label / installed 列表
method list-generations(--> List) {
    my $dir = self.generations-dir;
    return () unless $dir.d;
    my $cur = self.current-generation;
    $dir.dir.grep(*.d).map(*.basename).grep(/^ \d+ $/).sort.map(-> $id {
        my $mf = $dir.add($id).add('meta.json');
        my %m  = $mf.e ?? ((try from-json($mf.slurp)) // {}) !! {};
        %(
            id         => $id,
            current    => ($id eq $cur),
            created-at => (%m<created-at> // ''),
            label      => (%m<label> // ''),
            installed  => (%m<installed> // []),
        )
    }).List
}

# 只保留最近 $keep 个世代（当前世代永不删）
method !prune-generations(Int $keep = 10 --> Nil) {
    my @g = self.list-generations;
    return if @g.elems <= $keep;
    for @g[0 ..^ (@g.elems - $keep)] -> %g {
        next if %g<current>;
        try self!rm-tree(self.generations-dir.add(%g<id>));
    }
}

# 退回到某个世代：让 target 与该世代的 manifest 一致。
#   · 现在有、目标世代没有的版本 → 卸载
#   · 目标世代有、现在没有的版本 → 从 store 装回
# 装不回（store 里已被 gc 掉）会警告，不中断 —— 直接把世代切成当前。
method rollback-to(Str $id --> Nil) {
    my $dir = self.generations-dir.add($id);
    die "没有世代「$id」（用 `raku-pm generations` 看看有哪些）" unless $dir.d;
    my $mf = $dir.add('manifest.json');
    die "世代「$id」缺少 manifest.json（可能是不完整的旧世代）" unless $mf.e;

    my @want = (try from-json($mf.slurp)) // ();
    my @now  = self.list-installed;

    # 1) 多余的版本 → 卸载
    for @now -> %e {
        my $name = %e<name> // next;
        my %w  = @want.first({ (.<name> // '') eq $name }) // %();
        my @wv = self!versions-of(%w);
        for self!versions-of(%e) -> $v {
            next if $v (elem) @wv;
            self.uninstall($name, :version($v));
        }
    }
    # 2) 缺失的版本 → 从 store 装回
    for @want -> %w {
        my $name = %w<name> // next;
        for self!versions-of(%w) -> $v {
            next if self.cur-has($name, $v);
            unless $!store.has($name, $v) {
                note "  ⚠ store 里没有 {$name} {$v}，无法装回（跳过）";
                next;
            }
            my $meta = $!store.path-for($name, $v).add('META6.json');
            next unless $meta.e;
            self.install(RakuPM::Distribution.from-meta-file($meta));
        }
    }
    self!set-current-generation($id);
}

# ============ 安装一致性检查（raku-pm verify 的第二段） ============
#
# 「内容完整性」只回答 store 源码有没有被改；这里回答的是更致命的问题：
# 账本 / CUR / store / resources 四者是否对得上。今天踩的坑基本都在这里：
#   · 账本记着已装、CUR 里没有（= site/dist/<id> 损坏那类半截状态）
#   · CUR 有、账本没记（影响 installed / 依赖回收 / 世代回滚）
#   · 声明了 resources 但文件没生成（构建没跑成功 → libresources.so）
#   · 账本有、store 没有（回滚装不回来）
#
# 返回 [{ kind, name, version, detail, fixable }]。
method consistency-issues(--> List) {
    my @issues;

    # CUR 里实际装着什么
    my %cur;
    for self!repo.installed -> $d {
        my $n = ($d.meta<name> // '').Str;
        my $v = ($d.meta<version> // $d.meta<ver> // '').Str;
        next unless $n.chars && $v.chars;
        %cur{"$n\0$v"} = True;
    }

    # ① 账本有、CUR 没有 / ② 账本有、store 没有
    for self.list-installed -> %e {
        my $name = %e<name> // next;
        for self!versions-of(%e) -> $v {
            unless %cur{"$name\0$v"}:exists {
                @issues.push(%( kind => 'missing-in-cur', name => $name, version => $v,
                    detail => '账本记着已装，但 CUR 里没有（dist 条目可能损坏）',
                    fixable => False ));
            }
            unless $!store.has($name, $v) {
                @issues.push(%( kind => 'missing-in-store', name => $name, version => $v,
                    detail => 'store 里没有源码（回滚/重装装不回来）',
                    fixable => False ));
            }
        }
    }

    # ③ CUR 有、账本没记
    my %ledger;
    for self.list-installed -> %e {
        my $name = %e<name> // next;
        %ledger{"$name\0$_"} = True for self!versions-of(%e);
    }
    for self!repo.installed -> $d {
        my $n = ($d.meta<name> // '').Str;
        my $v = ($d.meta<version> // $d.meta<ver> // '').Str;
        next unless $n.chars && $v.chars;
        next if %ledger{"$n\0$v"}:exists;
        @issues.push(%( kind => 'missing-in-ledger', name => $n, version => $v,
            detail => 'CUR 里装着，但账本没记（不影响加载，影响 installed / 依赖回收 / 回滚）',
            fixable => True ));
    }

    # ④ 入库时声明过的 resources，文件后来没了。
    # 【查不到的一类，别硬查】：如果构建压根没跑成功，资源就不会被声明进去
    # —— Store.!existing-resources 故意只声明磁盘上真实存在的资源（声明了却
    # 找不到会让 CUR::Installation 装不上）。所以「构建失败导致资源缺失」在
    # store 元数据里不留痕迹，这里查不出来，也不假装能查。
    for self.list-installed -> %e {
        my $name = %e<name> // next;
        my $v = self!active-version-of(%e);
        next unless $v.chars && $!store.has($name, $v);
        my $mf = $!store.path-for($name, $v).add('META6.json');
        next unless $mf.e;
        my $dist = try RakuPM::Distribution.from-meta-file($mf);
        next unless $dist.defined;
        my $dir = $!store.path-for($name, $v);
        for @($dist.resources) -> $res {
            next unless $res.chars;
            next if self!resource-present($dir, $res);
            @issues.push(%( kind => 'missing-resource', name => $name, version => $v,
                detail => "声明了资源 {$res} 但文件没生成（构建可能没跑成功）",
                fixable => False ));
        }
    }
    @issues.List
}

# 资源文件是否已经生成。
# libraries/* 用【包含匹配】而不是硬编平台文件名：
# libraries/gdbmhelper 在磁盘上可能是 libgdbmhelper.so / gdbmhelper.dll /
# libgdbmhelper.dylib，声明里带不带 lib 前缀两种写法都有，硬编形状必误报。
method !resource-present(IO::Path $store-dir, Str $res --> Bool) {
    return True if $store-dir.add('resources').add($res).e;
    if $res.starts-with('libraries/') {
        my $base = $res.substr('libraries/'.chars);
        my $ldir = $store-dir.add('resources').add('libraries');
        return True if $ldir.d && $ldir.dir.first({ .basename.contains($base) });
    }
    False
}

# 把「CUR 有、账本没记」的条目补进账本（verify --fix）。返回补了几条。
method adopt-from-cur(:$chain --> Int) {
    my $n = 0;
    # 默认用【自己这个 CUR】，不要用进程的 $*REPO 链：
    # 库调用/测试场景下 $*REPO 里根本没有 inst#<target>/site（CLI 之所以能靠它，
    # 是因为 wrapper 设了 RAKULIB），拿进程链去找会认不到自己的包；更糟的是
    # 若不过滤，会把 zef 站里的发行版也补进我们的账本（实测会误补 51 条）。
    my @repos = $chain.defined ?? @$chain !! (self!repo,);
    my $own-prefix = self.repo-prefix.absolute;
    for @repos -> $repo {
        next unless $repo.defined && $repo ~~ CompUnit::Repository::Installation;
        # 显式传 :$chain 时才需要按前缀筛（只认自家 site）
        if $chain.defined {
            my $prefix = (try { $repo.prefix.absolute }) // '';
            next unless $prefix && $prefix eq $own-prefix;
        }
        for $repo.installed -> $d {
            my $name = ($d.meta<name> // '').Str;
            my $v    = ($d.meta<version> // $d.meta<ver> // '').Str;
            next unless $name.chars && $v.chars;
            next if $v (elem) self.installed-versions($name);
            # 先把 CUR 的 dist 元数据落成临时 META6.json，再走 from-meta-file ——
            # 不手工挑字段构造 Distribution（漏字段这个坑已经踩过三次）。
            my $tmp = $*TMPDIR.add("rakupm-adopt-{$*PID}-{$name}-{$v}.json");
            my $dist = do {
                my $ok = try { $tmp.spurt(to-json($d.meta)); True };
                $ok ?? (try RakuPM::Distribution.from-meta-file($tmp)) !! Nil;
            };
            try $tmp.unlink;
            next unless $dist.defined;
            self.record-entry($dist);
            $n++;
        }
    }
    $n
}

# 一条账本/清单条目里的全部版本（兼容只有 version 字段的老格式）
method !versions-of(%e --> List) {
    (|@(%e<versions> // []), (%e<version> // ''))
        .grep({ .defined && .chars }).unique.sort.List
}

# 把 META6.json bin 字段里的脚本放到 $!target/bin/ 下，去掉 .raku/.rakumod 后缀。
#
# 为什么不靠 CUR::Installation：Distribution::Path 的 install 语义只覆盖
# provides/lib 的模块挂载，bin 字段是「可执行脚本」另一回事。zef 在
# lib/Zef/Service/Shell/ExtractBin.rakumod 单独做这件事，raku-pm 走自己的实现。
#
# 软链 vs 复制：
#   · 软链：源文件改了，目标立即生效；装新版时直接换 symlink。
#   · 复制：跨文件系统 / 无 symlink 权限时退路。
#   都尝试，软链失败就退化到复制。
method !install-bin(IO::Path $dist-dir --> Nil) {
    my $meta-file = $dist-dir.add('META6.json');
    return unless $meta-file.e;
    my $j = try from-json($meta-file.slurp);
    return if $j ~~ Failure || ! $j.defined;     # META6 损坏 → 当没有 bin 字段（方法返回 Nil）
    my %meta = $j;
    my @bin = (%meta<bin> // ()).flat;
    return unless @bin.elems;

    my $bin-dir = $!target.add('bin');
    $bin-dir.mkdir;

    # 自装 RakuPM 自身时，生成「自包含 wrapper」——不靠软链解析、不靠
    # $*PROGRAM.parent(2) 推 lib/ 位置（复制品场景会失）。bash wrapper
    # hardcode 目标绝对路径，从 store 里挑最新的 RakuPM 副本 + 设 RAKULIB。
    # 这样不管是软链还是复制品，wrapper 在 PATH 里都能跑；旧版 zef 装的
    # 断链 wrapper 也就不会干扰用户。
    my $is-self = (%meta<name> // '') eq 'RakuPM';

    for @bin -> $rel {
        my $src = $dist-dir.add($rel);
        next unless $src.e;

        # 目标文件名：去掉 .raku / .rakumod 后缀（POSIX 风格的可执行命令名）。
        my $src-name = $src.IO.basename;
        my $base = $src-name;
        $base ~~ s/ '.' rakumod $//;
        $base ~~ s/ '.' raku    $//;

        my $dst = $bin-dir.add($base);

        if $is-self {
            my $version = (%meta<version> // '').Str;
            self.write-self-wrapper($dst, :$version);
        }
        else {
            # 其他发行版：软链优先；不行就 copy（覆盖旧版本用的可能是更旧符号链）
            my $linked = try {
                if $dst.e && $dst.l { $dst.unlink }
                $dst.symlink($src.absolute);
                $dst.l
            };
            if $linked && $dst.l {
                say "==> bin/{$base} → 软链 → {$rel}";
            }
            else {
                try $dst.unlink if $dst.e && $dst.l;
                $src.copy($dst);
                try $dst.chmod(0o755) if $dst.e;   # Windows 上 chmod 是 noop
                say "==> bin/{$base} ← 复制";
            }
        }

        # zef 同款：把 wrapper 也放进 rakudo 的 site/bin（它在用户 PATH 上）。
        # 默认关（$.promote-bin=False），只有 CLI 安装显式开启。
        # 失败（目录只读）就静默 —— target/bin 那份 + `raku-pm env` 提示是兜底。
        self.promote-to-site-bin($dst) if $!promote-bin;
        # Windows cmd/PowerShell 不执行无后缀 bash 脚本，额外生成 .bat 也 promote
        my $bat = $bin-dir.add($base ~ '.bat');
        self.promote-to-site-bin($bat) if $!promote-bin && $bat.e;
        # P6：事务开着就记下本次新建的 bin，回滚时一并删掉
        if $!tx-depth {
            @!tx-bins.push($dst.absolute);
            @!tx-bins.push($bat.absolute)      if $bat.e;
            my $ps1 = $bin-dir.add($base ~ '.ps1');
            @!tx-bins.push($ps1.absolute)      if $ps1.e;
        }
    }
}

# zef 同款：把 target/bin 下的 wrapper 再复制一份到 rakudo 的 site/bin。
# 返回是否成功（成功 = 用户可以直接敲命令名）。
# :$site-bin 可注入（测试传假目录）；生产路径不传，自动从仓库链找 site/bin。
method promote-to-site-bin(IO::Path $wrapper, IO::Path :$site-bin? --> Bool) {
    my $site-bin-dir = $site-bin // self.site-bin-dir;
    return False unless $site-bin-dir.defined && $site-bin-dir.Str.chars;

    my $ok = try {
        $site-bin-dir.mkdir;
        my $dst = $site-bin-dir.add($wrapper.IO.basename);
        $wrapper.copy($dst);
        try $dst.chmod(0o755) if $dst.e;
        True
    } // False;

    if $ok {
        say "==> bin/{$wrapper.IO.basename} 已放入 {$site-bin-dir.absolute}";
        say "    （zef 同款：site/bin 在你的 PATH 上，现在就可以直接敲 `{$wrapper.IO.basename}`）";
    }
    else {
        say "    （未能写入 {$site-bin-dir.absolute}，可能是权限不足。";
        say "      把 {$wrapper.IO.parent.absolute} 加进 PATH 即可用 `raku-pm env` 查看）";
    }
    $ok
}

# 自装 RakuPM 时写到 target/bin/ 的 wrapper（bash + Windows 下 .bat）。
# 设计目标：「wrapper 在 PATH 哪里都能跑」，不依赖：
#   · 软链是否 resolve（Raku 各版本行为不一致；软链断了直接挂）
#   · $*PROGRAM.parent(2) 能否找到 lib/（复制品场景失）
#   · 外部 RAKULIB（用户很少主动设）
# 而是：
#   · wrapper 内 hardcode target 绝对路径（target 一般是 ~/.raku-pm，固定）
#   · 启动时挑 store/RakuPM 里最新版本
#   · 自动 export RAKULIB=inst#<target>/site
#   · exec raku <store/.../bin/raku-pm.raku>
# 这样放在 target/bin/，PATH 里排第一就能用；旧 zef wrapper 不再混淆。
# :$version 传入本次装的版本 —— Windows 的 .bat 直接写死这条路径
#（cmd 没有 bash/没有 semver sort，做不到运行时挑最新；升级重装会重写 .bat）。
#
# RAKUPM_RAKU fallback：bash 子进程在某些场景（zef install 流程、WSL Git Bash
# 隔离）PATH 里可能找不到 raku —— 实测 exit 127。直接用 $*EXECUTABLE.absolute
# 作为 fallback（这是启动本次 installer 的 raku 自己的绝对路径，绝对有效），
# 不调 which（which 在跨平台/断链时不可靠，是 0.18.0~0.19.0 一连串 bug 的根源）。
method write-self-wrapper(IO::Path $dst, Str :$version = '' --> Nil) {
    self!write-bash-wrapper($dst, :$version);
    if $*DISTRO.is-win {
        # site-abs / entry-abs / target-abs / raku-abs 各自重算（带连字符的 named
        # 参数得写全：site-abs => $site-abs，不能用 :$site-abs 简写 —— 编译器不会
        # 报错但接收端拿到 undef；这一行就当文档留下）。
        my $target-abs = $!target.absolute;
        my $raku-abs   = $*EXECUTABLE.absolute;
        my $site-abs   = $!target.add('site').absolute;
        my $entry-abs  = $!target.add('store', 'RakuPM', $version, 'bin', 'raku-pm.raku').absolute;
        self!write-win-wrappers($dst, :$version,
            :$target-abs, :$raku-abs,
            site-abs => $site-abs, entry-abs => $entry-abs);
    }
}
method !write-bash-wrapper(IO::Path $dst, Str :$version --> Nil) {
    my $target-abs = $!target.absolute;
    my $raku-abs   = $*EXECUTABLE.absolute;
    # 所有路径都用 IO::Path.add 拼，分隔符交给 Raku 按平台处理，不手写 \ 或 /。
    my $store-abs = $!target.add('store', 'RakuPM').absolute;
    my $site-abs  = $!target.add('site').absolute;
    # .bat 的版本是生成时已知的，直接算出完整入口绝对路径（cmd 用反斜杠）。
    my $entry-abs = $!target.add('store', 'RakuPM', $version, 'bin', 'raku-pm.raku').absolute;

    my $body = "#!/usr/bin/env bash\n" ~
        "# raku-pm 自包含 wrapper —— 不管软链还是复制都能跑\n" ~
        "# 自动从 store 里挑最新版的 raku-pm，设好 RAKULIB 后 exec。\n" ~
        "# target 写死在下面：用户的 RAKUPM_TARGET 一般是 ~/.raku-pm，固定。\n" ~
        "TARGET='{$target-abs}'\n" ~
        "STORE='{$store-abs}'\n" ~
        "# 安装时的 raku 绝对路径作为 fallback（PATH 找不到时用这个）。\n" ~
        "RAKUPM_RAKU='{$raku-abs}'\n" ~
        "export RAKULIB=\"inst#{$site-abs}\"\n" ~
        "# 找 store 里 RakuPM 的最新版本（版本目录名是运行时才挑得出的，\n" ~
        "# 所以只有这一小段在 bash 里拼）。\n" ~
        "# GNU sort 支持 -V（semver）；macOS 自带的 BSD sort 没有 -V，报错且无输出\n" ~
        "# → 出错时退回字典序（store 里的版本目录足够近似，升级重装会重写 wrapper）\n" ~
        "LATEST=\$(ls -1 \"\$STORE\" 2>/dev/null | sort -V 2>/dev/null | tail -1)\n" ~
        "if [ -z \"\$LATEST\" ]; then\n" ~
        "    LATEST=\$(ls -1 \"\$STORE\" 2>/dev/null | sort | tail -1)\n" ~
        "    fi\n" ~
        "if [ -z \"\$LATEST\" ]; then\n" ~
        "    echo \"raku-pm wrapper: \$STORE 里没找到 RakuPM\" >&2\n" ~
        "    echo \"试试：rm -rf \$TARGET && 重新跑 zef install .\" >&2\n" ~
        "    exit 1\n" ~
        "    fi\n" ~
        "SRC=\"\$STORE/\$LATEST/bin/raku-pm.raku\"\n" ~
        "if [ ! -f \"\$SRC\" ]; then\n" ~
        "    echo \"raku-pm wrapper: \$SRC 不存在\" >&2\n" ~
        "    exit 1\n" ~
        "    fi\n" ~
        "# PATH 里有 raku 就用 PATH 里的（自动跟系统更新走），否则用安装时的绝对路径。\n" ~
        "if command -v raku >/dev/null 2>&1; then\n" ~
        "    exec raku \"\$SRC\" \"\$@\"\n" ~
        "else\n" ~
        "    exec \"\$RAKUPM_RAKU\" \"\$SRC\" \"\$@\"\n" ~
        "    fi\n";

    # 覆盖旧 wrapper
    try $dst.unlink if $dst.e;
    $dst.spurt($body);
    try $dst.chmod(0o755) if $dst.e;
    say "==> bin/{$dst.IO.basename} ← 自包含 bash wrapper（target={$target-abs}）";
}
# Windows 上生成 .bat（cmd 入口）与 .ps1（PowerShell 入口，优先被解析）。
#
# .bat：raku "...raku-pm.raku" %* —— cmd 会二次解析 %*，< > & | 都会被当
#       重定向符，加引号也救不回来（引号在 CRT 阶段就剥掉）。
# .ps1：& raku "...raku-pm.raku" @args —— PowerShell 直接 spawn raku 进程，
#       按 Windows CRT 规则给参数加引号，< > & | 全程安全。前提是用户先
#       把 .PS1 加进 PATHEXT（PowerShell 默认 PATHEXT 不含 .PS1）。
# 写两个并存：cmd 用户用 .bat（并接受 < > 撞墙的现实），PowerShell 用户
# 把 PATHEXT 加上 .PS1 后就会优先选 .ps1。
method !write-win-wrappers(IO::Path $dst, Str :$version, :$target-abs, :$raku-abs, :$site-abs, :$entry-abs --> Nil) {
    my $bat = $dst.IO.parent.add($dst.IO.basename ~ '.bat');
    my $bat-body = "@echo off\r\n" ~
        "rem raku-pm wrapper (Windows cmd/PowerShell)\r\n" ~
        "rem Generated by raku-pm self-install. Pointing to store version {$version}.\r\n" ~
        "set \"RAKULIB=inst#{$site-abs}\"\r\n" ~
        "set \"RAKUPM_RAKU={$raku-abs}\"\r\n" ~
        "rem 先直接调 raku —— cmd 会按 PATHEXT + PATH 顺序自己找；\r\n" ~
        "rem 不要在前面探测（where 不认 Git Bash 风格的 POSIX 路径 /c/...，\r\n" ~
        "rem 会误判\"找不到\"，然后 cmd 直接 exit，不触发下面的 fallback）。\r\n" ~
        "raku \"{$entry-abs}\" %*\r\n" ~
        "if errorlevel 1 (\r\n" ~
        "    \"%RAKUPM_RAKU%\" \"{$entry-abs}\" %*\r\n" ~
        "    )\r\n";
    $bat.spurt($bat-body);
    say "==> bin/{$bat.IO.basename} ← Windows .bat wrapper（version={$version}）";

    # 再多写一个 raku-pm.ps1 —— cmd 的 .bat 对带 < > & | % 的参数
    # 会二次解析（即使用户加了引号也救不回来），PowerShell 用户走
    # .ps1 入口可绕开 cmd：& raku ... 是 PowerShell 直接 spawn raku
    # 进程，会按 Windows CRT 规则给参数加引号，< > & | 全程安全。
    # PowerShell 默认 PATHEXT 是 .COM;.EXE;.BAT;.CMD... 不含 .PS1，
    # 所以 .ps1 要被命令解析找到，必须先在 PATHEXT 里加 .PS1（最常用：
    # `[Environment]::SetEnvironmentVariable('PATHEXT',$env:PATHEXT+';.PS1','User')`，
    # 重开终端生效）。一旦加上，PowerShell 就会优先选 .PS1 而不是 .BAT。
    my $ps1 = $dst.IO.parent.add($dst.IO.basename ~ '.ps1');
    # 写 ps1 用 LF-only（不要 \r\n）—— Raku 字面量里裸 \r 在某些组合下
    # 会被词法器搞糊涂（试过 "{\r\n}" 直接 Confused）。PowerShell 不挑
    # 换行符，LF 一样跑。下面用 "\n" 拼，最后 spurt 时再变 CRLF。
    # 同样原因：{ 和 } 都要用 \{ \} 转义，否则 Raku 词法器以为在做字符串插值。
    my $ps1-lf = "# raku-pm wrapper (PowerShell, 优先于 .bat 解析)\n" ~
        "# Generated by raku-pm self-install. Pointing to store version {$version}.\n" ~
        "# 跟 .bat 同样的入口/RAKULIB，但用 & raku ... 直接 spawn，不经 cmd，\n" ~
        "# 所以 < > & | % 都不会被 cmd 当重定向符二次解析。\n" ~
        "\$env:RAKULIB = 'inst#{$site-abs}'\n" ~
        "\$env:RAKUPM_RAKU = '{$raku-abs}'\n" ~
        "# 先用 PATH 里的 raku，找不到再 fallback 到 RAKUPM_RAKU\n" ~
        "try \{" ~ "\n" ~
        "    & raku '{$entry-abs}' @args\n" ~
        "    exit \$LASTEXITCODE\n" ~
        "\} catch [System.ComponentModel.Win32Exception] \{" ~ "\n" ~
        "    # raku 不在 PATH 上时 & 抛 Win32Exception；用安装时的绝对路径再来一次\n" ~
        "    & '{$raku-abs}' '{$entry-abs}' @args\n" ~
        "    exit \$LASTEXITCODE\n" ~
        "\}\n";
    $ps1.spurt($ps1-lf.subst("\n", "\r\n", :g));   # PowerShell 也能跑 LF，CRLF 仅为对齐 .bat
    say "==> bin/{$ps1.IO.basename} ← Windows PowerShell .ps1 wrapper（version={$version}）";
}

# 把仓库链上发现、但账本缺失的发行版补记进账本（自愈）。
# 历史版本写入格式差异、安装中断等都可能造成「site 里有、账本没有」——
# 不补记的话 installed 看不到、依赖判定也少一份依据。
method record-entry(RakuPM::Distribution $dist --> Nil) {
    self!record($dist)
}

# 卸载：从 CUR::Installation 摘掉，并更新账本
# :$version 为空（默认）→ 该发行版的所有版本都摘掉；
# 指定版本 → 只摘那一个版本，其余保留（多版本共存下这是常见需求：
#           只想清掉某个出问题的版本，而不是把整个包连根拔起）。
method uninstall(Str $name, Str :$version = '' --> Nil) {
    my $ver = $version.trim;

    # CUR 侧
    for self!repo.installed.grep({ (.meta<name> // '') eq $name }) -> $d {
        # 版本比较走 semver（E 修复）：用户写 `:ver<1.0>` 应匹配已装的 1.0.0，
        # 字符串 ne 会漏掉（"1.0" ne "1.0.0" → 整包被卸载）。
        next if $ver.chars
            && RakuPM::Version.from-string($d.meta<version> // '')
               .cmp(RakuPM::Version.from-string($ver)) != Same;
        self!repo.uninstall($d);
    }

    # 账本侧
    my $installed = $!target.add('installed.json');
    return unless $installed.e;
    my $j = try from-json($installed.slurp);
    ($j ~~ Failure || ! $j.defined) and die "安装账本 {$installed} 解析失败（可能已损坏）：{$!.message}";
    my @list = $j.List;

    my @remaining;
    for @list -> %e {
        if %e<name> ne $name {
            @remaining.push(%e);            # 别的包：原样保留
            next;
        }
        next unless $ver.chars;             # 目标包 + 整包卸载 → 这条直接丢弃
        # 目标包 + 按版本卸载 → 只去掉那一个版本；全没了就整条移除
        my @vs = (|@(%e<versions> // []), (%e<version> // ''))
                   # 版本比较走 semver（E 修复）：去掉的是与 $ver 语义相等的那个版本，
                   # 不是字符串不相等的那一堆。
                   .grep({ .chars && RakuPM::Version.from-string($_)
                                     .cmp(RakuPM::Version.from-string($ver)) != Same })
                   .unique
                   # 按 semver 排，别用字符串字典序（0.9.2 与 0.13.0 的坑）
                   .sort({ RakuPM::Version.from-string($^a).cmp(RakuPM::Version.from-string($^b)) });
        if @vs.elems {
            my %kept = %e;
            %kept<versions> = @vs.List;
            %kept<version>  = @vs[*-1];     # 激活版本回落到剩余里最高的
            @remaining.push(%kept);
        }
    }

    $installed.spurt(to-json(@remaining, :sorted-keys));
}

# 列出已安装（每包一条，含版本与指纹）
method list-installed(--> List) {
    my $installed = $!target.add('installed.json');
    return () unless $installed.e;
    my $j = try from-json($installed.slurp);
    ($j ~~ Failure || ! $j.defined) and die "安装账本 {$installed} 解析失败（可能已损坏）：{$!.message}";
    $j.List
}

# ============ 反向依赖 / 依赖回收 ============
#
# 依赖声明写的是【模块名】（"depends": { "Foo::Bar" => "1.0" }），而账本记的是
# 【发行版名】。两者必须靠 provides 打通：
#   A 的 depends 里有模块 M → 找哪个已装发行版 provides 了 M → 得到「A 依赖 B」。
# 反向依赖就是这张图的反向边。

# 某个已装版本的运行时依赖（模块名 => 约束串）
method !depends-of(Str $name, Str $version --> Hash) {
    # 优先用 store 里的 META6.json（完整，与安装时一致）
    if $!store.has($name, $version) {
        my $mf = $!store.path-for($name, $version).add('META6.json');
        if $mf.e {
            my $d = try RakuPM::Distribution.from-meta-file($mf);
            return $d.defined ?? $d.depends !! {};
        }
    }
    # 退回 CUR 里的发行版元数据（store 被 clean 掉时）
    for self!repo.installed -> $dist {
        next unless ($dist.meta<name> // '')    eq $name
                 && ($dist.meta<version> // '') eq $version;
        return RakuPM::Distribution.normalize-dependencies($dist.meta<depends> // {});
    }
    {}
}

# 哪些已装发行版提供了某个模块（用账本里记的 provides）
method !dists-providing(Str $module, @installed --> List) {
    @installed.grep({ $module (elem) @(.<provides> // []) })
              .map({ .<name> }).unique.List
}

# 该发行版当前激活（最高）版本 —— 用它来读依赖
method !active-version-of(%e --> Str) {
    my @v = self!versions-of(%e);
    @v ?? @v[*-1] !! (%e<version> // '')
}

# 【反向依赖】哪些已装的包依赖了 $name。
# 返回 [{ name, version, module, constraint }, ...]；module 是它依赖的那个模块名
#（可能与发行版名不同 —— 一个 dist 可以提供很多模块）。
method reverse-dependencies(Str $name, Str :$version = '' --> List) {
    my @installed = self.list-installed;
    my @out;
    my %seen;
    for @installed -> %e {
        my $dn = %e<name> // next;
        next if $dn eq $name;                    # 自己不算（自依赖会被误判成环）
        my %dep = self!depends-of($dn, self!active-version-of(%e));
        for %dep.kv -> $module, $constraint {
            for self!dists-providing($module, @installed) -> $provider {
                next unless $provider eq $name;
                my $key = "$dn\0$module";
                next if %seen{$key};
                %seen{$key} = True;
                @out.push(%( name       => $dn,
                             version    => self!active-version-of(%e),
                             module     => $module,
                             constraint => $constraint ));
            }
        }
    }
    @out.List
}

# 【可回收的孤儿】当初是作为依赖装进来、且现在已经没有任何已装包依赖它的那些。
#
# 只回收 reason='dependency' 的。用户点名装过的（explicit）永远不动 —— 就算暂时
# 没人依赖它，那也是用户自己要的（命令行工具、想留着的库）。这正是 apt 的
# auto/manual 标记的用意：没有这个区分，「自动回收」就变成「乱删」。
method orphaned-dependencies(--> List) {
    my @installed = self.list-installed;
    my %depended;                                # 被别人依赖的发行版集合
    for @installed -> %e {
        my $dn = %e<name> // next;
        my %dep = self!depends-of($dn, self!active-version-of(%e));
        for %dep.keys -> $module {
            for self!dists-providing($module, @installed) -> $p {
                %depended{$p} = True unless $p eq $dn;   # 自依赖不算「被依赖」
            }
        }
    }
    @installed.grep({
        my $n = .<name> // '';
        $n.chars
            && !%depended{$n}
            && ((.<reason> // 'explicit') eq 'dependency')
    }).List
}

# 查某个包当前激活的版本（装过多个版本时取最高的那个）
method installed-version(Str $name --> Str) {
    my @v = self.installed-versions($name);
    @v ?? @v[*-1] !! Str
}

# 记录 / 读取某次安装对应的 git 提交号。
#
# self-upgrade 的「版本相同但内容不同」检测靠它：git 仓库的 HEAD 提交号与
# 安装时不一致，说明上游被强推或改写了历史 —— 即便 META6 版本号没变，
# 内容也已经不是当初装的那份，该重装。版本号是唯一可靠的「内容指纹」来源时
# （git 装的包没有 tar 包校验和），提交号就是最便宜且足够强的替代品。
#
# 按版本分别记录（一条账本条目可有多个版本，各自来自不同提交）。
method set-git-sha(Str $name, Str $version, Str $sha --> Nil) {
    my $installed = $!target.add('installed.json');
    return unless $installed.e;
    my $j = try from-json($installed.slurp);
    ($j ~~ Failure || ! $j.defined) and die "安装账本 {$installed} 解析失败（可能已损坏）：{$!.message}";
    my @list = $j.List;
    my $idx = @list.first({ $_<name> eq $name }, :k);
    return unless $idx.defined;
    my %shas = @list[$idx]<git-shas> ?? %(@list[$idx]<git-shas>) !! %();
    %shas{$version} = $sha;
    @list[$idx]<git-shas> = %shas;
    $installed.spurt(to-json(@list, :sorted-keys));
}

# 读某版本安装时记录的提交号；没记录过（老版本装的）返回空串。
method recorded-git-sha(Str $name, Str $version --> Str) {
    my $r = self.list-installed.first({ $_<name> eq $name });
    return '' unless $r.defined;
    return '' unless $r<git-shas>;
    (%($r<git-shas>){$version} // '')
}

# 查某包已安装的【全部】版本（升序）。多版本共存后这才是真相，
# installed-version 只是它的「取最高」视图。
#
# 排序用 RakuPM::Version.cmp 而不是字符串字典序——字典序里
# "0.13.0" < "0.9.2"（因为 '1' < '9'），会误把 0.9.2 当成最高版本。
# 用户的实测案例：装 0.9.2 与 0.13.0 之后，installed 显示星号在 0.9.2
# 上，明明最后装的是 0.13.0。
method installed-versions(Str $name --> List) {
    my $r = self.list-installed.first({ $_<name> eq $name });
    return () unless $r.defined;
    # 兼容老账本：早期只记单个 version 字段
    my @v = |@($r<versions> // []), ($r<version> // '');
    # 注意：semver 比较才是对的，"0.13.0" > "0.9.2"，不是字典序
    RakuPM::Version.new.sort-versions(@v)
}

# ============ 内部实现 ============

# 惰性创建 CUR::Installation（它是内置类型，不需要 use）
method !repo {
    return $!cur if $!cur.defined;
    my $prefix = self.repo-prefix;
    $prefix.mkdir;
    $!cur = CompUnit::Repository::Installation.new(prefix => $prefix.absolute);
}

# 记录安装信息。同一包的多版本合并成一条：version 记最新，
# versions 数组记全部——多版本共存后单看 version 是不够的。
method !record(RakuPM::Distribution $dist, Str :$source = '', Str :$reason = '' --> Nil) {
    my $installed = $!target.add('installed.json');
    my $j = $installed.e ?? (try from-json($installed.slurp)) !! ();
    ($j ~~ Failure || ! $j.defined) and die "安装账本 {$installed} 解析失败（可能已损坏）：{$!.message}";
    my @list = $j.List;

    my $idx = @list.first({ $_<name> eq $dist.name }, :k);
    my %entry = $idx.defined ?? @list[$idx] !! %();

    %entry<name>         = $dist.name;
    %entry<version>      = $dist.version;
    %entry<auth>         = $dist.auth;
    %entry<provides>     = $dist.provides.List;
    # 补记的包可能不在 store 里（古早条目），digest 取不到就留空
    %entry<digest> = (try { $!store.digest-of($dist.name, $dist.version) }) // '';
    %entry<installed-at> = DateTime.now.Str;
    %entry<source> = $source if $source.chars;

    # reason：为什么装这个包 —— 'explicit'（用户点名要的）/'dependency'
    #（作为依赖被拉进来的）。卸载时的依赖回收【只回收】'dependency' 且已经没人
    # 再依赖它的那些，绝不碰 'explicit'。老账本没有这个字段时按 explicit 处理：
    # 宁可不回收，也不能把用户自己装的东西悄悄删掉。
    if $reason.chars {
        my $cur = %entry<reason>;
        # 只有「已明确标记为 explicit」时，才不被一次依赖安装降级成 dependency
        %entry<reason> = ($cur.defined && $cur eq 'explicit' && $reason ne 'explicit')
            ?? 'explicit' !! $reason;
    }

    my @vs = |@(%entry<versions> // []), $dist.version;
    # 同样按 semver 升序存（与 installed-versions 同规则）。虽然读取时会重新
    # 按 semver 排序，但让盘上的顺序也正确，免得以后有人直接取 [*-1] 踩坑。
    %entry<versions> = RakuPM::Version.new.sort-versions(@vs);

    $idx.defined ?? (@list[$idx] = %entry) !! @list.push(%entry);

    $installed.spurt(to-json(@list, :sorted-keys));
}
