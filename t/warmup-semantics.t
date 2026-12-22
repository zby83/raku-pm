use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use JSON::Fast;
use RakuPM::Client;
use RakuPM::Installer;
use RakuPM::Receipt;

# t/warmup-semantics.t —— M2 冷安装与 warmup 语义（1.18.0）：
#   · --precompile=none 时安装期预热自动跳过，不写 site/precomp；
#   · --no-warmup / RAKUPM_NO_WARMUP=1 显式关闭预热（即使 --precompile=auto）；
#   · 默认 warm 路径不变（auto + 声明 warmup 仍然预热并写入 site/precomp）；
#   · install JSON 回执 warmup 摘要新增 declared/skipped/skip_reason/skipped_packages。

sub rmrf(IO::Path $p) {
    return unless $p.e;
    if $p.d { rmrf($_) for $p.dir; try { $p.rmdir } }
    else    { try { $p.unlink } }
}
sub nfiles(IO::Path $d --> Int) {
    return 0 unless $d.d;
    my Int $n = 0;
    for $d.dir -> $e { $n += $e.d ?? nfiles($e) !! 1 }
    $n;
}

my $raku := $*EXECUTABLE.Str;
my $lib  := $*PROGRAM.parent.parent.add('lib').absolute.Str;
my $bin  := $*PROGRAM.parent.parent.add('bin/raku-pm.raku').absolute.Str;
my $root = $*TMPDIR.add("rakupm-warmup-sem-{$*PID}-" ~ now.floor);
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
$src.add('lib/WarmPkg.rakumod').spurt("unit module WarmPkg;\nour sub hi() is export \{ 'warm-ok' \}\n", :enc('utf8'));
my %meta = %(
    name => 'WarmPkg', version => '1.0.0', auth => 'demo:test',
    provides => { 'WarmPkg' => 'lib/WarmPkg.rakumod' },
    depends => {},
    'raku-pm' => %( precache => %(
        entry => 'lib/WarmPkg.rakumod', mode => 'eval',
        warmup => ['WarmPkg'], 'warmup-code' => 'WarmPkg::hi();',
    ) ),
);
$src.add('META6.json').spurt(to-json(%meta, :sorted-keys), :enc('utf8'));

sub install-fresh(Str $name, *@flags) {
    my $tgt = $root.add($name);
    my @r = run-cli("--target=$tgt", "--lock-file=$root.add($name ~ '.lock')", 'install', $src.Str, '--no-test', '--json', |@flags);
    my $j = try { from-json(@r[1]) };
    ($tgt, @r[0], $j, @r[2]);
}

# ---- 1) --precompile=none：跳过预热，site/precomp 保持不存在/为空 ----
my ($tgt-none, $rc, $jn, $errn) = install-fresh('tgt-none', '--precompile=none');
is $rc, 0, 'none 安装退出码 0';
ok $jn<ok>, 'none 安装回执 ok=True';
is $jn<precomp_mode>.Str, 'none', '回执 precomp_mode=none';
my %wn = $jn<warmup>.Hash;
is-deeply %wn.keys.sort.List, <declared ok packages requested skip_reason skipped skipped_packages warnings>.List,
    'warmup 摘要字段冻结（含 1.18.0 语义字段）';
nok %wn<requested>, 'none：warmup.requested=False';
ok %wn<declared>, 'none：warmup.declared=True（META6 声明了 warmup）';
ok %wn<skipped>, 'none：warmup.skipped=True';
is %wn<skip_reason>.Str, 'precomp-mode-none', 'none：skip_reason=precomp-mode-none';
is-deeply %wn<packages>.List, ().List, 'none：没有实际预热的包';
is %wn<skipped_packages>.elems, 1, 'none：skipped_packages 列出 1 个跳过项';
is %wn<skipped_packages>[0]<name>.Str, 'WarmPkg', 'none：skipped_packages[0].name';
is %wn<skipped_packages>[0]<reason>.Str, 'precomp-mode-none', 'none：skipped_packages[0].reason';
ok $errn.contains('跳过安装期预热'), 'none：人类日志说明跳过预热';
is nfiles($tgt-none.add('site/precomp')), 0, 'none：site/precomp 无预编译缓存文件';
my @ent-none = RakuPM::Receipt::ledger-entries($tgt-none);
my @hit-none = @ent-none.grep({ (.<name> // '') eq 'WarmPkg' });
is @hit-none.elems, 1, 'none：ledger 记录 1 条 WarmPkg';
ok (@hit-none[0]<warmup-skipped> ~~ Hash), 'none：ledger 记录 warmup-skipped';
is @hit-none[0]<warmup-skipped><reason>.Str, 'precomp-mode-none', 'none：ledger warmup-skipped.reason';
ok !(@hit-none[0]<warmup> ~~ Hash), 'none：ledger 不含实际 warmup 预热记录';

# ---- 2) --no-warmup：即使 --precompile=auto 也不预热、不写 site/precomp ----
my ($tgt-nw, $rc2, $jw, $errw) = install-fresh('tgt-nowarm', '--precompile=auto', '--no-warmup');
is $rc2, 0, '--no-warmup 安装退出码 0';
my %ww = $jw<warmup>.Hash;
nok %ww<requested>, '--no-warmup：warmup.requested=False';
ok %ww<declared>, '--no-warmup：warmup.declared=True';
ok %ww<skipped>, '--no-warmup：warmup.skipped=True';
is %ww<skip_reason>.Str, 'no-warmup-flag', '--no-warmup：skip_reason=no-warmup-flag';
ok $errw.contains('跳过安装期预热'), '--no-warmup：日志说明跳过预热';
is nfiles($tgt-nw.add('site/precomp')), 0, '--no-warmup：site/precomp 无预编译缓存文件';
my @hit-nw = RakuPM::Receipt::ledger-entries($tgt-nw).grep({ (.<name> // '') eq 'WarmPkg' });
is @hit-nw.elems, 1, '--no-warmup：ledger 1 条 WarmPkg';
is (@hit-nw[0]<warmup-skipped><reason> // '').Str, 'no-warmup-flag', '--no-warmup：ledger warmup-skipped.reason';

# ---- 2b) 环境变量 RAKUPM_NO_WARMUP=1 与 --no-warmup 等价（Client/Installer 解析一致） ----
my $old-env = %*ENV<RAKUPM_NO_WARMUP>;
%*ENV<RAKUPM_NO_WARMUP> = '1';
my $cl-env = RakuPM::Client.new(:target($root.add('tgt-env-dry')));
ok $cl-env.installer.no-warmup, 'RAKUPM_NO_WARMUP=1 → Client installer.no-warmup=True';
if $old-env.defined { %*ENV<RAKUPM_NO_WARMUP> = $old-env } else { %*ENV<RAKUPM_NO_WARMUP>:delete }
my $cl-def = RakuPM::Client.new(:target($root.add('tgt-def-dry')));
nok $cl-def.installer.no-warmup, '未设置时默认 no-warmup=False';

# ---- 3) 默认 warm 路径不回归：auto + 声明 warmup ⇒ 仍然预热并写 site/precomp ----
my ($tgt-warm, $rc3, $jww, $errww) = install-fresh('tgt-warm', '--precompile=auto');
is $rc3, 0, 'warm 安装退出码 0';
my %wr = $jww<warmup>.Hash;
ok %wr<requested>, 'warm：warmup.requested=True';
ok %wr<ok>, 'warm：warmup.ok=True';
nok %wr<skipped>.Bool, 'warm：warmup.skipped=False';
is %wr<skip_reason>.Str, '', 'warm：skip_reason 为空';
is %wr<packages>.elems, 1, 'warm：packages 含 1 个包';
is %wr<packages>[0]<name>.Str, 'WarmPkg', 'warm：packages[0].name';
ok %wr<declared>, 'warm：warmup.declared=True';
is-deeply %wr<skipped_packages>.List, ().List, 'warm：skipped_packages 为空';
ok nfiles($tgt-warm.add('site/precomp')) > 0, 'warm：site/precomp 写入预编译缓存（原有行为保留）';
my @hit-w = RakuPM::Receipt::ledger-entries($tgt-warm).grep({ (.<name> // '') eq 'WarmPkg' });
ok (@hit-w[0]<warmup> ~~ Hash), 'warm：ledger 记录 warmup';
ok !(@hit-w[0]<warmup-skipped> ~~ Hash), 'warm：ledger 不残留 warmup-skipped';

# ---- 4) --precompile=none 与 --no-warmup 同时给出：按 precomp-mode-none 记录 ----
my ($tgt-both, $rc4, $jb, $errb) = install-fresh('tgt-both', '--precompile=none', '--no-warmup');
is $rc4, 0, 'none+no-warmup 退出码 0';
is $jb<warmup><skip_reason>.Str, 'precomp-mode-none', 'none 优先于 no-warmup 的 skip_reason';
is nfiles($tgt-both.add('site/precomp')), 0, 'none+no-warmup：site/precomp 为空';

done-testing;
