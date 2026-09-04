use Test;
use JSON::Fast;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Distribution;
use RakuPM::Store;
use RakuPM::Installer;

# %?RESOURCES 端到端验证：resources/ 目录要被 store 复制、写进 META6.json、
# 由 CUR::Installation 装到 site/ 下 —— 最后用户代码里 %?RESOURCES 才取得到。
# 历史 bug：只复制 lib/ 不复制 resources/，测试阶段（在源码目录跑）看不出来，
# 装完才炸，属于最阴的一类。
#
# 【注意】资源名别放 resources/libraries/ 下做无扩展名文件：
# Rakudo 会把该目录视为 native 库目录，安装时给叶子名自动追加平台扩展
# （libres.bin → 找 libres.bin.dll）。这是 Rakudo CUR 自己的约定，zef 装
# 同款包行为一致，不属于 raku-pm 的 bug —— 这里用普通嵌套目录验证复制链路。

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

# 在目录里递归找一个内容等于 $content 的文件（证明资源物理落到了安装前缀）。
# 「未找到」必须返回【确定的实例】而不是 IO::Path 类型对象 —— 类型对象调 .e
# 直接抛「Invocant must be an object instance」（WSL 上递归未命中时就炸过）。
my $NOT-FOUND = IO::Path.new('___rakupm-not-found___');
sub find-file-with(IO::Path $dir, Str $content --> IO::Path) {
    return $NOT-FOUND unless $dir.d;
    for $dir.dir -> $p {
        return $p if $p.f && ($p.slurp // '') eq $content;
        my $hit = find-file-with($p, $content);
        return $hit if $hit.e;
    }
    $NOT-FOUND
}

my $tmp = $*TMPDIR.add('rakupm-res-' ~ $*PID ~ '-' ~ now.floor);
$tmp.mkdir;
LEAVE { rmrf($tmp) }

# ---------- 造一个带 resources/ 的包 ----------
my $src = $tmp.add('src');
$src.mkdir;
$src.add('lib').mkdir;
$src.add('resources').mkdir;
$src.add('resources').add('native').mkdir;

# 模块导出资源【对象】的读取函数。注意 Distribution::Resource 没有 .e / .f 这类
# 存在性方法（它不是完整 IO::Path），物理存在性由 site/resources/ 扫描断言，
# 这里直接测 .slurp 内容。
$src.add('lib').add('ResDemo.rakumod').spurt(
    'unit module ResDemo;' ~ "\n" ~
    'sub txt-content()    is export { %?RESOURCES<data.txt>.slurp }' ~ "\n" ~
    'sub nested-content() is export { %?RESOURCES<native/libres.bin>.slurp }' ~ "\n");

my $txt = 'hello-resources';
my $bin = 'BINARY-PAYLOAD';
$src.add('resources').add('data.txt').spurt($txt);
$src.add('resources').add('native').add('libres.bin').spurt($bin);

$src.add('META6.json').spurt(to-json({
    name      => 'ResDemo',
    version   => '1.0',
    auth      => 'demo:test',
    provides  => { 'ResDemo' => 'lib/ResDemo.rakumod' },
    resources => ['data.txt', 'native/libres.bin'],
    depends   => {},
}, :sorted-keys));
my $dist = RakuPM::Distribution.from-meta6-file($src.add('META6.json'));

is $dist.resources.sort.join(','), 'data.txt,native/libres.bin',
   '解析出的资源清单与 META6.json 一致';

my $target = $tmp.add('target');
my $store  = RakuPM::Store.new(:root($tmp.add('store')));
my $inst   = RakuPM::Installer.new(:target($target), :store($store));

# ---------- 1. store 入库：resources/ 要真的被复制 ----------
$store.put($dist, $src);
my $stored = $store.path-for('ResDemo', '1.0');
ok $stored.add('resources').add('data.txt').e,       'store 复制了 resources/data.txt';
ok $stored.add('resources').add('native').add('libres.bin').e,
   'store 复制了嵌套的 resources/native/libres.bin';
is $stored.add('resources').add('data.txt').slurp, $txt,
   '复制的资源内容正确';
ok $store.verify('ResDemo', '1.0'),
   '指纹覆盖 resources/ 后校验仍通过';

my %m6 = from-json($stored.add('META6.json').slurp);
is %m6<resources>.sort.join(','), 'data.txt,native/libres.bin',
   'store 的 META6.json 声明了 resources';
nok %m6<resources>.first(*.contains('\\')),
   '资源路径是正斜杠（反斜杠会让 CUR::Installation 拼错）';

# ---------- 2. 安装：site/ 下要有资源的实体 ----------
$inst.install($dist);
is $inst.installed-versions('ResDemo').join(','), '1.0', '安装记录正常';

ok find-file-with($inst.repo-prefix.add('resources'), $txt).e,
   '资源内容真实落在 site/resources/ 下（物理文件存在）';

# ---------- 3. 用户侧：装完后 %?RESOURCES 真的能用 ----------
# 用子进程模拟用户写代码 —— 模块自己用 %?RESOURCES 读资源
sub resource-report(--> Str) {
    my $proc = run('raku', '-I', $inst.raku-lib-spec, '-e',
                   'use ResDemo; print txt-content() ~ "|" ~ nested-content()',
                   :out, :err);
    return '' if $proc.exitcode != 0;
    $proc.out.slurp(:close).trim
}

my $report = resource-report;
is $report, $txt ~ '|' ~ $bin,
   '装完后 %?RESOURCES 能读到 data.txt 与嵌套的 libres.bin 的内容';

# ---------- 4. 卸载后资源随之消失 ----------
$inst.uninstall('ResDemo');
is $inst.list-installed.elems, 0, '卸载后账本为空';
{
    my $proc = run('raku', '-I', $inst.raku-lib-spec, '-e',
                   'use ResDemo; print txt().e.so', :out, :err);
    nok $proc.exitcode == 0, '卸载后 use ResDemo 失败';
}

done-testing;
