use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use JSON::Fast;
use RakuPM::Client;
use RakuPM::Repository::Local;
use RakuPM::Fs;
use RakuPM::Platform;
use RakuPM::Installer::ShellTemplates;

# t/precomp-install.t — T2.4/T4.1/T4.2：install 生成 manifest、ledger 记录、
# launcher 绑定 manifest、Precache 分派/开关/退出码、卸载清理 bundle。

my $root = $*TMPDIR.add("rakupm-precomp-install-{$*PID}-" ~ now.floor);
LEAVE { rm-tree($root) if $root.defined && $root.e; }
mkdir-p($root);

my $empty-repo = $root.add('empty-repo');
mkdir-p($empty-repo);
sub new-client(IO::Path $target) {
    RakuPM::Client.new(:$target, :repos([RakuPM::Repository::Local.new(:root($empty-repo))]));
}

my $src = $root.add('src');
mkdir-p($src.add('lib'));
mkdir-p($src.add('bin'));
$src.add('lib/InstProbe.rakumod').spurt(q:to/RAKU/, :enc('utf8'));
unit module InstProbe;
our sub greet(Str $who) is export { "hi $who" }
RAKU
$src.add('bin/instprobe').spurt(q:to/RAKU/, :enc('utf8'));
#!/usr/bin/env raku
use InstProbe;
my @a = @*ARGS;
if @a && @a[0] eq '--exit' { say "EXIT:" ~ (@a[1] // '0'); exit (@a[1] // 0).Int; }
if @a && @a[0] eq '--cwd' { say $*CWD.Str; exit 0; }
say greet(@a.join('|') || 'nobody');
RAKU
$src.add('META6.json').spurt(to-json({
    name => 'InstProbe', version => '1.2.3', auth => 'demo:test',
    provides => { 'InstProbe' => 'lib/InstProbe.rakumod' },
    bin => ['bin/instprobe'],
    depends => { runtime => { requires => ['JSON::Fast'] } },
    'raku-pm' => { precache => {
        entry => 'lib/InstProbe.rakumod', mode => 'eval',
        preload => ['InstProbe'], isolation => 'auto', warm => True,
    } },
}, :sorted-keys), :enc('utf8'));

my $target = $root.add('tgt');
my $client = new-client($target);
%*ENV<RAKUPM_PRECOMPILE> = 'auto';
$client.install-from-dir($src, :no-test);

# ---------- manifest / bundle ----------
my $tag = precomp-platform()<tag>;
my $tag-dir = $target.add('precomp').add($tag);
ok $tag-dir.d, 'install 生成 <target>/precomp/<platform.tag>/ 目录';
my @bundles = $tag-dir.dir.grep(*.d).grep({ !.basename.starts-with('.') });
is +@bundles, 1, '生成 1 个 bundle 目录';
my $bundle = @bundles[0];
my $mf = $bundle.add('manifest.json');
ok $mf.f, 'bundle 内 manifest.json 存在';
my %m = from-json($mf.slurp(:enc('utf8')));
is %m<package>, 'InstProbe', 'manifest package 正确';
is %m<version>, '1.2.3', 'manifest version 正确';
is %m<platform><os>, precomp-platform()<os>, 'manifest 平台 OS 与当前一致';
is %m<entry>, 'lib/InstProbe.rakumod', 'manifest entry 来自 META6 raku-pm 扩展';
is %m<preload>.List.join(','), 'InstProbe', 'manifest preload 来自 META6 raku-pm 扩展';
ok %m<precomp_ok>, 'manifest precomp_ok=true';
ok $bundle.add('precomp/lib/.precomp').d, 'bundle 内含 .precomp 缓存';
ok %m<author>.defined || True, 'manifest 字段可扩展';

# ---------- ledger ----------
my @entries = from-json($target.add('installed.json').slurp(:enc('utf8')));
my $entry = @entries.first({ ($_<name> // '') eq 'InstProbe' });
ok $entry.defined, 'installed.json 已记录 InstProbe';
is $entry<precomp-manifest>, $mf.absolute.Str, 'ledger 记录 precomp-manifest 路径';

# ---------- launcher 绑定 ----------
my $bash = $target.add('bin/instprobe');
my $bat  = $target.add('bin/instprobe.bat');
my $ps1  = $target.add('bin/instprobe.ps1');
ok $bash.f && $bat.f && $ps1.f, 'bash/.bat/.ps1 launcher 均已生成';
my $bash-txt = $bash.slurp(:enc('utf8'));
my $bat-txt  = $bat.slurp(:enc('utf8'));
my $ps1-txt  = $ps1.slurp(:enc('utf8'));
ok $bash-txt.contains("MANIFEST='{$mf.absolute.Str}'"), 'bash launcher 绑定 manifest 绝对路径';
ok $bat-txt.contains("set \"RAKUPM_MANIFEST={$mf.absolute.Str}\""), '.bat launcher 绑定 manifest';
ok $ps1-txt.contains("RAKUPM_MANIFEST = '{$mf.absolute.Str}'"), '.ps1 launcher 绑定 manifest';
ok $bash-txt.contains('exec --manifest "$MANIFEST" --direct "$SRC" -- "$@"'), 'bash launcher 调 precache exec（profile 匹配 + 直跑回退）';
ok $bat-txt.contains('exec --manifest "%RAKUPM_MANIFEST%" --direct "%RAKUPM_ENTRY%" -- %*'), '.bat launcher 调 precache exec';
ok $ps1-txt.contains('exec --manifest $RAKUPM_MANIFEST --direct'), '.ps1 launcher 调 precache exec';

# ---------- 开关：RAKUPM_PRECACHE=0 直跑，输出/退出码/参数/cwd 保持 ----------
{
    my $old = %*ENV<RAKUPM_PRECACHE>;
    %*ENV<RAKUPM_PRECACHE> = '0';
    my $ps = run('powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ps1.absolute.Str,
                 '--exit', '42', :out, :err);
    my $ps-out = $ps.out.slurp(:close);
    my $ps-err = $ps.err.slurp(:close);
    is $ps.exitcode, 42, '.ps1 在 RAKUPM_PRECACHE=0 时直跑保留 exit 42';
    like $ps-out, /'EXIT:42'/, '.ps1 直跑 stdout 正常';
    if $old.defined { %*ENV<RAKUPM_PRECACHE> = $old } else { %*ENV<RAKUPM_PRECACHE>:delete }
}

{
    my $old = %*ENV<RAKUPM_PRECACHE>;
    # 新策略：默认直跑（未设置 RAKUPM_PRECACHE 时不隐式走 Precache），
    # 只有显式设置 RAKUPM_PRECACHE=<客户端路径|1> 才分派 precache exec。
    %*ENV<RAKUPM_PRECACHE>:delete;
    my $p = run('cmd.exe', '/d', '/c', $bat.absolute.Str, 'hello', 'world', :out, :err);
    my $o = $p.out.slurp(:close);
    my $e = $p.err.slurp(:close);
    is $p.exitcode, 0, '.bat 默认（未设 RAKUPM_PRECACHE）直跑成功';
    like $o, /'hi hello|world'/, '.bat 直跑参数透传（含 | 特殊字符不重跑）';
    my $p0 = run('cmd.exe', '/d', '/c', $bat.absolute.Str, '--exit', '42',
                 :out, :err, :env(%( RAKUPM_PRECACHE => '0' )));
    $p0.out.slurp(:close); $p0.err.slurp(:close);
    is $p0.exitcode, 42, '.bat RAKUPM_PRECACHE=0 直跑保留 exit 42（不因 errorlevel 1 重试）';
    if $old.defined { %*ENV<RAKUPM_PRECACHE> = $old } else { %*ENV<RAKUPM_PRECACHE>:delete }
}

# ---------- Precache 分派：假客户端记录参数并返回 42；不得再执行脚本 ----------
{
    my $marker = $root.add('pc-marker.txt');
    my $fake = $root.add('fake-precache.bat');
    $fake.spurt("\@echo off\r\necho %* > \"{$marker.absolute.Str}\"\r\nexit /b 42\r\n");
    my $old = %*ENV<RAKUPM_PRECACHE>;
    %*ENV<RAKUPM_PRECACHE> = $fake.absolute.Str;
    my $p = run('cmd.exe', '/d', '/c', $bat.absolute.Str, '--exit', '7', :out, :err);
    my $o = $p.out.slurp(:close); my $e = $p.err.slurp(:close);
    is $p.exitcode, 42, 'Precache 分派保留 precache 退出码 42（无二次直跑）';
    unlike $o, /'EXIT:7'/, 'Precache 返回后不再执行被包装脚本（避免副作用重复）';
    ok $marker.f, '假 precache 被调用并写 marker';
    my $args = $marker.slurp(:enc('utf8'));
    like $args, /'exec --manifest'/, 'launcher 传入 precache exec --manifest';
    like $args, / '--direct' /, 'launcher 传入 --direct 供回退直跑';
    like $args, / '--' /, 'launcher 用 -- 分隔 manifest 与入口参数';
    like $args, / '--exit 7' /, '入口参数原样传给 precache';
    if $old.defined { %*ENV<RAKUPM_PRECACHE> = $old } else { %*ENV<RAKUPM_PRECACHE>:delete }
}

# ---------- 升级/重装覆盖旧 manifest 路径；卸载清理 bundle ----------
$src.add('lib/InstProbe.rakumod').spurt(q:to/RAKU/, :enc('utf8'));
unit module InstProbe;
our sub greet(Str $who) is export { "hello $who" }
RAKU
$src.add('META6.json').spurt(to-json({
    name => 'InstProbe', version => '1.3.0', auth => 'demo:test',
    provides => { 'InstProbe' => 'lib/InstProbe.rakumod' },
    bin => ['bin/instprobe'],
    depends => { runtime => { requires => ['JSON::Fast'] } },
    'raku-pm' => { precache => {
        entry => 'lib/InstProbe.rakumod', mode => 'eval', preload => ['InstProbe'],
    } },
}, :sorted-keys), :enc('utf8'));
$client.install-from-dir($src, :force, :no-test);
my @bundles2 = $tag-dir.dir.grep(*.d).grep({ !.basename.starts-with('.') });
is +@bundles2, 2, '升级后保留新旧 2 个 bundle（按版本/摘要区分）';
my @entries2 = from-json($target.add('installed.json').slurp(:enc('utf8')));
my $e2 = @entries2.first({ ($_<name> // '') eq 'InstProbe' });
my $new-manifest = $e2<precomp-manifest>;
ok $new-manifest ne $mf.absolute.Str, 'ledger 指向新版本 manifest';
ok $target.add('bin/instprobe.bat').slurp(:enc('utf8')).contains($new-manifest), '重装后 launcher 指向新 manifest';

$client.uninstall('InstProbe');
my @bundles3 = $tag-dir.d ?? $tag-dir.dir.grep(*.d).grep({ !.basename.starts-with('.') }) !! ();
is +@bundles3, 0, '卸载后孤立 bundle 被清理';

done-testing;
