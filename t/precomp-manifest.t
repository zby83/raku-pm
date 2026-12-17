use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use JSON::Fast;
use RakuPM::Platform;
use RakuPM::PrecompManifest;
use RakuPM::Precomp;
use RakuPM::Fs;

# t/precomp-manifest.t — T2.1/T2.3/T2.2：平台 tag、digest、manifest 校验、原子写、
# 预编译 bundle 生成/复用/错误平台/失败不阻断/GC。

my $base = $*TMPDIR.add("rakupm-precomp-{$*PID}-" ~ now.floor);
$base.mkdir(:parents);
LEAVE { rm-tree($base) if $base.e; }

sub mk-pkg(Str $name, Str $dir-name, :$bad = False, :$precache = True) {
    my $root = $base.add($dir-name);
    mkdir-p($root.add('lib'));
    mkdir-p($root.add('bin'));
    my $mod = $bad
        ?? "unit module {$name};\nsub \{\n"
        !! "unit module {$name};\nour sub hello() is export \{ 'hi' \}\n";
    $root.add("lib/{$name}.rakumod").spurt($mod, :enc('utf8'));
    $root.add('bin/tool').spurt("#!/usr/bin/env raku\nuse {$name};\nsay hello();\n", :enc('utf8'));
    my %meta = %(
        name => $name, version => '1.0.0', auth => 'demo:test',
        provides => { $name => "lib/{$name}.rakumod" },
        bin => ['bin/tool'], depends => { runtime => { requires => <JSON::Fast> } },
    );
    %meta<raku-pm> = %( precache => %( entry => "lib/{$name}.rakumod", mode => 'eval',
                                       preload => [$name], isolation => 'auto', warm => True ) )
        if $precache;
    $root.add('META6.json').spurt(to-json(%meta, :sorted-keys), :enc('utf8'));
    $root;
}

# ---------- T2.1 平台 tag ----------
{
    my $win = precomp-platform(:raku<v2026.11>, :moar<v2026.11>, :backend<moar>, :os<win32>, :arch<x86_64>);
    my $lin = precomp-platform(:raku<v2026.11>, :moar<v2026.11>, :backend<moar>, :os<linux>, :arch<x86_64>);
    is $win<os>, 'win', 'Windows 归一化为 win';
    is $lin<os>, 'linux', 'Linux 归一化为 linux';
    is $win<arch>, 'x64', 'x86_64 归一化为 x64';
    is $win<tag>, 'raku-2026.11_moar-2026.11_moar_win-x64', 'win-x64 tag 格式';
    is $lin<tag>, 'raku-2026.11_moar-2026.11_moar_linux-x64', 'linux-x64 tag 格式';
    isnt $win<tag>, $lin<tag>, 'Windows 与 Linux tag 不同且互不命中';
    ok precomp-platform-matches($win, $win), '同平台匹配';
    nok precomp-platform-matches($win, $lin), 'win/linux 不匹配';
    my $mac = precomp-platform(:raku<2026.11>, :moar<2026.11>, :backend<moar>, :os<darwin>, :arch<aarch64>);
    is $mac<os>, 'mac', 'macOS 归一化为 mac';
    is $mac<arch>, 'arm64', 'aarch64 归一化为 arm64';
    my $cur = precomp-platform();
    like $cur<tag>, /^ 'raku-' .+ '_moar-' .+ '_' ('moar'|'jvm') '_' ('win'|'linux'|'mac') '-' ('x64'|'arm64'|'x86') $/, '当前平台 tag 合法';
}

# ---------- T2.3 digest / manifest ----------
{
    my $pkg = mk-pkg('DigProbe', 'dig-src');
    my $sd1 = source-digest($pkg);
    like $sd1, /^ 'sha1:' <[0..9 a..f]> ** 40 $/, 'source_digest 形如 sha1:<40hex>';
    is source-digest($pkg), $sd1, 'source_digest 可复算';
    $pkg.add('lib/DigProbe.rakumod').spurt("unit module DigProbe;\nour sub hello() is export \{ 'changed' \}\n", :enc('utf8'));
    my $sd2 = source-digest($pkg);
    isnt $sd1, $sd2, '源码变化 → source_digest 变化';

    my $dd1 = deps-digest([%( name => 'JSON::Fast', version => '0.19', digest => 'abc' )]);
    my $dd2 = deps-digest([%( name => 'JSON::Fast', version => '0.20', digest => 'abc' )]);
    like $dd1, /^ 'sha1:' <[0..9 a..f]> ** 40 $/, 'deps_digest 形如 sha1';
    isnt $dd1, $dd2, '依赖版本变化 → deps_digest 变化';
    is deps-digest([%( name => 'B', version => '1', digest => 'x' ), %( name => 'A', version => '1', digest => 'y' )]),
       deps-digest([%( name => 'A', version => '1', digest => 'y' ), %( name => 'B', version => '1', digest => 'x' )]),
       'deps_digest 与输入顺序无关';

    my $plat = precomp-platform(:raku<2026.11>, :moar<2026.11>, :backend<moar>, :os<win32>, :arch<x86_64>);
    my %m = build-manifest(
        package => 'DigProbe', version => '1.0.0', auth => 'demo:test', platform => $plat,
        install-root => 'C:/fake/site', source-digest => $sd2, deps-digest => $dd1,
        entry => 'lib/DigProbe.rakumod', preload => ['DigProbe'],
        provides => { 'DigProbe' => %( source => 'lib/DigProbe.rakumod', precomp => 'precomp/lib/DigProbe.rakumod' ) },
        bins => [%( name => 'tool', source => 'bin/tool' )], precomp-include => 'precomp/lib',
    );
    is %m<schema>, 1, 'schema=1';
    like %m<bundle_id>, /^ 'sha1:'/, 'bundle_id 自动生成';
    is bundle-id(%m), %m<bundle_id>, 'bundle_id 可复算';
    ok validate-manifest(%m, :platform($plat), :source-digest($sd2), :deps-digest($dd1))<ok>,
       '合法 manifest 通过校验（平台 + digest）';
    is bundle-dir-name(%m), 'DigProbe-1.0.0-' ~ $sd2.substr(5, 8), 'bundle 目录名 = pkg-ver-src8';

    my $lin = precomp-platform(:raku<2026.11>, :moar<2026.11>, :backend<moar>, :os<linux>, :arch<x86_64>);
    my $v = validate-manifest(%m, :platform($lin));
    nok $v<ok>, '错误平台 → 拒绝';
    like $v<reason>, /'不匹配'/, '拒绝原因说明平台不匹配';

    my %m2 = %m; %m2<platform> = $plat.clone; %m2<platform><raku> = '2025.01';
    nok validate-manifest(%m2, :platform($plat))<ok>, 'raku 版本不匹配 → 拒绝';
    my %m3 = %m; %m3<platform> = $plat.clone; %m3<platform><backend> = 'jvm';
    nok validate-manifest(%m3, :platform($plat))<ok>, 'backend 不匹配 → 拒绝';
    nok validate-manifest(%m, :platform($plat), :source-digest('sha1:' ~ '0' x 40))<ok>, 'source_digest 不匹配 → 拒绝';
    nok validate-manifest(%m, :platform($plat), :deps-digest('sha1:' ~ '0' x 40))<ok>, 'deps_digest 不匹配 → 拒绝';
    my %tamper = %m; %tamper<version> = '9.9.9';
    nok validate-manifest(%tamper, :platform($plat))<ok>, 'bundle_id 被篡改 → 拒绝';
    nok validate-manifest(%( schema => 2 ))<ok>, '错误 schema → 拒绝';
    nok validate-manifest(%())<ok>, '空 manifest → 拒绝';
    my %nopc = %m; %nopc<precomp_ok> = False; %nopc<precomp_error> = 'boom'; %nopc<bundle_id> = bundle-id(%nopc);
    nok validate-manifest(%nopc, :platform($plat))<ok>, '无预编译产物（precomp_ok=false）→ 拒绝';

    my $bdir = $base.add('bundle-x');
    mkdir-p($bdir);
    nok validate-manifest(%m, :platform($plat), :bundle-dir($bdir))<ok>, 'precomp 文件缺失 → 拒绝';
    mkdir-p($bdir.add('precomp/lib'));
    $bdir.add('precomp/lib/DigProbe.rakumod').spurt('x');
    write-manifest-atomic($bdir.add('manifest.json'), %m);
    ok validate-manifest(%m, :platform($plat), :bundle-dir($bdir))<ok>, 'bundle 文件齐全 → 通过';
    is read-manifest($bdir.add('manifest.json'))<bundle_id>, %m<bundle_id>, '原子写 + 读回一致';
}

# ---------- T2.2 生成 bundle / 复用 / none / 失败不阻断 / GC ----------
{
    my $pkg = mk-pkg('PcOk', 'pc-ok');
    my %meta = from-json($pkg.add('META6.json').slurp);
    my $target = $base.add('tgt1');
    mkdir-p($target.add('site'));
    my @deps = deps-list-for(%meta, ());
    my %r = generate-bundle($target, $pkg, %meta, mode => 'auto', deps => @deps);
    ok %r<precompiled>, 'generate-bundle 成功预编译';
    ok %r<manifest-path>.IO.f, 'manifest.json 落盘';
    ok %r<bundle-dir>.IO.d, 'bundle 目录存在';
    my %m = from-json(%r<manifest-path>.IO.slurp);
    is %m<schema>, 1, '落盘 manifest schema=1';
    ok %m<platform><tag>.contains('win-x64') || %m<platform><tag>.contains('linux-x64'),
       '落盘 manifest 平台 tag 含当前 OS';
    is %m<preload>.List.join(','), 'PcOk', 'manifest preload 来自 raku-pm.precache';
    is %m<entry>, 'lib/PcOk.rakumod', 'manifest entry 保留';
    ok %m<provides><PcOk><precomp>.chars > 0, 'provides.precomp 已填';
    ok %r<bundle-dir>.IO.add(%m<provides><PcOk><precomp>).f, 'provides.precomp 指向存在的文件';
    ok %r<bundle-dir>.IO.add('precomp/lib/.precomp').d, 'bundle 内含 Raku .precomp 缓存';
    ok validate-manifest(%m, :platform(precomp-platform()), :source-digest(%m<source_digest>),
                        :deps-digest(%m<deps_digest>), :bundle-dir(%r<bundle-dir>.IO))<ok>,
       '生成的 manifest 自校验通过';

    my %r2 = generate-bundle($target, $pkg, %meta, mode => 'auto', deps => @deps);
    ok %r2<reused>, '同平台重复安装命中已有 bundle（复用）';
    is %r2<bundle-dir>, %r<bundle-dir>, '复用同一 bundle 目录';
    is %r2<manifest><created_at>, %m<created_at>, '复用不重写 manifest';

    # 错误平台：把 bundle 复制到 linux tag 下，不应被 win 当前平台复用/校验
    my $win-tag = %m<platform><tag>;
    my $lin-tag = $win-tag.subst('win-', 'linux-');
    my $lin-dir = $target.add('precomp').add($lin-tag).add(%r<bundle-dir>.IO.basename);
    mkdir-p($lin-dir.parent);
    copy-tree(%r<bundle-dir>.IO, $lin-dir);
    my %lin-manifest = from-json($lin-dir.add('manifest.json').slurp);
    %lin-manifest<platform><os> = 'linux';
    %lin-manifest<platform><tag> = $lin-tag;
    %lin-manifest<bundle_id> = bundle-id(%lin-manifest);
    nok validate-manifest(%lin-manifest, :platform(precomp-platform()))<ok>,
        '错误平台 tag 下的 bundle 被当前平台拒绝';

    my %rn = generate-bundle($target, $pkg, %meta, mode => 'none', deps => @deps, :force(True));
    ok !%rn<precompiled>, 'mode=none → 不预编译';
    ok %rn<manifest-path>.IO.f, 'mode=none 仍写 manifest（source/provides 字段在）';
    nok %rn<manifest><precomp_ok>, 'mode=none manifest 标 precomp_ok=false';
    nok validate-manifest(%rn<manifest>, :platform(precomp-platform()), :bundle-dir(%rn<bundle-dir>.IO))<ok>,
        '无预编译 manifest 被校验拒绝（Precache 应回退直跑）';

    # 预编译失败（语法错误模块）：只 warning，仍写 manifest，不 die
    my $badpkg = mk-pkg('PcBad', 'pc-bad', :bad(True));
    my %bmeta = from-json($badpkg.add('META6.json').slurp);
    my $tgt-bad = $base.add('tgt-bad');
    mkdir-p($tgt-bad.add('site'));
    my %rb = generate-bundle($tgt-bad, $badpkg, %bmeta, mode => 'auto');
    ok !%rb<precompiled>, '语法错误模块预编译失败但 generate-bundle 不 die';
    ok %rb<warnings>.elems > 0, '失败记录 warning';
    ok %rb<manifest-path>.IO.f, '失败仍写 manifest（precomp_ok=false）';
    nok %rb<manifest><precomp_ok>, '失败 manifest precomp_ok=false';

    # GC：只保留 installed 列表里的 bundle，清理临时目录
    my @installed = (%( name => 'PcOk', version => '1.0.0' ),);
    my $tmpdir = $target.add('precomp').add($win-tag).add('.tmp-orphan');
    mkdir-p($tmpdir);
    my $ghost = $target.add('precomp').add($win-tag).add('Ghost-1.0.0-00000000');
    mkdir-p($ghost);
    %lin-manifest<package> = 'Ghost'; %lin-manifest<bundle_id> = bundle-id(%lin-manifest);
    %lin-manifest<platform> = %m<platform>;
    write-manifest-atomic($ghost.add('manifest.json'), %lin-manifest);
    my @removed = gc-bundles($target, @installed);
    ok @removed.elems >= 1, 'GC 移除孤立 bundle / 临时目录';
    nok $tmpdir.e, 'GC 清掉 .tmp 临时目录';
    nok $ghost.e, 'GC 清掉未在 installed 列表的 Ghost bundle';
    # 当前 PcOk bundle 在 mode=none force 后 manifest precomp_ok=false 但同 key；仍存在，因为 installed 列表保留
    my @left = list-bundles($target);
    ok @left.elems >= 1, 'installed 列表里的 bundle 被保留';
    my $dry = gc-bundles($target, (), :dry(True));
    ok $dry.elems >= 1 && @(list-bundles($target)).elems >= 1, 'GC --dry 只报告不删除';
    my @removed2 = gc-bundles($target, ());
    ok @removed2.elems >= 1, 'GC 空 installed 列表清掉全部';
    is list-bundles($target).elems, 0, 'GC 后无剩余 manifest';
}

done-testing;
