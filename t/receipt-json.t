use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use JSON::Fast;

# t/receipt-json.t —— raku-pm install/precomp --json 机器回执（raku-pm/install、raku-pm/precomp v1）。

sub rmrf(IO::Path $p) {
    return unless $p.e;
    if $p.d { rmrf($_) for $p.dir; try { $p.rmdir } }
    else    { try { $p.unlink } }
}

my $raku := $*EXECUTABLE.Str;
my $lib  := $*PROGRAM.parent.parent.add('lib').absolute.Str;
my $bin  := $*PROGRAM.parent.parent.add('bin/raku-pm.raku').absolute.Str;
my $root = $*TMPDIR.add("rakupm-receipt-json-{$*PID}-" ~ now.floor);
$root.mkdir(:parents);
LEAVE { rmrf($root) unless %*ENV<RAKUPM_TEST_KEEP> }

sub run-cli(*@args) {
    my $p = run($raku, "-I$lib", $bin, |@args, :out, :err, :cwd($root.Str));
    my Str $out := $p.out.slurp(:close);
    my Str $err := $p.err.slurp(:close);
    ($p.exitcode, $out, $err)
}

my $src = $root.add('src');
$src.add('lib').mkdir(:parents);
$src.add('lib/JsonProbe.rakumod').spurt(q:to/RAKU/, :enc('utf8'));
unit module JsonProbe;
our sub hi() is export { 'ok' }
RAKU
$src.add('META6.json').spurt(to-json(%(
    name => 'JsonProbe', version => '0.1.0', auth => 'demo:test',
    provides => %( 'JsonProbe' => 'lib/JsonProbe.rakumod' ),
    bin => [], depends => %(),
    'raku-pm' => %( precache => %(
        entry => 'lib/JsonProbe.rakumod', mode => 'eval',
        warmup => [ 'JsonProbe' ], 'warmup-code' => 'JsonProbe::hi();',
    ) ),
), :sorted-keys), :enc('utf8'));

my $target = $root.add('target');
my $lock := $root.add('raku-pm.lock');

# ---------- install --json ----------
my ($code, $out, $err) = run-cli('--target=' ~ $target.Str, '--lock-file=' ~ $lock.Str,
    'install', $src.Str, '--no-test', '--json');
is $code, 0, 'install --json exit 0';
ok $out.trim.starts-with('{'), 'install --json stdout 是纯 JSON（进度走 stderr）';
ok $err.contains('JsonProbe'), 'install --json 人类进度仍在 stderr';
my $j = try { from-json($out) };
ok $j ~~ Hash, 'install --json 输出合法 JSON 对象';
is $j<schema>, 'raku-pm/install', 'install receipt schema=raku-pm/install';
is $j<schema_version>, 1, 'install receipt schema_version=1';
is $j<command>, 'install', 'install receipt command=install';
ok $j<ok>, 'install receipt ok=true';
is $j<exit_code>, 0, 'install receipt exit_code=0';
is $j<error>, '', 'install receipt error 为空';
is $j<tool><name>, 'RakuPM', 'install receipt tool.name=RakuPM';
ok $j<tool><version>.chars > 0, 'install receipt tool.version';
is $j<target>, $target.absolute.Str, 'install receipt target 绝对路径';
ok $j<duration_s> > 0, 'install receipt duration_s > 0';
ok !$j<dry_run>, 'install receipt dry_run=false';
ok $j<no_test>, 'install receipt no_test=true';
ok $j<installed>.elems >= 1, 'install receipt installed 非空';
ok $j<installed>.first({ (.<name> // '') eq 'JsonProbe' && (.<version> // '') eq '0.1.0' }).defined,
    'install receipt installed 含 JsonProbe 0.1.0';
ok $j<installed_changed>.first({ (.<name> // '') eq 'JsonProbe' }).defined,
    'install receipt installed_changed 含 JsonProbe';
ok $j<bundles>.elems >= 1, 'install receipt bundles 非空';
is $j<bundles>[0]<package>, 'JsonProbe', 'install receipt bundle package';
is $j<bundles>[0]<version>, '0.1.0', 'install receipt bundle version';
ok $j<bundles>[0]<precomp_ok>, 'install receipt bundle precomp_ok=true';
is $j<warmup><requested>, True, 'install receipt warmup.requested=true';
ok $j<warmup><ok>, 'install receipt warmup.ok=true';
is $j<warmup><packages>.elems, 1, 'install receipt warmup.packages=1';
is $j<warmup><packages>[0]<name>, 'JsonProbe', 'install receipt warmup package name';
is $j<warmup><packages>[0]<warmed>, 1, 'install receipt warmup warmed=1';
is $j<warmup><packages>[0]<modules>[0], 'JsonProbe', 'install receipt warmup modules';
is $j<warmup><packages>[0]<code>, 'JsonProbe::hi();', 'install receipt warmup code';
ok $j<warmup><packages>[0]<ok>, 'install receipt warmup package ok';
{
    my $led := $target.add('installed.json');
    ok $led.e, 'installed.json 存在';
    my @entries := from-json($led.slurp(:enc('utf8')));
    my $ent := @entries.first({ (.<name> // '') eq 'JsonProbe' });
    ok $ent.defined, 'ledger 记录 JsonProbe';
    ok $ent<warmup> ~~ Hash, 'ledger 记录 warmup 回执';
    ok $ent<warmup><ok>, 'ledger warmup.ok=true';
    is $ent<warmup><warmed>, 1, 'ledger warmup.warmed=1';
    is $ent<warmup><modules>[0], 'JsonProbe', 'ledger warmup.modules';
}

# ---------- precomp --json ----------
{
    my ($code, $out, $err) = run-cli('--target=' ~ $target.Str,
        'precomp', 'JsonProbe', '--mode=auto', '--force', '--json');
    is $code, 0, 'precomp --json exit 0';
    ok $out.trim.starts-with('{'), 'precomp --json stdout 是纯 JSON';
    my $pj := try { from-json($out) };
    ok $pj ~~ Hash, 'precomp --json 输出合法 JSON';
    is $pj<schema>, 'raku-pm/precomp', 'precomp receipt schema=raku-pm/precomp';
    is $pj<schema_version>, 1, 'precomp receipt schema_version=1';
    is $pj<command>, 'precomp', 'precomp receipt command=precomp';
    ok $pj<ok>, 'precomp receipt ok=true';
    is $pj<exit_code>, 0, 'precomp receipt exit_code=0';
    is $pj<mode>, 'auto', 'precomp receipt mode=auto';
    ok $pj<force>, 'precomp receipt force=true';
    is $pj<ok_count>, 1, 'precomp receipt ok_count=1';
    is $pj<failed_count>, 0, 'precomp receipt failed_count=0';
    is $pj<results>.elems, 1, 'precomp receipt results=1';
    is $pj<results>[0]<name>, 'JsonProbe', 'precomp result name';
    ok $pj<results>[0]<precompiled>, 'precomp result precompiled=true';
    is $pj<results>[0]<warmup><modules>[0], 'JsonProbe', 'precomp result warmup plan retained';
    ok $pj<bundles>.elems >= 1, 'precomp receipt bundles 非空';
    ok $pj<warmup><requested>, 'precomp receipt warmup requested from ledger';
    ok $pj<warmup><ok>, 'precomp receipt warmup ok from ledger';
}

# ---------- dry-run 回执 ----------
{
    my $t2 = $root.add('target-dry');
    my ($code, $out, $err) = run-cli('--target=' ~ $t2.Str, '--lock-file=' ~ $lock.Str,
        'install', $src.Str, '--no-test', '--dry', '--json');
    is $code, 0, 'install --dry --json exit 0';
    my $dj := try { from-json($out) };
    ok $dj ~~ Hash && $dj<ok>, 'dry-run receipt ok=true';
    is $dj<schema>, 'raku-pm/install', 'dry-run receipt schema';
    ok $dj<dry_run>, 'dry-run receipt dry_run=true';
    is $dj<installed_changed>.elems, 0, 'dry-run receipt installed_changed=0';
    nok $dj<warmup><requested>, 'dry-run receipt warmup not requested';
    nok $t2.add('installed.json').e, 'dry-run 未写 installed.json';
}

# ---------- 失败回执 ----------
{
    my ($code, $out, $err) = run-cli('--target=' ~ $target.Str, '--lock-file=' ~ $lock.Str,
        'install', './no-such-package', '--no-test', '--json');
    isnt $code, 0, 'install 失败 --json 非零退出';
    ok $out.trim.starts-with('{'), 'install 失败 --json stdout 仍是 JSON';
    my $fj := try { from-json($out) };
    ok $fj ~~ Hash, '失败回执是合法 JSON';
    is $fj<schema>, 'raku-pm/install', '失败回执 schema';
    nok $fj<ok>, '失败回执 ok=false';
    is $fj<exit_code>, 1, '失败回执 exit_code=1';
    ok $fj<error>.chars > 0, '失败回执 error 非空';
    ok $err.chars > 0, '失败 --json 错误信息走 stderr';
}

done-testing;
