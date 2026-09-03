use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Distribution;
use RakuPM::Version;

plan 11;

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
