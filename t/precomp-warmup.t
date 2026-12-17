use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use JSON::Fast;
use RakuPM::Precomp;
use RakuPM::Fs;

# t/precomp-warmup.t — raku-pm.precache.warmup / warmup-code：
# plan 透传与校验 + 安装期在目标 CUR::Installation 的 site/precomp 预热缓存。

my $base = $*TMPDIR.add("rakupm-warmup-{$*PID}-" ~ now.floor);
mkdir-p($base);
LEAVE { rm-tree($base) if $base.e; }

my $src = $base.add('src');
mkdir-p($src.add('lib'));
$src.add('lib/WarmPkg.rakumod').spurt(
    "unit module WarmPkg;\nour sub hi() is export \{ 'warm-ok' \}\n", :enc('utf8'));
my %meta = %(
    name => 'WarmPkg', version => '1.0.0', auth => 'demo:test',
    provides => { 'WarmPkg' => 'lib/WarmPkg.rakumod' }, bin => [], depends => {},
    'raku-pm' => %( precache => %(
        entry => 'lib/WarmPkg.rakumod', mode => 'eval',
        warmup => ['WarmPkg', 'Bad Name'],
        'warmup-code' => 'WarmPkg::hi();',
    ) ),
);
$src.add('META6.json').spurt(to-json(%meta, :sorted-keys), :enc('utf8'));

my %plan = plan-precomp($src, %meta, mode => 'none');
is %plan<warmup>.join(','), 'WarmPkg', 'warmup 合法项进入 plan，非法项被忽略';
ok %plan<warnings>.join('|').contains('warmup'), '非法 warmup 项产生 warning';
is %plan<warmup-code>, 'WarmPkg::hi();', 'warmup-code 原样透传';

sub nfiles($d --> Int) {
    return 0 unless $d.d;
    my Int $n = 0;
    for $d.dir -> $e { $n += $e.d ?? nfiles($e) !! 1 }
    $n;
}

my $tgt = $base.add('tgt');
my $site = $tgt.add('site');
mkdir-p($site);
my $repo = CompUnit::Repository::Installation.new(prefix => $site.absolute);
$repo.install(Distribution::Path.new($src, :meta-file($src.add('META6.json'))),
              :force, :precompile(False));

my $pc = $site.add('precomp');
my Int $before = nfiles($pc);
my %wu = warmup-site($tgt, %plan<warmup>, :code(%plan<warmup-code>));
ok %wu<ok>, 'warmup-site 在目标 site 预热成功';
is %wu<warmed>, 1, 'warmed 模块数';
ok nfiles($pc) > $before, 'warmup-site 写入 site/precomp 预编译缓存';

my %bad = warmup-site($tgt, ['No::Such::WarmMod']);
nok %bad<ok>, '不存在的 warmup 模块 → ok=False（不 die）';
ok %bad<warnings>.elems > 0, '失败带 warning';

done-testing;
