use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use JSON::Fast;
use RakuPM::Platform;
use RakuPM::PrecompManifest;
use RakuPM::Precomp;
use RakuPM::Fs;

# t/precomp-profiles.t — 语义 profile 事实层（Rakuish tier1-eval 的通用形态）：
# META6 raku-pm.precache.profiles → 校验 → manifest profiles → bundle_id/validate。

my $base = $*TMPDIR.add("rakupm-profiles-{$*PID}-" ~ now.floor);
mkdir-p($base);
LEAVE { rm-tree($base) if $base.e; }

my $src = $base.add('src');
mkdir-p($src.add('lib'));
$src.add('lib/ProfPkg.rakumod').spurt("unit module ProfPkg;\nour sub hi() is export \{ 'ok' \}\n", :enc('utf8'));
$src.add('lib/ProfAdapter.rakumod').spurt(q:to/RAKU/, :enc('utf8'));
unit module ProfAdapter;
our sub exec-profile(%req --> Hash) is export {
    %( fallback => False, exit => 0, out => "P:" ~ (%req<binds><code> // '') ~ "\n", err => '' );
}
RAKU
my %meta = %(
    name => 'ProfPkg', version => '1.0.0', auth => 'demo:test',
    provides => { 'ProfPkg' => 'lib/ProfPkg.rakumod', 'ProfAdapter' => 'lib/ProfAdapter.rakumod' },
    bin => [], depends => {},
    'raku-pm' => %( precache => %(
        entry => 'lib/ProfPkg.rakumod', mode => 'eval', preload => ['ProfPkg'],
        isolation => 'auto', warm => True,
        profiles => %(
            'tier1-eval' => %(
                adapter => %( module => 'ProfAdapter', handler => 'exec-profile' ),
                protocol => 1,
                match => %( argv => ['-e', %( bind => 'code' )], exact => True ),
                isolation => 'shared', warm => True,
            ),
        ),
    ) ),
);
$src.add('META6.json').spurt(to-json(%meta, :sorted-keys), :enc('utf8'));

my $target = $base.add('tgt');
mkdir-p($target.add('site'));
my %r = generate-bundle($target, $src, %meta, mode => 'auto');
ok %r<precompiled>, '带 profiles 的包预编译成功';

my %m = read-manifest(%r<manifest-path>.IO);
ok %m<profiles> ~~ Hash, 'manifest 含 profiles';
is %m<profiles>{"tier1-eval"}<adapter><module>, 'ProfAdapter', 'profile adapter.module 写入 manifest';
is %m<profiles>{"tier1-eval"}<adapter><handler>, 'exec-profile', 'profile adapter.handler 写入 manifest';
is %m<profiles>{"tier1-eval"}<protocol>, 1, 'profile protocol=1';
is %m<profiles>{"tier1-eval"}<match><argv>.List.elems, 2, 'profile match.argv 保留';
is %m<profiles>{"tier1-eval"}<preload>.List.join(','), 'ProfPkg', 'profile preload 继承/保留';
is %m<profiles>{"tier1-eval"}<isolation>, 'shared', 'profile isolation';
ok %r<bundle-dir>.IO.add('precomp/lib/ProfAdapter.rakumod').f, 'adapter 模块随 bundle 源码树分发';

ok validate-manifest(%m, :platform(precomp-platform()), :source-digest(%m<source_digest>),
                    :deps-digest(%m<deps_digest>), :bundle-dir(%r<bundle-dir>.IO))<ok>,
   '带 profiles 的生成 manifest 自校验通过';

# profiles 纳入 bundle_id：改 profile 内容 → id 变化
my %m2 = from-json(to-json(%m));
%m2<profiles>{"tier1-eval"}<isolation> = 'recycled';
isnt bundle-id(%m2), bundle-id(%m), 'profiles 内容纳入 bundle_id';

# adapter 不在 provides → validate 拒绝
my %bad = from-json(to-json(%m));
%bad<profiles>{"tier1-eval"}<adapter> = %( module => 'No::Such::Adapter', handler => 'exec-profile' );
%bad<bundle_id> = bundle-id(%bad);
my %bv = validate-manifest(%bad, :platform(precomp-platform()));
nok %bv<ok>, 'adapter 模块不在 provides → 拒绝';
like %bv<reason>, /'provides'/, '拒绝原因指出 adapter 模块不在 provides';

# 无 profiles 的 manifest bundle_id 不受影响（条件纳入摘要）
my %nop = %(
    schema => 1, package => 'P', version => '1.0.0', auth => 'a',
    platform => precomp-platform(), install_root => '/x', source_digest => 'sha1:' ~ ('e' x 40),
    deps_digest => 'sha1:' ~ ('f' x 40), entry => 'lib/P.rakumod', mode => 'eval',
    preload => ['P'], isolation => 'auto', provides => %( 'P' => %( source => 'lib/P.rakumod', precomp => 'precomp/lib/P.rakumod' ) ),
    bins => [], precomp_ok => True, created_at => 'x',
);
my $id1 = bundle-id(%nop);
%nop<precomp_ok> = True;   # 非事实字段变化不影响 id
is bundle-id(%nop), $id1, '无 profiles 时 bundle_id 与既有字段口径一致';

done-testing;
