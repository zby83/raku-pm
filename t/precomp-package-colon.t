use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use JSON::Fast;
use RakuPM::Fs;
use RakuPM::Platform;
use RakuPM::Precomp;

# Regression: package names containing '::' must not leak into temp bundle
# directory names (':' is invalid in Windows paths), and copy/mkdir failures
# must surface as clean errors instead of unhandled Failure DESTROY warnings.

my $root = $*TMPDIR.add("rakupm-precomp-colon-{$*PID}-" ~ now.floor);
LEAVE { rm-tree($root) if $root.defined && $root.e; }
mkdir-p($root);

my $store = $root.add('store');
mkdir-p($store.add('lib/Demo/Colon'));
$store.add('lib/Demo/Colon/Probe.rakumod').spurt(q:to/RAKU/, :enc('utf8'));
unit module Demo::Colon::Probe;
our sub ping is export { 'pong' }
RAKU
my %meta =
    name => 'Demo::Colon::Probe',
    version => '1.0.0',
    auth => 'demo:test',
    provides => { 'Demo::Colon::Probe' => 'lib/Demo/Colon/Probe.rakumod' },
    'raku-pm' => { precache => {
        entry => 'lib/Demo/Colon/Probe.rakumod',
        mode => 'eval',
        preload => ['Demo::Colon::Probe'],
        isolation => 'auto',
    } };
$store.add('META6.json').spurt(to-json(%meta, :sorted-keys), :enc('utf8'));

my $target = $root.add('tgt');
my %r = generate-bundle($target, $store, %meta, mode => 'all');
ok %r<manifest><precomp_ok>, 'precomp_ok=true for package name containing ::';
ok %r<precompiled>, 'precompiled=true';
is +%r<warnings>, 0, 'no bundle warnings: ' ~ (%r<warnings>.raku);
ok %r<bundle-dir>.IO.d, 'bundle directory exists';
unlike %r<bundle-dir>, / '::' /, 'bundle path contains no raw ::';
like %r<bundle-dir>, / 'Demo--Colon--Probe' /, 'bundle dir uses sanitized package name';
ok %r<bundle-dir>.IO.add('precomp/lib/.precomp').d, 'bundle contains .precomp';

my $tag-dir = $target.add('precomp').add(precomp-platform()<tag>);
my @tmp-left = $tag-dir.d ?? $tag-dir.dir.grep({ .basename.starts-with('.tmp-') }) !! ();
is +@tmp-left, 0, 'no .tmp-* directory left behind';

# copy-tree should fail loudly (not via unhandled Failure DESTROY) when the
# destination contains an invalid Windows path component.
if $*DISTRO.is-win {
    my $bad-src = $root.add('bad-src');
    mkdir-p($bad-src);
    $bad-src.add('a.txt').spurt('x');
    my $bad-dest = $root.add('bad-dest');
    my $err = '';
    try {
        copy-tree($bad-src, $bad-dest.add('x:y'));
        CATCH { default { $err = .message } }
    }
    ok $err.chars > 0, 'copy-tree throws a clean error for invalid destination path: ' ~ $err;
    unlike $err, / 'unhandled Failure' /, 'no unhandled Failure leaked';
}

done-testing;
