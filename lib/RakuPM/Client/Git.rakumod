# RakuPM::Client::Git — role（从 RakuPM::Client 拆出）

use RakuPM::Distribution;
use RakuPM::Version;

unit role RakuPM::Client::Git;
# 从 git URL 安装一个发行版【及其全部依赖】。
#
# 流程与仓库安装完全一致：clone → 解析 META6.json → 递归解析依赖
# → 自底向上 入 store / 跑测试 / 装进 site/ → 写锁。
method install-from-git(Str $url,
                        Bool :$locked = False, Bool :$dry = False,
                        Bool :$no-test = False, Bool :$no-build = False,
                        Bool :$no-test-deps = False,
                        Bool :$no-native-check = False, Bool :$force = False,
                        Bool :$preserve-version = False,
                        Bool :$allow-test-failure = False,
                        Int :$test-jobs = 0, Int :$test-timeout = 0 --> Nil) {
    die "找不到 git 命令，请先安装 Git 并加入 PATH" unless self!has-git;

    # CLI 显式给了并发度 / 超时则覆盖环境变量里的值
    self.set-test-jobs($test-jobs)       if $test-jobs    > 0;
    self.set-test-timeout($test-timeout) if $test-timeout > 0;

    # clone（或复用已有 clone）并读出 META6.json
    my $cache-dir = self!ensure-git-clone($url);
    my $dist      = self!distribution-from-git($url, $cache-dir, :$preserve-version);

    self!install-local-dist($dist, $cache-dir, "   ← git: $url",
                            :$locked, :$dry, :$no-test, :$no-build, :$no-test-deps,
                            :$no-native-check, :$force, :$allow-test-failure);

    # 记录安装时对应的 git 提交号：self-upgrade 的「同版本不同内容」检测靠它
    # 判断「版本号没变但上游被强推 / 改写历史」—— 此时版本相同、内容已不同。
    # --dry 不落盘，不记录；安装失败（Installer 抛错）也走不到这里。
    unless $dry {
        my $sha = self!git-short-sha($cache-dir);
        self.installer.set-git-sha($dist.name, $dist.version, $sha);
    }
}
# git URL 规范化：`git://` 协议已被主流托管商关闭（GitHub 2022-01 起不再提供
# 9418 端口的未加密 git 协议），Draku 这类老包的 depends 里写的 git:// URL 现在
# clone 必失败（exit=128）。官方迁移路径就是 git:// → https://，对公开仓库语义
# 等价。自建且仍开着 git daemon 的极少见；教学工具直接升级协议，clone 失败时
# 报错会带 stderr 供排查。
# 公开（去掉 !）：纯字符串函数，测试要直接断言各形态的改写结果。
method normalize-git-url(Str $url --> Str) {
    $url.starts-with('git://') ?? 'https://' ~ $url.substr('git://'.chars) !! $url
}
# 从本地目录安装一个发行版【及其全部依赖】—— 对应 zef 的 `zef install .`。
#
# 注意：不能靠 `RAKUPM_REPO=<发行版根目录>` 来做这件事。Local 仓库的布局是
# 「一个仓库目录下挂多个发行版子目录」（repo/DistA/META6.json），它只扫子目录；
# 而一个发行版的 META6.json 就在自己的根目录上，扫不到。
method install-from-dir(IO::Path $dir,
                        Bool :$locked = False, Bool :$dry = False,
                        Bool :$no-test = False, Bool :$no-build = False,
                        Bool :$no-test-deps = False,
                        Bool :$no-native-check = False, Bool :$force = False,
                        Bool :$allow-test-failure = False,
                        Int :$test-jobs = 0, Int :$test-timeout = 0 --> Nil) {
    my $path = $dir.absolute.IO;
    die "目录不存在：{$path}" unless $path.d;

    # CLI 显式给了并发度 / 超时则覆盖环境变量里的值
    self.set-test-jobs($test-jobs)       if $test-jobs    > 0;
    self.set-test-timeout($test-timeout) if $test-timeout > 0;

    my $meta = self!find-meta-file($path);
    die "{$path} 里找不到 META6.json，无法识别为一个发行版"
        unless $meta.defined;

    my $dist = RakuPM::Distribution.from-meta-file($meta);
    self!install-local-dist($dist, $path, "   ← 本地目录: {$path}",
                            :$locked, :$dry, :$no-test, :$no-build, :$no-test-deps,
                            :$no-native-check, :$force, :$allow-test-failure);

    # 本地目录若是 git 工作树（开发者 `install .` 自装），记录 HEAD 提交号。
    # 这样 self-upgrade 能走「提交号一致即跳过」的快路径，而不是退化成
    # 逐文件比对——store 快照只含 lib/bin/resources/META，不含 t/README，
    # 与整仓 clone 逐文件比对永远判「内容已变」而误重装（见下面 #2）。
    # 非 git 目录不记录（!in-git-repo 返回 False），不影响普通本地安装。
    unless $dry {
        if self!in-git-repo($path.Str) {
            my $sha = self!git-short-sha($path);
            self.installer.set-git-sha($dist.name, $dist.version, $sha) if $sha.chars;
        }
    }
}
# 在一个目录里找元数据文件：只认 Raku 标准的 META6.json
# （0.37.0 起不再回退 META.json：第三方包永远只有 META6.json，
# 回退读一个本不该存在的 META.json 只会误把杂散文件当发行版）
method !find-meta-file(IO::Path $dir --> IO::Path) {
    my $f = $dir.add('META6.json');
    return $f if $f.e;
    IO::Path
}
# git / 本地目录两条安装路径的公共部分。
# $dist 是目标包，$source 是它的源码目录（clone 目录或本地目录），
# $tag 只是打印时标注一下来源。
method !install-local-dist(RakuPM::Distribution $dist, IO::Path $source, Str $tag,
                           Bool :$locked = False, Bool :$dry = False,
                           Bool :$no-test = False, Bool :$no-build = False,
                           Bool :$no-test-deps = False,
                           Bool :$no-native-check = False, Bool :$force = False,
                           Bool :$allow-test-failure = False --> Nil) {
    # --locked 要求锁文件已存在：没有锁直接报错（git / 本地目录安装同样受保护）。
    self!assert-lock-exists($locked);

    # 递归解析依赖：与仓库安装同一套 Resolver，各索引候选合并后取满足约束的最高版本
    my @deps  = self.resolve-deps-of($dist);
    # 目标包接在最后 —— 它不在仓库里，Resolver 看不见它
    my @order = (|@deps, $dist);

    self.lock.enforce(@order) if $locked;

    say "将安装 {@order.elems} 个发行版（自底向上，依赖优先）：";
    for @order -> $d {
        my $t = $d === $dist ?? $tag !! '';
        say "  · {$d.identity()}{$t}";
    }

    # 本地库检查覆盖整条链：依赖包同样可能依赖系统库
    self!check-native-libs(@order) unless $no-native-check;
    # 外部命令（:from<bin>）同理，只提示不安装
    self!check-external-deps(@order) unless $no-native-check;

    if $dry {
        say "--dry：仅解析，未落盘";
        return;
    }

    # 目标包的源码目录不在仓库里，用调用方给的这份
    my %override = "{ $dist.name }\0{ $dist.version }" => $source;
    self!install-chain(@order, %override, :$no-test, :$no-build, :$no-test-deps, :$force,
                       :$allow-test-failure);

    self.lock.write(@order, :store(self.store));
    say "✓ 完成。锁文件已更新：{self.lock-path}";
}
# 检测 git 是否可用
method !has-git(--> Bool) {
    # 测试钩子：置 RAKUPM_NO_GIT 可强制「无 git」分支（避免真的去连网络）。
    return False if %*ENV<RAKUPM_NO_GIT>;
    try { run('git', '--version', :out); True } // False
}
# 把 git URL 规整成一个本地 cache 目录，已存在则 pull，否则 clone。
# clone 前先把 git:// 升级成 https://（见 normalize-git-url）——这里是不管
# 从哪进来的唯一克隆汇聚点：install-from-git / git URL 依赖 / self-upgrade
# 的 clone/pull 全走它。
method !ensure-git-clone(Str $url is copy --> IO::Path) {
    $url = self.normalize-git-url($url);
    my $cache-root = self.target.add('git-cache');
    my $key        = self!git-cache-key($url);
    my $cache-dir  = $cache-root.add($key);

    if $cache-dir.d {
        say "==> 更新本地缓存：$cache-dir";
        my $proc = run('git', '-C', $cache-dir.Str, 'pull', '--ff-only',
                       :out, :err);
        if $proc.exitcode != 0 {
            note "git pull 失败，尝试复用本地缓存";
        }
    }
    else {
        $cache-root.mkdir;
        say "==> 克隆到本地缓存：$cache-dir";
        my $proc = run('git', 'clone', '--depth', '1', $url, $cache-dir.Str,
                       :out, :err);
        if $proc.exitcode != 0 {
            # 裸报 exit code 用户没法排查（真实原因在网络/认证，藏在 stderr）。
            # 取 stderr 尾部几行拼进报错，超时的 DNS/端口/代理问题一眼可见。
            my $why = $proc.err.slurp(:close).lines.grep(*.chars).tail(2).join(' ｜ ');
            die "git clone 失败（exit={$proc.exitcode}）{$why.chars ?? "：{$why}" !! ''}";
        }
    }

    $cache-dir
}
# 把 URL 规整成文件系统安全的相对路径：
#   https://github.com/raku-community-modules/File-Temp.git
#   → github.com/raku-community-modules/File-Temp.git
#   git@github.com:foo/bar.git
#   → github.com/foo/bar.git
method !git-cache-key(Str $url --> Str) {
    my $u = $url;

    if $u.starts-with('git@') {
        # git@host:path → host/path（去掉 git@ 前缀，冒号换斜杠）
        $u = $u.substr(4);
        $u = $u.subst(':', '/');
    }
    elsif $u.starts-with('https://') {
        $u = $u.substr('https://'.chars);
    }
    elsif $u.starts-with('http://') {
        $u = $u.substr('http://'.chars);
    }
    elsif $u.starts-with('git://') {
        $u = $u.substr('git://'.chars);
    }

    $u ~~ s/^ \/+ //;
    $u = $u.subst(/ <[\/\\]> /, '/', :g);
    $u
}
# 从 clone 出的目录读 META6.json 构造 Distribution。
# 普通 git 安装：版本号用 0.0.0-<git-sha7>，auth 用 git:<host>。
#   （HEAD 没有 tag 版本概念，不解析 tag 当版本。）
# :$preserve-version —— 升级 raku-pm 自己时传 True：META6.json 里的 version
#   才是权威（每次发版都 bump），必须用真版本，否则 `raku-pm version`
#   会显示 0.0.0-* 这种伪版本（Windows 下 wrapper 在 target/bin，
#   读不到仓库根 META6.json，只能回退到仓库链里装的那份 → 误导成 0.0.0）。
method !distribution-from-git(Str $url, IO::Path $cache-dir,
                              Bool :$preserve-version = False
                              --> RakuPM::Distribution) {
    my $meta6 = $cache-dir.add('META6.json');
    die "git 仓库 $url 缺少 META6.json（不是 Raku 发行版？）" unless $meta6.e;

    my $sha = self!git-short-sha($cache-dir);
    my $dist = RakuPM::Distribution.from-meta6-file($meta6);
    my $host = self!host-of($url);

    # 升级 raku-pm 自己：保留 META6.json 里的真版本与 auth
    # （name/provides/depends 同样来自 META6，避免丢掉）。
    if $preserve-version {
        return RakuPM::Distribution.new(
            :name($dist.name),
            :version($dist.version),
            :auth($dist.auth),
            :description($dist.description),
            :provides($dist.provides),
            :depends($dist.depends),
            :external-deps($dist.external-deps),
            # 下面这些之前被漏传：META6 里有 git URL 依赖 / 资源 / build-depends
            # 的仓库，重建后全被丢光（曾导致 draku 的裸 git 依赖装不上）。
            # build-depends 决定构建期要不要先装 builder，更不能丢。
            :native-libs($dist.native-libs),
            :git-deps($dist.git-deps),
            :resources($dist.resources),
            :build-depends($dist.build-depends),
            # builder / test-depends 也要带上（与 Ecosystem.fetch-distribution
            # 同款漏传）：test-depends 决定跑测试前要不要先装测试用的包，
            # 漏了它，git 装的包即便 META6 声明了 test-depends 也会在测试期
            # 找不到测试依赖（use Test::META 之类直接崩）。
            :test-depends($dist.test-depends),
            :builder($dist.builder),
        );
    }

    # 强制覆盖 version 与 auth（git 仓库拿 HEAD，不读 tag 当版本）
    RakuPM::Distribution.new(
            :name($dist.name),
            :version("0.0.0-{$sha}"),
            :auth("git:{$host}"),
            :description($dist.description),
            :provides($dist.provides),
            :depends($dist.depends),
            :external-deps($dist.external-deps),
            :native-libs($dist.native-libs),
            :git-deps($dist.git-deps),
            :resources($dist.resources),
            :build-depends($dist.build-depends),
            # builder / test-depends 也要带上（与 Ecosystem.fetch-distribution
            # 同款漏传）：test-depends 决定跑测试前要不要先装测试用的包，
            # 漏了它，git 装的包即便 META6 声明了 test-depends 也会在测试期
            # 找不到测试依赖（use Test::META 之类直接崩）。
            :test-depends($dist.test-depends),
            # builder 也要带上（与 Ecosystem.fetch-distribution 同款漏传）：
            # 漏了它，git 装的包即便 META6 声明了 builder 也不会跑构建阶段。
            :builder($dist.builder),
        )
    }
method !git-short-sha(IO::Path $dir --> Str) {
    my $proc = run('git', '-C', $dir.Str, 'rev-parse', '--short=7', 'HEAD',
                   :out);
    $proc.out.slurp(:close).trim
}
method !host-of(Str $url --> Str) {
    if $url.starts-with('https://') {
        return $url.substr(8).split('/', 2)[0] // 'unknown';
    }
    if $url.starts-with('http://') {
        return $url.substr(7).split('/', 2)[0] // 'unknown';
    }
    if $url.starts-with('git@') {
        # git@host:path
        my $rest = $url.substr(4);
        return $rest.split(':', 2)[0] // 'unknown';
    }
    if $url.starts-with('git://') {
        my $rest = $url.substr('git://'.chars);
        return $rest.split('/', 2)[0] // 'unknown';
    }
    'unknown'
}
# 把某个发行版的源码取到指定目录 —— 只取源码，不安装、不解析依赖。
#
# 主要用途是填充「本地目录仓库」：
#   raku-pm fetch HTTP::Client --to=~/my-dists
#   raku-pm repos add ~/my-dists
# 之后这些包就能按名安装、能被依赖解析自动找到、也能被 search 搜到。
#
# 刻意不复用 !resolve：那边会把依赖一起解析，而 fetch 只想要目标这一份源码；
# 本地场景里依赖未必在任何仓库中，一 resolve 就死。
#
# :$version  精确版本；不给则取满足约束的最高版本（即最新）
# :$to       目标目录，默认当前目录。会在其下建 <发行版名>/ 子目录。
# :$constraint 版本约束串（"1.2+" / ">=1.0"…，CLI 由规格串解析填入，
#              `raku-pm fetch 'Foo:ver<1.2+>'`）。与 :$version 同时给时
#              精确版本优先 —— 与 install 的优先级一致。
method fetch(Str $spec, Str :$to = '.', Str :$version = '',
             Str :$constraint = '' --> Nil) {
    my $eff = $version.trim.chars        ?? "= {$version.trim}"
            !! $constraint.trim.chars    ?? $constraint.trim
            !! '';

    # 既能按模块名（provides）也能按发行版名取
    my @names = |self!dist-names-for-module($spec);
    @names.push($spec) unless @names.elems;

    my ($name, $ver) = ('', '');
    for @names.unique -> $n {
        my @vs;
        for self.repos -> $r { @vs.append(|$r.available-versions($n)) }
        @vs = @vs.grep(*.chars).unique;
        next unless @vs.elems;
        my $best = RakuPM::Version.new.pick-best($eff, @vs);
        next unless $best.chars;
        ($name, $ver) = ($n, $best);
        last;
    }

    unless $name.chars {
        die "在所有已配置的仓库里都找不到 {$spec}"
          ~ ($eff.chars ?? "（版本约束 {$eff}）" !! '')
          ~ "。\n已配置的仓库：{self.repos.map(*.id).join(', ')}";
    }

    my $dist;
    for self.repos -> $r {
        $dist = try $r.fetch-distribution($name, $ver);
        last if $dist.defined;
    }
    die "无法从仓库读取 {$name} {$ver} 的元数据" unless $dist.defined;

    # 生态仓库会在这一步下载 tar 包并解包（带缓存，重复取不重复下载）
    my $src = self!source-dir-for($dist);

    my $dest-root = $to.IO;
    $dest-root.mkdir;
    my $safe = $name.subst('::', '-', :g);
    my $dest = $dest-root.add($safe);
    # 同名不同版本并存：目录已存在就带上版本号，避免静默覆盖
    $dest = $dest-root.add("{$safe}-{$ver}") if $dest.d;

    self!copy-dir($src, $dest);

    say "==> 已取到源码：{$name} {$ver}";
    say "    源  ：{$src.absolute}";
    say "    目标：{$dest.absolute}";
    say "";
    say "把它加成仓库就能按名安装（依赖解析与 search 也认）：";
    say "    raku-pm repos add {$dest-root.absolute}";
}
# 递归复制目录树（fetch 用）。
# 跳过 .precomp：预编译字节码是派生产物，复制它只会白占空间、
# 并让后续内容指纹计算慢十几倍（见 Store.!copy-tree 的同款处理）。
method !copy-dir(IO::Path $src, IO::Path $dest --> Nil) {
    $dest.mkdir;
    for $src.dir -> $e {
        next if $e.basename eq '.precomp';
        my $d = $dest.add($e.basename);
        $e.d ?? self!copy-dir($e, $d) !! $e.copy($d);
    }
}
