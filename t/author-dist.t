use Test;
use lib 'lib';
use RakuPM::Author;
use JSON::Fast;

# 让 check 门禁在测试环境里稳定通过（auth 与 dist 一致，不告警不报错）
%*ENV<RAKUPM_AUTHOR_AUTH> = 'github:tester';

plan 10;

my $tmp = ($*TMPDIR // '/tmp'.IO).add("rakupm-dist-test-{now.to-posix[0].Int}");
$tmp.mkdir;

sub make-dist(Str $tag, Str :$version = '0.1.0', Bool :$with-build = False --> IO::Path) {
    my $d = $tmp.add("D-{$tag}");
    $d.mkdir;
    my %meta = %(
        name => 'Dist::Sample', version => $version, auth => 'github:tester',
        api => '1', description => 'a sample dist', authors => ['tester'],
        license => 'Artistic-2.0', raku => '6.d',
        provides => { 'Dist::Sample' => 'lib/Dist/Sample.rakumod' },
        depends => %( runtime => %( requires => [] ) ),
        test-depends => ['Test'],
    );
    $d.add('META6.json').spurt(to-json(%meta, :sorted-keys));
    my $lib = $d.add('lib/Dist/Sample.rakumod'); $lib.parent.mkdir(:parents);
    $lib.spurt("unit module Dist::Sample;\n");
    my $t = $d.add('t/01-basic.rakutest'); $t.parent.mkdir(:parents);
    $t.spurt("use Test; use-ok 'Dist::Sample'; done-testing;\n");
    $d.add('Changes').spurt("# Change log for Dist::Sample\n\n## {$version}\n\n- init\n");
    if $with-build {
        $d.add('Build.pm').spurt(q:to/BUILD/);
        spurt('generated.txt', "built\n");
        BUILD
    }
    $d
}

# Git Bash 的 tar 是 MSYS 程序，Windows 绝对路径 C:\... 会被当成远程磁带机主机
# （"Cannot connect to C: resolve failed"）。转成 MSYS 的 /c/... 才能正常读。
sub wsl(Str $p --> Str) {
    my $s = $p.subst('\\', '/', :g);
    if $s ~~ /^ (<[A..Za..z]>) ':' \/ / { $s = '/' ~ $0.lc ~ $s.substr(2); }
    $s
}
sub tar-list(IO::Path $out --> List) {
    my $p = run('tar', '-tzf', wsl($out.absolute.Str), :out, :err);
    my $o = $p.out.slurp(:close);
    $p.err.slurp(:close);
    return $p.exitcode == 0 ?? $o.lines.List !! ();
}

# 场景1：正常打包（含门禁通过）
{
    my $d = make-dist('ok');
    my $r = RakuPM::Author.dist($d, :to($tmp.absolute.Str), :quiet(True));
    my $out = $tmp.add('Dist-Sample-0.1.0.tar.gz');
    ok $out.e, '场景1：tar 包已生成';
    my @list = tar-list($out);
    ok @list.grep({ $_ eq 'META6.json' }), '场景1：含 META6.json';
    ok @list.grep({ $_ eq 'lib/Dist/Sample.rakumod' }), '场景1：含 lib/Dist/Sample.rakumod';
    ok @list.grep({ $_ eq 't/01-basic.rakutest' }), '场景1：含 t/01-basic.rakutest';
    ok $r<ok> && $r<name> eq 'Dist::Sample' && $r<version> eq '0.1.0',
        '场景1：返回 ok/name/version 正确';
    ok @list.grep(*.contains('Dist-Sample-0.1.0.tar.gz')) == 0,
        '场景1：正在生成的包自身被排除';
    $out.unlink;
}

# 场景2：构建阶段产物进包
{
    my $d = make-dist('build', :with-build);
    RakuPM::Author.dist($d, :to($tmp.absolute.Str), :quiet(True));
    my $out = $tmp.add('Dist-Sample-0.1.0.tar.gz');
    my @list = tar-list($out);
    ok @list.grep({ $_ eq 'generated.txt' }), '场景2：Build.pm 产物 generated.txt 进包';
    $out.unlink;
}

# 场景3：--no-build 跳过构建
{
    my $d = make-dist('nobuild', :with-build);
    RakuPM::Author.dist($d, :to($tmp.absolute.Str), :no-build, :quiet(True));
    my $out = $tmp.add('Dist-Sample-0.1.0.tar.gz');
    my @list = tar-list($out);
    ok @list.grep({ $_ eq 'generated.txt' }) == 0, '场景3：--no-build 时构建产物不在包内';
    $out.unlink;
}

# 场景4：check 门禁失败（version=*）直接拒
{
    my $d = make-dist('badstar', :version('*'));
    dies-ok { RakuPM::Author.dist($d, :to($tmp.absolute.Str), :quiet(True)) },
        '场景4：version=* 预检不过，dist 拒打包';
}

# 场景5：--dry 不生成文件
{
    my $d = make-dist('dry');
    my $r = RakuPM::Author.dist($d, :to($tmp.absolute.Str), :dry(True), :quiet(True));
    my $out = $tmp.add('Dist-Sample-0.1.0.tar.gz');
    ok !$out.e && $r<ok>, '场景5：--dry 未生成 tar 包且返回 ok';
}
