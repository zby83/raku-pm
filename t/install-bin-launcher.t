use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Client;
use RakuPM::Repository::Local;
use RakuPM::Fs;
use JSON::Fast;

# 「自带 RAKULIB 启动器」对 Raku 脚本 bin 的判定（1.12.x）。
#
# 背景：!is-raku-script 只读 bin 文件前 256 字节、直接 decode('utf-8') ——
# 截断点切开多字节 UTF-8 时抛 "Malformed termination of UTF-8 string"，try 吞掉
# 后误判成「非 Raku 脚本」→ 走了复制路径 → Windows 上敲无扩展名裸脚本弹
# 「你希望如何打开此文件？」（rakuish-notebook 现场实测：首 256 字节切断中文
# 注释即炸）。修法：按首个 \n 截取再 decode（shebang 恒在第一行、纯 ASCII）。
#
# 这里做真安装回归：bin 文件第一行 shebang 后面跟一排「中」（3 字节/字），
# 让字节 256 恰好落在某个「中」的中间 —— 旧实现必炸，新实现必须判成 Raku 脚本
# 并生成启动器（launcher），而不是复制裸脚本。
plan 4;

my $root = $*TMPDIR.add("rakupm-bin-launch-{$*PID}");
LEAVE { rm-tree($root) if $root.defined && $root.e }
mkdir-p($root);

my $empty-repo := $root.add('empty-repo');
mkdir-p($empty-repo);

sub new-client(IO::Path $target, *%extra) {
    RakuPM::Client.new(:$target, :repos([RakuPM::Repository::Local.new(:root($empty-repo))]),
                       |%extra);
}

my $src = $root.add('src');
mkdir-p($src.add('lib'));
mkdir-p($src.add('bin'));

$src.add('lib').add('BinLaunchProbe.rakumod').spurt("unit module BinLaunchProbe;\n");

# shebang(18B) + 80 个「中」(240B) → 总 258B；字节 256 落在第 80 个「中」中间，
# 旧实现 decode 前 256B 必抛 Malformed termination。
my $body := "#!/usr/bin/env raku\n" ~ ("中" x 80) ~ "\nuse BinLaunchProbe;\nsay 'PROBE';\n";
my $bin-src = $src.add('bin').add('bltool');
$bin-src.spurt($body);
ok $bin-src.s > 256, '正控：bin 文件超过 256 字节 —— 字节 256 落在第 79 个「中」的中间（旧实现 decode 前 256B 必抛 Malformed termination）';

$src.add('META6.json').spurt(to-json({
    name      => 'BinLaunchProbe',
    version   => '1.0',
    auth      => 'demo:test',
    provides  => { 'BinLaunchProbe' => 'lib/BinLaunchProbe.rakumod' },
    bin       => ['bin/bltool'],
    depends   => {},
}, :sorted-keys));

my $target = $root.add('tgt');
my $client = new-client($target);
$client.install-from-dir($src, :no-test);

my $installed = $target.add('bin').add('bltool');
ok $installed.e, 'bin/bltool 落进了前缀 bin/';

my $text = $installed.slurp;
ok $text.contains('raku-pm launcher'), '被判成 Raku 脚本 → 生成启动器（不是复制裸脚本）';
nok $text.contains('use BinLaunchProbe'), '启动器内容不是裸脚本（复制品才会带 use）';
