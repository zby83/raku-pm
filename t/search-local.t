use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Repository::Local;
use JSON::Fast;

# 回归：本地目录仓库必须能被 search 搜到。
#
# 背景：Client.search 里是 `next unless $repo.can('search-rows')`，
# 而 search-rows 原先只在 Ecosystem 上实现，Local 没有 → 本地仓库被整个跳过。
# 结果：本地目录仓库里明明有的包，`raku-pm list` 看得到（走 all-distributions），
# `raku-pm search` 却搜不到，两个命令对同一批包给出不一致的答案。
#
# 离线、确定性：只测 Local 仓库对象，不碰网络。

my $base = $*TMPDIR.add("rakupm-search-local-{$*PID}-" ~ now.floor);
$base.mkdir;
END {
    try {
        sub rm(IO::Path $d) {
            for $d.dir -> $e { $e.d ?? rm($e) !! $e.unlink }
            $d.rmdir;
        }
        rm($base) if $base.d;
    }
}

# 造本地仓库：一个目录下每个子目录是一个发行版
sub make-dist($dir, :$name, :$version, :$desc, :@provides) {
    $dir.mkdir;
    $dir.add('lib').mkdir;
    for @provides -> $mod {
        my $mod-file = $dir.add("lib/{$mod.subst('::', '/', :g)}.rakumod");
        # 模块名含 :: 时会有中间目录（HTTP::Client → lib/HTTP/Client.rakumod），
        # 父目录得先建好，否则 spurt 会 "No such file or directory"
        $mod-file.parent.mkdir;
        $mod-file.spurt("unit module $mod;\n");
    }
    $dir.add('META6.json').spurt(to-json({
        name => $name, version => $version, auth => 'demo:raku',
        description => $desc, provides => @provides, depends => {},
    }, :sorted-keys));
}

# 注意：发行版目录名（Web-App）与它提供的模块名（Web::App）不同 ——
# 这是本地开发包的常态，也是为什么匹配要看 provides。
make-dist($base.add('HTTP-Client'), :name('HTTP-Client'), :version('1.2.0'),
          :desc('HTTP 客户端'), :provides(['HTTP::Client']));
make-dist($base.add('Web-App'), :name('Web-App'), :version('2.0.0'),
          :desc('Web 应用，依赖 HTTP-Client 和 JSON'), :provides(['Web::App']));

my $repo = RakuPM::Repository::Local.new(:root($base));

plan 8;

# —— 最关键的回归断言：Client.search 就是靠这个 can() 决定要不要跳过本仓库 ——
ok $repo.can('search-rows'),
   'Local 仓库必须实现 search-rows（否则 Client.search 会静默跳过本地仓库）';

# 按发行版名搜
my @r1 = $repo.search-rows('HTTP-Client');
ok @r1.elems >= 1, '按发行版名能搜到本地包';
is @r1.first({ .<name> eq 'HTTP-Client' })<version>, '1.2.0',
   '搜到的版本正确';

# 按模块名搜（provides）—— 目录名与模块名不同时这条才有用
my @r2 = $repo.search-rows('Web::App');
ok @r2.elems >= 1 && @r2.first({ .<name> eq 'Web-App' }).defined,
   '按 provides 的模块名也能搜到（目录名 Web-App / 模块 Web::App）';

# 按描述搜
my @r3 = $repo.search-rows('Web 应用');
ok @r3.elems >= 1 && @r3.first({ .<name> eq 'Web-App' }).defined,
   '按描述也能搜到';

# 大小写不敏感
ok $repo.search-rows('http-client').elems >= 1, '搜索大小写不敏感';

# 搜不到就是搜不到
is $repo.search-rows('绝对不存在的包名ZZZ').elems, 0, '搜不到时返回空列表';

# 契约：Client.search 会读这 5 个键，缺一个就会显示成空/undefined
my %row = $repo.search-rows('HTTP-Client').first({ .<name> eq 'HTTP-Client' });
is %row.keys.sort.join(','), 'auth,description,name,repo,version',
   '返回的记录含 Client.search 需要的全部字段（与 Ecosystem 同契约）';

done-testing;
