# RakuPM::Repository::Local — 本地目录仓库
#
# 一个目录下每个子目录是一个「发行版」，里面带 META.json。
# 用于安装本地开发中的包（zef install . 那种场景）。

use RakuPM::Distribution;
use RakuPM::Repository;

unit class RakuPM::Repository::Local does RakuPM::Repository;

has IO::Path $.root is required;

method id(--> Str) { "local:{$!root}" }

# 扫描 root 下所有含 META*.json 的子目录，构建索引。
# 优先 META6.json（Raku 标准），回退 META.json（我们的简化版）。
# 注意：目录名不重要，身份由 meta 文件里的 name+version 决定。
# 这样同一个发行版的多个版本可以放在任意目录（如 JSON/ 与 JSON2/）。
method !index(--> Hash) {
    my %providers;                     # module => @dist-names
    my %dist-version;                  # dist-name => @versions
    my %dist-meta;                     # dist-name => @metas (每个版本一份)
    my %source-dir;                    # "name\0version" => 源码目录

    if $!root.d {
        for $!root.dir.grep(*.d) -> $dir {
            # 优先 Raku 标准 META6.json
            my $meta = $dir.add('META6.json');
            my $parser = 'from-meta6-file';
            unless $meta.e {
                $meta = $dir.add('META.json');
                $parser = 'from-meta-file';
                next unless $meta.e;
            }

            my $dist = RakuPM::Distribution."$parser"($meta);
            my $name = $dist.name;
            %dist-meta{$name}.push($dist);
            %dist-version{$name}.push($dist.version);
            %source-dir{"$name\0{$dist.version}"} = $dir;
            for @(($dist.provides) // []) -> $mod {
                %providers{$mod}.push($name);
            }
        }
    }
    return %(providers => %providers, versions => %dist-version,
             metas => %dist-meta, source-dirs => %source-dir);
}

# 某发行版某版本的源码目录（仓库内部才知道布局，不该由 Client 猜）
method source-dir-for(Str $name, Str $version --> IO::Path) {
    my %idx = self!index;
    %idx<source-dirs>{"$name\0$version"} // IO::Path
}

method find-providers(Str $module --> List) {
    my %idx = self!index;
    my @p = @(%idx<providers>{$module} // []);
    # 发行版名依赖：目录里的发行版名与依赖名相同也算提供（对齐 Ecosystem）
    @p.push($module) if $module (elem) %idx<versions>;
    @p.unique.List
}

method all-distributions(--> List) {
    my %idx = self!index;
    %idx<versions>.keys.List
}

method available-versions(Str $name --> List) {
    my %idx = self!index;
    @(%idx<versions>{$name} // [])
}

# 本地仓库的元信息本来就已经全部物化好了，直接查 provides
method versions-providing(Str $module, Str $dist-name --> List) {
    my %idx = self!index;
    # 发行版名依赖：dist 名与依赖名相同时，其全部版本都算提供
    return @(%idx<versions>{$module} // []).List
        if $dist-name eq $module && (%idx<versions>{$module}:exists);
    @(%idx<metas>{$dist-name} // [])
        .grep({ $module (elem) @(.provides) })
        .map(*.version)
        .unique
        .List
}

method fetch-distribution(Str $name, Str $version --> RakuPM::Distribution) {
    my %idx = self!index;
    my @metas = @(%idx<metas>{$name} // []);
    for @metas -> $d {
        return $d if $d.version eq $version;
    }
    die "仓库 {self.id} 中找不到 $name 版本 $version";
}
