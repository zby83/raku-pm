use Test;
use JSON::Fast;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Client;
use RakuPM::Repository::Local;

# --deps-only：只装目标包的依赖、不装目标包本身（对应 zef 的 --deps-only）。
# 覆盖两条安装路径：
#   1. install-from-dir（install <路径> --deps-only，git 安装也走同一条公共链）；
#   2. install（install <模块> --deps-only，仓库解析路径）。
# 再加一条对照组：不带 --deps-only 时目标包照常装 —— 证明上面的差异是旗标造成的，
# 而不是测试夹具本身缺了什么；同时钉死 explicit/dependency 的落账（autoremove 判据）。

sub rmrf(IO::Path $p) {
    return unless $p.e;
    if $p.d {
        rmrf($_) for $p.dir;
        try { $p.rmdir }
    }
    else {
        try { $p.unlink }
    }
}

# 在 $root 下建一个发行版目录（本地仓库布局：<root>/<发行版名>/META6.json）。
sub make-dist(IO::Path $root, Str $name, Str $module, Str $modfile, %depends) {
    my $dir = $root.add($name).mkdir;
    $dir.add('lib').mkdir;
    $dir.add('lib').add($modfile).spurt('unit module ' ~ $module ~ ';' ~ "\n");
    $dir.add('META6.json').spurt(to-json({
        name => $name, version => '1.0', auth => 'demo',
        provides => { $module => 'lib/' ~ $modfile },
        depends => %depends,
    }, :sorted-keys));
}

my $tmp = $*TMPDIR.add('rakupm-deps-only-' ~ $*PID ~ '-' ~ now.floor);
$tmp.mkdir;
LEAVE { rmrf($tmp) }

plan 7;

# ---------- 1. install-from-dir --deps-only：依赖装、目标不装 ----------
{
    my $repo := $tmp.add('repo1').mkdir;
    make-dist($repo, 'DepLib', 'Dep', 'Dep.rakumod', {});

    my $app = $tmp.add('app1-src').mkdir;
    make-dist($app, 'App', 'App', 'App.rakumod', %('Dep' => '1.0'));

    my $client = RakuPM::Client.new(
        :target($tmp.add('t1-target')),
        :repos([RakuPM::Repository::Local.new(:root($repo))]),
    );
    $client.install-from-dir($app.add('App'), :deps-only, :no-test);

    my @names = $client.installer.list-installed.map(*<name>);
    ok 'DepLib' (elem) @names, 'install-from-dir --deps-only：依赖装上了';
    nok 'App'   (elem) @names, 'install-from-dir --deps-only：目标包没装';
}

# ---------- 2. install --deps-only（仓库解析路径）：依赖装、目标不装 ----------
{
    my $repo := $tmp.add('repo2').mkdir;
    make-dist($repo, 'DepLib', 'Dep', 'Dep.rakumod', {});
    make-dist($repo, 'App', 'App', 'App.rakumod', %('Dep' => '1.0'));

    my $client = RakuPM::Client.new(
        :target($tmp.add('t2-target')),
        :repos([RakuPM::Repository::Local.new(:root($repo))]),
    );
    $client.install('App', '', :deps-only, :no-test);

    my @names = $client.installer.list-installed.map(*<name>);
    ok 'DepLib' (elem) @names, 'install --deps-only（仓库解析）：依赖装上了';
    nok 'App'   (elem) @names, 'install --deps-only（仓库解析）：目标包没装';
}

# ---------- 3. 对照组：不带 --deps-only，两个都装；explicit/dependency 落账正确 ----------
{
    my $repo := $tmp.add('repo3').mkdir;
    make-dist($repo, 'DepLib', 'Dep', 'Dep.rakumod', {});

    my $app = $tmp.add('app3-src').mkdir;
    make-dist($app, 'App', 'App', 'App.rakumod', %('Dep' => '1.0'));

    my $client = RakuPM::Client.new(
        :target($tmp.add('t3-target')),
        :repos([RakuPM::Repository::Local.new(:root($repo))]),
    );
    $client.install-from-dir($app.add('App'), :no-test);

    my @entries = $client.installer.list-installed;
    my %by-name = @entries.map({ .<name> => $_ });
    ok ((%by-name<DepLib>:exists) && (%by-name<App>:exists)),
       '对照组：依赖和目标都装了（证明差异来自 --deps-only）';
    ok (%by-name<DepLib><reason> // '') eq 'dependency',
       '对照组：依赖以 dependency 落账（autoremove 可回收）';
    ok (%by-name<App><reason> // '') eq 'explicit',
       '对照组：目标以 explicit 落账（autoremove 不会误回收）';
}

done-testing;
