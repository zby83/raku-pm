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
use JSON::Fast;

unit class RakuPM::Installer;

has IO::Path $.target is required;       # 安装根目录，如 ~/.raku-pm
has RakuPM::Store $.store is required;   # 包存储
has $!cur;                               # CompUnit::Repository::Installation（惰性创建）

# ============ 对外接口 ============

# Raku 侧的仓库目录，也是用户要加进 RAKULIB 的那个路径
method repo-prefix(--> IO::Path) { $!target.add('site') }

# 用户要把这个串加进 RAKULIB 才能 use 到装好的包。
# `inst#` 前缀是必须的：它告诉 Rakudo「按 Installation 仓库解析这个目录」，
# 否则会被当成普通文件仓库，多版本元数据就读不出来了。
method raku-lib-spec(--> Str) { 'inst#' ~ self.repo-prefix.absolute }

# 从 store 激活某个包到 CUR::Installation。
# :source 记录包的来源目录（本地目录/git clone 的那份）—— 账本里带上它，
# `raku-pm installed` 才能告诉用户「这个包的源码在哪」，重装/修改有迹可循。
method install(RakuPM::Distribution $dist, Str :$source = '' --> Nil) {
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
    # :force —— 重复安装同一版本时覆盖，而不是抛「已安装」
    self!repo.install($d6, :force);

    self!record($dist, :$source);
}

# 把仓库链上发现、但账本缺失的发行版补记进账本（自愈）。
# 历史版本写入格式差异、安装中断等都可能造成「site 里有、账本没有」——
# 不补记的话 installed 看不到、依赖判定也少一份依据。
method record-entry(RakuPM::Distribution $dist --> Nil) {
    self!record($dist)
}

# 卸载：从 CUR::Installation 摘掉，并更新账本
method uninstall(Str $name --> Nil) {
    # CUR 侧：该发行版的所有版本都摘掉
    for self!repo.installed.grep({ .meta<name> eq $name }) -> $d {
        self!repo.uninstall($d);
    }

    # 账本侧
    my $installed = $!target.add('installed.json');
    return unless $installed.e;
    my @remaining = from-json($installed.slurp).grep({ $_<name> ne $name });
    $installed.spurt(to-json(@remaining, :sorted-keys));
}

# 列出已安装（每包一条，含版本与指纹）
method list-installed(--> List) {
    my $installed = $!target.add('installed.json');
    return () unless $installed.e;
    from-json($installed.slurp).List
}

# 查某个包当前激活的版本（装过多个版本时取最高的那个）
method installed-version(Str $name --> Str) {
    my @v = self.installed-versions($name);
    @v ?? @v[*-1] !! Str
}

# 某个包已安装的【全部】版本（升序）。多版本共存后这才是真相，
# installed-version 只是它的「取最高」视图。
method installed-versions(Str $name --> List) {
    my $r = self.list-installed.first({ $_<name> eq $name });
    return () unless $r.defined;
    # 兼容老账本：早期只记单个 version 字段
    my @v = |@($r<versions> // []), ($r<version> // '');
    @v.grep(*.chars).unique.sort.List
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
method !record(RakuPM::Distribution $dist, Str :$source = '' --> Nil) {
    my $installed = $!target.add('installed.json');
    my @list = $installed.e ?? from-json($installed.slurp) !! ();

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
    my @vs = |@(%entry<versions> // []), $dist.version;
    %entry<versions> = @vs.unique.sort.List;

    $idx.defined ?? (@list[$idx] = %entry) !! @list.push(%entry);

    $installed.spurt(to-json(@list, :sorted-keys));
}
