use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use JSON::Fast;
use RakuPM::Distribution;
use RakuPM::Repository::Local;

plan 11;

my $tmp = "./_t-meta6-{$*PID}";
END { for $tmp.IO.dir -> $e { $e.d ?? rm-tree($e) !! $e.unlink }; $tmp.IO.rmdir if $tmp.IO.d }
sub rm-tree(IO::Path $d) { for $d.dir -> $e { $e.d ?? rm-tree($e) !! $e.unlink }; $d.rmdir }

mkdir $tmp;

# ===== META6 解析：provides 是 Hash，depends 是 runtime.requires =====
my $meta6-path = "$tmp/File-Temp/META6.json".IO;
mkdir "$tmp/File-Temp".IO;
$meta6-path.spurt(to-json({
    name        => 'File::Temp',
    version     => '0.0.12',
    auth        => 'zef:raku-community-modules',
    description => 'Create temporary files & directories',
    provides    => { 'File::Temp' => 'lib/File/Temp.rakumod' },
    depends     => {
        runtime => { requires => [
            'File::Directory::Tree:ver<0.2+>:auth<zef:raku-community-modules>',
            'IO::Path',
        ] },
        test => { requires => ['Test'] },
    },
}, :sorted-keys));

my $dist = RakuPM::Distribution.from-meta6-file($meta6-path);
is $dist.name, 'File::Temp', 'name';
is $dist.version, '0.0.12', 'version';
is $dist.auth, 'zef:raku-community-modules', 'auth';
is $dist.provides.elems, 1, 'provides 平铺为模块名列表';
ok $dist.provides-module('File::Temp'), 'provides-module 命中';
is $dist.depends.keys.sort.join(','),
   'File::Directory::Tree,IO::Path',
   'depends 平铺为 name => constraint';
is $dist.depends<File::Directory::Tree>, '0.2+',
   'ver<> 内约束被正确提取';
is $dist.depends<IO::Path>, '*', '无约束默认为 *';

# ===== Local repo 同时识别 META6.json =====
my $file-temp-dir = $meta6-path.parent;
$file-temp-dir.add('lib/File').mkdir;
$file-temp-dir.add('lib/File/Temp.rakumod').spurt("unit module File::Temp;\n");

my $repo = RakuPM::Repository::Local.new(:root($tmp.IO));
my @names = $repo.all-distributions;
is @names.elems, 1, 'Local repo 识别 META6.json';
is @names[0], 'File::Temp', '发行版名字取自 META6';

# ===== 旧版 META.json 仍能工作（回归） =====
mkdir "$tmp/JSON-legacy";
"$tmp/JSON-legacy/META.json".IO.spurt(to-json({
    name    => 'JSON',
    version => '1.0.0',
    auth    => 'demo:raku',
    provides => ['JSON'],
    depends => {},
}, :sorted-keys));

$repo = RakuPM::Repository::Local.new(:root($tmp.IO));
my @names2 = $repo.all-distributions.sort;
is @names2.join(','), 'File::Temp,JSON',
   '同一目录下 META6.json 与 META.json 同时被识别';