use Test;
use JSON::Fast;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Distribution;
use RakuPM::Version;

plan 18;

# ===== 数组形式 depends（真实生态里大量存在，曾因只处理 runtime.requires 而丢失）=====
my %d-array = RakuPM::Distribution.normalize-dependencies(
    [ "MIME::Base64", "File::Directory::Tree:ver<0.2+>:auth<zef:raku-community-modules>" ]
);
is %d-array.keys.sort.join(','), 'File::Directory::Tree,MIME::Base64',
   '数组形式：所有元素都被展开';
is %d-array<MIME::Base64>, '*', '数组元素无约束默认为 *';
is %d-array<File::Directory::Tree>, '0.2+', '数组元素内 :ver<0.2+> 被提取';

# ===== 数组内 Hash 元素（{ :name, :ver } 写法）=====
my %d-hash = RakuPM::Distribution.normalize-dependencies(
    [ { name => 'JSON::Fast', ver => '0.10' }, { name => 'Foo', auth => 'zef:x' } ]
);
is %d-hash<JSON::Fast>, '0.10', '数组内 Hash 元素：ver 被提取';
is %d-hash<Foo>, '*', '数组内 Hash 元素：仅 auth 时约束为 *';

# ===== 平铺 Hash 形式（META.json 风格）=====
my %d-flat = RakuPM::Distribution.normalize-dependencies(
    { "Foo::Bar" => "1.0", "Baz" => "*" }
);
is %d-flat<Foo::Bar>, '1.0', '平铺 Hash：约束保留';
is %d-flat<Baz>, '*', '平铺 Hash：通配符';

# ===== 分阶段结构只取 runtime（构建/测试依赖不计入安装依赖树）=====
my %d-phase = RakuPM::Distribution.normalize-dependencies(
    {
        runtime => { requires => ['A'] },
        test    => { requires => ['Test'] },
        build   => { requires => ['B'] },
    }
);
is %d-phase.keys.sort.join(','), 'A', '分阶段：只取 runtime.requires';

# ===== 版本约束 "0.2+"（at-least）=====
ok RakuPM::Version.from-string('0.3').satisfies('0.2+'),  '0.2+ 满足 0.3';
ok RakuPM::Version.from-string('0.2').satisfies('0.2+'),  '0.2+ 满足 0.2';
nok RakuPM::Version.from-string('0.1').satisfies('0.2+'), '0.2+ 不满足 0.1';

# ===== :from<native> 标记（DB::SQLite 之类的包需要系统库 libsqlite3）=====
# 不当 Raku 模块去查仓库，而是收集到 native-libs 列表里提示用户。
my %d-native = RakuPM::Distribution.normalize-dependencies(
    [ 'JSON::Fast', 'sqlite3:from<native>', 'libffi:from<native>', 'DB' ]
);
is %d-native.keys.sort.join(','), 'DB,JSON::Fast',
   'native 依赖被排除出 raku 依赖表';
my ($d-h, $native) = RakuPM::Distribution.normalize-dependencies-and-native-libs(
    [ 'JSON::Fast', 'sqlite3:from<native>', 'libffi:from<native>', 'DB' ]
);
is $native.sort.join(','), 'libffi,sqlite3',
   'native 依赖按出现顺序去重收集到 native-libs';

# ===== Hash 形式里的 :from<native>（{ from => "native" } 字段）=====
my ($d-h2, $native2) = RakuPM::Distribution.normalize-dependencies-and-native-libs(
    [ { name => 'Foo' }, { name => 'bar', from => 'native' } ]
);
is $d-h2.keys.sort.join(','), 'Foo', 'Hash 形式：普通依赖进入 raku 依赖';
is $native2, ('bar',), 'Hash 形式：from<native> 进入 native-libs';

# ===== 发行版对象暴露 native-libs =====
my $tmpd = $*TMPDIR.add('rakupm-native-test-' ~ $*PID ~ '-' ~ now.floor).mkdir;
my $meta = $tmpd.add('META6.json');
$meta.spurt(to-json({
    name     => 'DB::SQLite',
    version  => '0.7',
    auth     => 'cpan:CTILMES',
    provides => { 'DB::SQLite' => 'lib/DB/SQLite.rakumod' },
    depends  => {
        runtime => { requires => [
            'BitEnum', 'DB',
            'NativeLibs:ver<0.0.7+>:auth<github:salortiz>',
            'sqlite3:from<native>',
        ] }
    },
}, :sorted-keys));
my $dist = RakuPM::Distribution.from-meta6-file($meta);
is $dist.native-libs.sort.join(','), 'sqlite3', '发行版对象可读出 native-libs';
my $has-raku = $dist.depends<DB>.defined && $dist.depends<BitEnum>.defined;
ok $has-raku, 'raku 依赖仍正确解析';
nok $dist.depends<sqlite3>.defined, 'sqlite3 不在 raku 依赖里';

# 用 LEAVE 块清理临时目录，异常路径也能跑。
# 顺序必须是「先删文件，再删目录」—— Windows 上 .rmdir 在非空目录上静默失败，
# 留下垃圾会让 zef install 的退出清理（[FAIL] Failed to remove the directory …）
# 把整个测试套件判失败，但本地 `raku -I lib t/depends.t` 单独跑看不出来。
LEAVE {
    try { $meta.unlink if $meta.e }
    try { $tmpd.rmdir if $tmpd.d }
}
