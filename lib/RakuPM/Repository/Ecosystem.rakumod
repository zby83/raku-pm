# RakuPM::Repository::Ecosystem — 远程 JSON 生态仓库（真实可用）
#
# 仿 zef 的 Ecosystem：向一个生态索引（默认 https://360.zef.pm）发 HTTP 请求，
# 索引本身是一个 JSON 数组，每条是一个发行版记录：
#
#   { "name":"File::Temp", "version":"0.0.12", "auth":"zef:...",
#     "provides":{"File::Temp":"lib/File/Temp.rakumod"},
#     "depends":{ "runtime": { "requires": [ "File::Directory::Tree:ver<0.2+>:auth<...>" ] } },
#     "path":"F/IL/FILE_TEMP/9e97....tar.gz" }
#
# 我们把索引缓存到本地（cache-root/index-<host>.json），作为可查询的「仓库」。
# 安装某版本时，按 path 拼出 tar 包 URL，下载并解压到 cache-root/dist/<name>/<ver>/，
# 返回含 META6.json + lib/ 的源码目录。

use RakuPM::Distribution;
use RakuPM::Repository;
use JSON::Fast;
use HTTP::Tiny;

unit class RakuPM::Repository::Ecosystem does RakuPM::Repository;

has Str      $.name       = '';                   # 人类可读名（zef / rea / cpan…）
has Str      $.index-url  is required;            # 如 https://360.zef.pm
has Str      $.base-url   = self!derive-base($!index-url);
has IO::Path $.cache-root is required;            # 索引 + tar 包 + 解压目录
has Bool     $.refresh    = False;                # 强制重新拉取索引

has @!rows;                                       # 缓存的索引数组
has Bool $!loaded;

submethod BUILD(:$!index-url!, :$!cache-root!, :$!name = '', :$!refresh = False,
                :$!base-url = self!derive-base($!index-url)) {
    $!base-url = $!base-url || self!derive-base($!index-url);
    $!name     = $!name || self!derive-name($!index-url);
}

# 由 URL 推出一个名字（仅在本模块被直接 new、没传 name 时用）
method !derive-name(Str $u --> Str) {
    my $s = $u.subst('https://', '').subst('http://', '');
    my @seg = $s.split('/').grep(*.chars);
    if @seg.elems >= 2 {
        my $file = @seg.tail.subst(/\.json$/, '');
        return $file.lc if $file.chars && $file.lc ne 'meta';
    }
    my $host = @seg[0] // $s;
    my @lab = $host.split('.');
    # 纯数字开头的主机（360.zef.pm）取后一段更可读 → zef
    return @lab[1].lc if @lab.elems >= 3 && @lab[0] ~~ /^ \d+ $/;
    # 一般主机取二级域名（example.com → example）
    return @lab[*-2].lc if @lab.elems >= 2;
    $host.lc
}

# 由索引 URL 推出 tar 包的基础地址：取 scheme://host（去掉路径部分）。
# 例如 https://360.zef.pm      -> https://360.zef.pm
#      https://a.b/x.json      -> https://a.b
method !derive-base(Str $u --> Str) {
    if $u ~~ /^ ( 'https://' | 'http://' ) ( <-[/]>+ ) / {
        return $0 ~ $1;
    }
    $u
}

# 索引缓存文件：用 name + URL 的安全化后缀命名。
# 不能只按 host 命名——rea 和 cpan 两个索引都挂在 raw.githubusercontent.com 上，
# 按 host 命名会让它们互相覆盖缓存。
method !index-cache-file(--> IO::Path) {
    my $tag = $!name ~ '-' ~ $!index-url;
    $tag = $tag.comb.map({ $_ ~~ /<[A..Za..z0..9._-]>/ ?? $_ !! '_' }).join('');
    $tag = $tag.substr(0, 80) if $tag.chars > 80;
    $!cache-root.add("index-{$tag}.json")
}

# 拉取并缓存索引（仅在未加载时执行一次）
method refresh(--> Nil) {
    return if $!loaded;
    my $cache = self!index-cache-file;
    if !$!refresh && $cache.e {
        @!rows = from-json($cache.slurp);
        $!loaded = True;
        return;
    }
    say "==> 拉取生态索引 [{$!name}]：{$!index-url}";
    my $text = self!http-get-text($!index-url);
    @!rows = from-json($text);
    $!loaded = True;
    $!cache-root.mkdir;
    self!atomic-spurt($cache, $text);
}

# 原子写：先写同目录的临时文件，再 rename 覆盖目标。
#
# 直接 `$cache.spurt($text)` 在并发下会出事：索引有 10MB 上下，两个 raku-pm
# 同时刷新（比如一个在 search、一个在 install）就会把两份内容交错写进同一个
# 文件，留下的半份 JSON 下次 from-json 必然报错，而且受害者是**下一次**命令，
# 现场已经没了，极难排查。rename 在同一分区上是原子的，读者只会看到旧文件或
# 新文件，不会看到写了一半的。
#
# 临时文件名带 PID：并发两个进程各自写自己的临时文件，不会互相截断。
method !atomic-spurt(IO::Path $path, Str $text --> Nil) {
    my $tmp = $path.parent.add($path.basename ~ ".tmp-{$*PID}");
    $tmp.spurt($text);
    unless try { $tmp.rename($path) } {
        # rename 失败（跨分区 / 权限 / Windows 上目标被占用）时退回普通写：
        # 仍有并发风险，但总比把索引丢了强
        try { $tmp.unlink }
        $path.spurt($text);
    }
}

method !rows(--> List) {
    self.refresh unless $!loaded;
    @!rows
}

method id(--> Str) { "eco:{$!name}:{$!index-url}" }

# provides 可能是 Hash（模块=>路径）或数组（模块名列表），统一取模块名列表
method !norm-provides($p --> List) {
    return () unless $p.defined;
    return $p.keys.List if $p ~~ Hash;
    return @$p.List    if $p ~~ Positional;
    ()
}

# 与 provides 同构（META6 里可以是数组也可以是 Hash），但语义不同：
# 缺失时返回空清单，而**缺失正是 Data::Generators 那次崩溃的根源**——
# 见 fetch-distribution 里的注释。
method !norm-resources($r --> List) {
    return () unless $r.defined;
    return $r.keys.List if $r ~~ Hash;
    return @$r.List    if $r ~~ Positional;
    ()
}

# 注意：找不到时返回【空 Hash】而不是 Nil / Hash 类型对象。
# 调用方写的是 `my %row = self!row-for(...)`：
#   - 返回 Hash 类型对象或 Nil（会被 `-->` 约束强制成 Hash 类型对象）时，
#     赋值语句本身就抛 "Odd number of elements found where hash initializer expected"，
#     后面的 `unless %row` 判空根本执行不到；
#   - 返回 {} 则是安全的空 Hash，布尔上下文中为 False。
method !row-for(Str $name, Str $version --> Hash) {
    for self!rows -> %row {
        return %row if %row<name> eq $name && %row<version> eq $version;
    }
    {}
}

method find-providers(Str $module --> List) {
    my @names;
    for self!rows -> %row {
        # 依赖名既按 provides 匹配，也按【发行版名】匹配 —— 生态里存在
        # 「按发行版名声明依赖」的写法（如 App::Mi6 依赖 fez:ver<38+>，
        # 而 fez 发行版的 provides 里只有大写的 Fez，没有 fez 这个模块）。
        @names.push(%row<name>)
            if $module (elem) self!norm-provides(%row<provides>)
            || %row<name> eq $module;
    }
    @names.unique.List
}

method all-distributions(--> List) {
    self!rows.map(*<name>).unique.List
}

method available-versions(Str $name --> List) {
    self!rows.grep(*<name> eq $name).map(*<version>).unique.List
}

# 直接扫索引行即可，不必（像角色兜底那样）把每个版本都物化一遍
method versions-providing(Str $module, Str $dist-name --> List) {
    self!rows.grep({
        .<name> eq $dist-name
            && ($module (elem) self!norm-provides(.<provides>) || .<name> eq $module)
    }).map(*<version>).unique.List
}

method fetch-distribution(Str $name, Str $version --> RakuPM::Distribution) {
    my %row = self!row-for($name, $version);
    die "生态 {self.id} 中找不到 $name 版本 $version" unless %row;
    my ($dep-hash, $native-libs, $external-deps, $git-deps) =
        RakuPM::Distribution.normalize-dependencies-and-native-libs(%row<depends> // {});
    RakuPM::Distribution.new:
        :name(%row<name>),
        :version(%row<version>),
        :auth(self!auth-of(%row)),
        :description(%row<description> // ''),
        :provides(self!norm-provides(%row<provides>)),
        :depends($dep-hash),
        :native-libs($native-libs),
        :external-deps($external-deps),
        :git-deps($git-deps),
        # resources 不能省：它决定入库时 store 的 META6.json 能不能声明资源。
        # 少了它，CUR::Installation 就不知道这个包带了资源，%?RESOURCES<key>
        # 取不到 → 资源对象回退成 resources 目录 → 模块一 .open 就崩。
        # 实测 Data::Generators 0.1.11：索引里明明有
        # resources=["dfEnglishWords.csv","dfPetNameCounts.csv"]，
        # 就因为这一步没传，raku-pm 装必崩而 zef 装正常。
        :resources(self!norm-resources(%row<resources>)),
        # builder / build-depends 同样不能省（与 resources 同类的「字段漏传」）：
        # 索引里 GDBM 写着 "builder": "Distribution::Builder::MakeFromJSON"，
        # 少了它 → needs-build 为假 → 构建阶段被整个跳过 → native 库
        # (resources/libraries/libgdbmhelper.so) 根本没被编出来 → 测试期
        # %?RESOURCES<libraries/gdbmhelper> 回退成 resources 目录，NativeCall
        # 去找 <CUR>/libresources.so 而崩。360.zef.pm 索引里【120 个】包声明了
        # builder，全都受影响，不只是 GDBM。
        :builder(%row<builder> // ''),
        :build-depends(RakuPM::Distribution.build-depends-from(%row)),
        # test-depends 同样不能省（与 build-depends / resources / builder 同类的
        # 「字段漏传」）：索引里有些包把测试用的包（如 Test::META）写在 test-depends，
        # 少了它 → 跑测试前不会去装 → 测试用例里 `use Test::META` 找不到而失败。
        :test-depends(RakuPM::Distribution.test-depends-from(%row));
}

# 有些索引（比如 REA）顶层没有 auth 字段，而是把身份写在 dist 串里：
#   "dist": "ADT:ver<0.5>:auth<github:timo>"
# 这里按「顶层 auth 优先，dist 串兜底」的顺序取，取不到才给 unknown。
method !auth-of(%row --> Str) {
    my $a = %row<auth>;
    return $a if $a.defined && $a.chars;

    my $d = %row<dist> // '';
    my $i = $d.index(':auth<');
    return 'unknown' unless $i.defined;
    my $s = $i + 6;                       # ':auth<' 的长度
    my $e = $d.index('>', $s);
    return 'unknown' unless $e.defined;
    $d.substr($s, $e - $s)
}

# search 子命令用：返回匹配关键词的发行版精简记录
method search-rows(Str $q --> List) {
    my $lc = $q.lc;
    self!rows.grep({
        .<name>.lc.contains($lc) || (.<description> // '').lc.contains($lc)
    }).map({
        %( name => .<name>, version => .<version>,
           auth => self!auth-of($_), description => .<description> // '',
           repo => $!name )
    }).List
}

# 下载 tar 包并解压，返回含 META6.json / lib 的源码目录。
# 已存在则直接复用（缓存命中，不重复下载）。
method source-dir-for(Str $name, Str $version --> IO::Path) {
    my %row = self!row-for($name, $version);
    # 该发行版不在本生态里：返回未定义的 IO::Path，让 Client 落到下一个仓库
    # （例如本地 repo/），而不是在这里直接 die。
    return IO::Path unless %row;

    my $safe = $name.subst('::', '-', :g);
    # 缓存目录按【仓库名】隔离：同一个发行版+版本可能同时存在于多个索引
    # （zef 和 rea 里都有 File::Temp 0.0.12），不隔离会互相命中对方的解压结果。
    my $dist-dir = $!cache-root.add('dist').add($!name).add($safe);
    my $dest = $dist-dir.add($version);

    my $cached = self!find-source($dest);
    return $cached if $cached.defined;

    # tar 包地址有两种写法，取决于索引：
    #   · source-url：完整绝对 URL（REA 存档、cpan1.json 用这种）
    #   · path      ：相对路径，需与索引同主机拼接（360.zef.pm 用这种）
    my $url = self!tarball-url(%row);
    # 这个仓库拿不到 tarball 地址（索引条目缺 source-url / path）→ 优雅返回
    # 未定义，让 Client 落到下一个仓库；契约与 !row-for 未命中时一致。
    return IO::Path unless $url.chars;
    my $tarball = $dist-dir.add("$version.tar.gz");

    say "==> 下载源码包 [{$!name}]：$url";
    $tarball.parent.mkdir;
    self!http-download($url, $tarball);

    $dest.mkdir;
    # 注意：Windows 上 GNU tar 会把参数里 `C:/...` 的 `C:` 当成远程主机
    # （host:file 语法同时作用于 -C 与目标文件），导致 "Cannot connect to C:"。
    # 规避办法：切到目标目录 $dest，以【相对文件名】../<ver>.tar.gz 调用 tar，
    # 把内容解压进 $dest（tar 包顶层目录会变成 $dest 的子目录，便于后续定位 lib/）。
    my $rel = $tarball.relative($dest).Str.subst('\\', '/', :g);
    my $proc = run(self!tar-exe, '-xzf', $rel, :cwd($dest.Str), :out, :err);
    unless $proc.exitcode == 0 {
        die "解压失败：$url\n" ~ ($proc.err.slurp(:close) // '');
    }

    my $src = self!find-source($dest) // $dest;
    die "解压后未在 $dest 找到 META6.json / lib" unless $src.defined;
    $src
}

# 拼出 tar 包 URL：优先用索引里写死的 source-url，否则把相对 path 拼到索引所在主机上
method !tarball-url(%row --> Str) {
    my $u = %row<source-url>;
    return $u if $u.defined && $u.chars && ($u.starts-with('http://') || $u.starts-with('https://'));

    # 缺 source-url / path：这个条目提供不了 tarball。典型例子是 REA 里的
    # Rakudo 条目（编译器本身，没有可下载的包）。返回空串让调用方优雅降级 ——
    # 一条索引数据不全不该让整个安装崩掉（以前这里直接 die）。
    my $path = %row<path>;
    return '' unless $path.defined && $path.chars;
    # 索引 URL 去掉最后一段（文件名）当基址，再拼 path。
    # 360.zef.pm 的索引就在根上，此时 base-url 即主机本身。
    my $base = $!index-url.subst(/\/? <[^\/]>* $/, '');
    $base ~ '/' ~ $path
}

# 在 dest（或其直接子目录）里定位含 META6.json / lib 的源码根
method !find-source(IO::Path $dir --> IO::Path) {
    return IO::Path unless $dir.d;
    return $dir if $dir.add('META6.json').e || $dir.add('lib').d;
    for $dir.dir.grep(*.d) -> $sub {
        return $sub if $sub.add('META6.json').e || $sub.add('lib').d;
    }
    IO::Path
}

# 找一个可用的 tar 可执行文件（Windows 上优先用 Git 自带的 GNU tar）
method !tar-exe(--> Str) {
    return 'tar' if %*ENV<RAKUPM_TAR>.defined;     # 允许用户显式指定
    for 'tar',
        'C:/Program Files/Git/usr/bin/tar.exe',
        'C:/Program Files (x86)/Git/usr/bin/tar.exe' -> $c {
        return $c if $c eq 'tar' || $c.IO.e;
    }
    'tar'
}

# 找一个可用的 curl（Windows 上优先用 Git 自带的 curl）
method !curl-exe(--> Str) {
    return 'curl' if %*ENV<RAKUPM_CURL>.defined;   # 允许用户显式指定
    for 'curl',
        'C:/Program Files/Git/usr/bin/curl.exe',
        'C:/Program Files (x86)/Git/usr/bin/curl.exe' -> $c {
        return $c if $c eq 'curl' || $c.IO.e;
    }
    'curl'
}

# 拉取文本（索引 JSON）。优先 curl（TLS 兼容性最好，zef 也用 curl/wget 插件），
# 失败再退回纯 Raku 的 HTTP::Tiny。
method !http-get-text(Str $url --> Str) {
    my $proc = run(self!curl-exe, '-sSL', '--max-time', '120', $url, :out, :err);
    if $proc.exitcode == 0 {
        return $proc.out.slurp(:close);
    }
    note "curl 拉取 $url 失败（exit={$proc.exitcode}），回退 HTTP::Tiny";
    my $res = HTTP::Tiny.new.get($url);
    die "生态索引请求失败（{$!index-url}）：status={$res<status>}" unless $res<success>;
    return $res<content> ~~ Blob ?? $res<content>.decode('utf-8') !! $res<content>.Str;
}

# 下载二进制文件（tar 包）到指定路径
method !http-download(Str $url, IO::Path $dest --> Nil) {
    my $proc = run(self!curl-exe, '-sSL', '--max-time', '120', '-o', $dest.Str, $url,
                   :out, :err);
    return if $proc.exitcode == 0;
    note "curl 下载 $url 失败（exit={$proc.exitcode}），回退 HTTP::Tiny";
    my $res = HTTP::Tiny.new.get($url);
    die "源码包下载失败（$url）：status={$res<status>}" unless $res<success>;
    if $res<content> ~~ Blob {
        $dest.spurt($res<content>, :bin);
    }
    else {
        $dest.spurt($res<content>.Str);
    }
}
