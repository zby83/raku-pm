use Test;
use JSON::Fast;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Distribution;
use RakuPM::Store;
use RakuPM::Repository::Local;
use RakuPM::Client;

# 两个 bug 的回归：
#   1. bin 字段不被 CUR::Installation 自动处理 → $!target/bin/ 应当出现 wrapper；
#   2. installed-versions 字符串字典序排序 → 多版本装好后激活版本错了
#      （0.13.0 < 0.9.2 因为 '1' < '9'）。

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

my $tmp = $*TMPDIR.add('rakupm-bin-sort-' ~ $*PID ~ '-' ~ now.floor);
$tmp.mkdir;
LEAVE { rmrf($tmp) }

# ---------- 1. bin 字段被处理 ----------
{
    my $client = RakuPM::Client.new(
        :target($tmp.add('bin-target')),
        :repos([RakuPM::Repository::Local.new(:root($tmp.add('empty-repo-b').mkdir))]),
    );
    my $src = $tmp.add('b-src').mkdir;
    $src.add('lib').mkdir;
    $src.add('lib').add('BMod.rakumod').spurt('unit module BMod;');
    $src.add('bin').mkdir;
    # 关键：脚本第一行是 shebang —— 装好后作为可执行命令能找到 raku 解释器
    $src.add('bin').add('mytool.raku').spurt(
        "#!/usr/bin/env raku\n" ~
        "use BMod;\n" ~
        "say \"mytool ran\";\n");
    $src.add('META6.json').spurt(to-json({
        name => 'BMod', version => '0.1', auth => 'demo',
        provides => { BMod => 'lib/BMod.rakumod' },
        bin => ['bin/mytool.raku'],
        depends => {},
    }, :sorted-keys));

    $client.install-from-dir($src, :no-test);

    my $bin-dir = $client.target.add('bin');
    ok $bin-dir.d, 'target/bin/ 创建出来了';

    my $wrapper = $bin-dir.add('mytool');
    ok ($wrapper.e || $wrapper.l),
       'mytool wrapper 出现（POSIX 软链或实际文件）';
    # 源脚本有 shebang
    my $read-back = $wrapper.l ?? $wrapper.resolve.Str.IO.slurp !! $wrapper.slurp;
    ok $read-back.contains('#!/usr/bin/env raku'),
       'wrapper 内容包含 shebang（无论软链还是复制）';
    ok $read-back.contains('say "mytool ran"'),
       'wrapper 内容是原脚本';

    # 没 bin 字段的发行版不应创建 wrapper 或破坏 bin/ 目录
    my $src-nobin = $tmp.add('nb-src').mkdir;
    $src-nobin.add('lib').mkdir;
    $src-nobin.add('lib').add('NoBin.rakumod').spurt('unit module NoBin;');
    $src-nobin.add('META6.json').spurt(to-json({
        name => 'NoBin', version => '1.0', auth => 'demo',
        provides => { NoBin => 'lib/NoBin.rakumod' },
        depends => {},
    }, :sorted-keys));
    $client.install-from-dir($src-nobin, :no-test);
    ok $bin-dir.d, '无 bin 字段时 bin/ 还在（不要被清空）';
    nok $bin-dir.add('nobin').e, '无 bin 字段时不应创建 wrapper';
}

# ---------- 2. installed-versions 按 semver 排序 ----------
# 关键案例：0.9.2 与 0.13.0 —— 字符串字典序里 0.13.0 < 0.9.2（'1' < '9'），
# 旧 sort 取到的「最高」是 0.9.2，是错的。
{
    my $client = RakuPM::Client.new(
        :target($tmp.add('sort-target')),
        :repos([RakuPM::Repository::Local.new(:root($tmp.add('empty-repo-s').mkdir))]),
    );
    my $src = $tmp.add('s-src').mkdir;
    $src.add('lib').mkdir;
    $src.add('lib').add('SortProbe.rakumod').spurt('unit module SortProbe;');
    $src.add('META6.json').spurt(to-json({
        name => 'SortProbe', version => '0.9.2', auth => 'demo',
        provides => { SortProbe => 'lib/SortProbe.rakumod' },
        depends => {},
    }, :sorted-keys));
    $client.install-from-dir($src, :no-test);

    my @vs = $client.installer.installed-versions('SortProbe');
    is-deeply @vs, ['0.9.2'], '单版本：装 0.9.2';

    # 手工往账本里塞一个 0.13.0，模拟「已装 0.9.2、又装了一个新版本」
    my $json-path = $client.target.add('installed.json');
    my @list = from-json($json-path.slurp);
    my $entry = @list.first({ $_<name> eq 'SortProbe' });
    $entry<version> = '0.13.0';
    $entry<versions> = ['0.9.2', '0.13.0'];
    $json-path.spurt(to-json(@list, :sorted-keys));

    @vs = $client.installer.installed-versions('SortProbe');
    is-deeply @vs, ['0.9.2', '0.13.0'], '两版本按 semver 升序，不是字典序';

    is $client.installer.installed-version('SortProbe'), '0.13.0',
       '激活版本 = 最高版本（0.13.0，不是字典序里的 0.9.2）';

    # 再加一个更新版 1.0.0，确认三版本排序正确
    @list = from-json($json-path.slurp);
    $entry = @list.first({ $_<name> eq 'SortProbe' });
    $entry<version> = '1.0.0';
    $entry<versions> = ['0.9.2', '0.13.0', '1.0.0'];
    $json-path.spurt(to-json(@list, :sorted-keys));

    @vs = $client.installer.installed-versions('SortProbe');
    is-deeply @vs, ['0.9.2', '0.13.0', '1.0.0'], '三版本升序';
    is $client.installer.installed-version('SortProbe'), '1.0.0',
       '激活版本 = 最高 1.0.0';

    # 字符串字典序里 1.0.0 > 0.13.0 是 True，但 0.13.0 > 0.9.2 在字典序是 False；
    # semver 排序下三者的真正顺序是 0.9.2 < 0.13.0 < 1.0.0，旧 sort 会排成
    # 0.13.0 < 0.9.2 < 1.0.0 把 0.13.0 错当成「最低」。
}

done-testing;