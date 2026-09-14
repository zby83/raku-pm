# RakuPM::Author — 生产侧（作者侧）操作：面向【当前这个发行版目录】
#
# 消费侧（RakuPM::Client）管「装什么、装到哪」，持有 target / store / installer
# 这些「安装目标」状态；本类管「我这个包本身」：从磁盘上的一个发行版目录出发，
# 维护它自己的元数据（META6.json）。
#
# 为什么不塞进 Client：Client 是消费侧编排器，作者侧操作与安装目标无关，
# 不该为了改一个 META6.json 去初始化整条消费侧模块图，也不该被卷进写锁。
# 两者生命周期不同，分开更清楚（见 README「已实现 vs 待实现」的生产侧一节）。
#
# 为什么用类方法而不是实例：这些操作没有状态可持有，入参就是那个目录。
# new 已实现；后续 check / build / dist / bump / publish 都会落在本类。
use RakuPM::Distribution;
use JSON::Fast;

unit class RakuPM::Author;

# raku-pm refresh [路径] —— 以【磁盘】为准重建发行版 META6.json 的 provides。
#
# 解决什么问题：往 lib/ 里加了新模块、或改了模块文件名之后，META6.json 的
# provides（模块名 => 相对路径）就与磁盘不一致了。手工维护极易漏，而 provides
# 一旦不对，装出来的包就 `use` 不到 —— 属于「本地看着没事、别人装了就错」的坑。
# 这是作者侧的高频操作，等价于 mi6 的 `mi6 build`（AutoScanPackages 那部分）。
#
# 语义边界（刻意保守，只做能由磁盘唯一推导的事）：
#   · 只动 provides —— 它完全可由 lib/ 推导出来；
#   · resources / bin 不做增删：前者靠显式声明管理（mi6 的做法是 `fez resource`
#     单管，不在 build 里自动扫），后者的值是「路径数组」、无法从磁盘唯一确定；
#   · 其余字段（name / version / auth / depends / tags / source-url …）原样保留；
#   · 声明里有、磁盘上没有的模块会被剔除（写了也装不上）；
#   · 磁盘上有、声明里没有的模块会被加入（这正是本命令的价值）。
#
# :$dry 只打印将要发生的改动，不写文件。
method refresh(IO::Path $root, Bool :$dry = False --> Nil) {
    my $dir       = ($root // '.').IO.absolute.IO;
    my $meta-file = $dir.add('META6.json');

    # 注意用 .e 判存在：IO::Path.d 对不存在的路径会抛 X::IO::DoesNotExist
    unless $dir.e && $dir.d {
        die "目录不存在：{$dir}";
    }
    unless $meta-file.e {
        die "{$dir} 里没有 META6.json —— refresh 是【重建已有发行版】的元数据，"
          ~ "不负责创建发行版。要新建发行版请用 `raku-pm new <模块名>`，"
          ~ "它会生成 META6.json + lib/ + t/ + Changes 等骨架。";
    }

    my $parsed = try from-json($meta-file.slurp);
    # 与 from-meta-file 同款守卫：JSON::Fast 对坏输入返回未定义 Any（不抛、非 Failure），
    # 而顶层若是数组，`my %h = $array` 会在赋值那一刻抛 Odd number of elements。
    ($parsed ~~ Failure || ! $parsed.defined || !($parsed ~~ Associative))
        and die "META6.json 不是有效的 JSON 对象：{$meta-file}";
    my %meta = $parsed;

    # 以磁盘为准：扫 lib/ 反推模块名 → 映射成 provides 需要的相对路径
    my $mods         = RakuPM::Distribution.scan-provides($dir);
    my %new-provides = RakuPM::Distribution.provides-with-paths($dir, $mods);
    my $new-mods     = %new-provides.keys.sort.List;
    my $old-mods     = RakuPM::Distribution.normalize-provides(%meta<provides>);

    my $added   = $new-mods.grep(-> $m { !($m (elem) $old-mods) }).sort.List;
    my $removed = $old-mods.unique.sort.grep(-> $m { !(%new-provides{$m}:exists) }).List;

    say "==> 重建 META6.json 的 provides：{$dir}";
    say "    磁盘 lib/ 下扫到 {$new-mods.elems} 个模块";
    # 注意 `.list`：`for $scalarVar` 对【任何】容器值（List / Array / Seq）
    # 都只迭代一次（把整个值当单个元素），只有 `@` 数组变量才逐元素。
    # 所以这里必须显式 `.list`，否则三个模块会挤在一行输出。
    if $added.elems {
        say "  · 加入（磁盘上有、声明里没有）：";
        for $added.list -> $m { say "      + {$m}" }
    }
    if $removed.elems {
        say "  · 剔除（声明里有、磁盘上没有，写了也装不上）：";
        for $removed.list -> $m { say "      - {$m}" }
    }

    # 「有没有变」看结果的 JSON，而不是只看模块名集合：模块名没变但扩展名从
    # .pm6 换成 .rakumod（路径变了）也算变。没变就不写文件（别白改 mtime）。
    my $changed = to-json((%meta<provides> // %()), :sorted-keys)
               ne to-json(%new-provides, :sorted-keys);
    unless $changed {
        say "  · 已与现有 provides 一致，未改动文件";
        return;
    }

    if $dry {
        say "  （--dry：仅预览，未写入任何文件）";
        return;
    }

    %meta<provides> = %new-provides;
    $meta-file.spurt(to-json(%meta, :sorted-keys));
    say "  ✓ 已更新 {$meta-file}";
}

# raku-pm new <模块名> [--into=目录] [--auth=...] [--version=X] [--with-readme]
#              [--bin=<可执行名>] [--force] [--dry]
#   —— 作者侧起点：在当前位置创建一个【全新】发行版骨架。与安装目标无关，
#   不构造 Client、不进写锁（跟 refresh 一个待遇）。
#
# 生成物：
#   <dist-dir>/META6.json           name/version/auth/api/provides/depends/test-depends/bin
#   <dist-dir>/lib/<...>.rakumod    主模块占位（unit module + 一个 our sub 冒烟）
#   <dist-dir>/t/01-basic.rakutest  use-ok 冒烟测试
#   <dist-dir>/Changes              初始版本头
#   <dist-dir>/.gitignore           忽略 .precomp
#   <dist-dir>/README.md            占位（仅 --with-readme）
#   <dist-dir>/bin/<x>.raku         可执行（仅 --bin=<x>），META6 的 bin 同步含之
#
# 目录名默认 = 模块名里 :: → -（mi6 惯例）；--into=<路径> 显式指定（. = 当前目录）。
# 目标目录若存在且非空、又没 --force，直接报错，绝不静默覆盖用户已有文件
# （--force 只覆盖我们生成的这些同名脚手架文件，不删用户其他文件）。
method scaffold(Str $name,
                IO::Path :$into,
                Str :$auth,
                Str :$version,
                Bool :$with-readme = False,
                Str :$bin,
                Bool :$force = False,
                Bool :$dry = False --> Nil) {
    # 模块名合法性：Foo 或 Foo::Bar::Baz（每段必须以字母/下划线开头）
    unless $name ~~ /^ <[A..Za..z_]> <[A..Za..z0..9_]>* ( '::' <[A..Za..z_]> <[A..Za..z0..9_]>* )* $/ {
        die "非法的模块名：$name（应为 Foo 或 Foo::Bar 形式，每段以字母/下划线开头）";
    }

    # auth 默认顺序：显式 --auth > 环境变量 RAKUPM_AUTHOR_AUTH > 项目作者惯例
    my $auth-final = ($auth.defined && $auth.trim.chars)
        ?? $auth.trim
        !! (%*ENV<RAKUPM_AUTHOR_AUTH> // 'gitee:skyter10086');
    my $version-final = ($version.defined && $version.trim.chars)
        ?? $version.trim
        !! '0.1.0';

    # 目标目录：--into 优先，否则模块名 :: → -
    my $dist-dir = ($into.defined && $into.Str.trim.chars)
        ?? $into.IO
        !! $name.subst('::', '-', :g).IO;
    $dist-dir = $dist-dir.absolute.IO;

    # 冲突：目录存在且顶层非空，没 --force 就拒（避免覆盖用户已有文件）
    if $dist-dir.e && $dist-dir.d && !$force {
        my $has = ?$dist-dir.dir.first(*.defined);   # 顶层有内容即算非空（.dir 默认不含 . / ..）
        if $has {
            die "目标目录非空：{$dist-dir}（用 --force 覆盖同名脚手架文件）";
        }
    }

    # 主模块相对路径：lib/<段>/<段>.rakumod
    my $mod-rel = 'lib/' ~ $name.split('::').join('/') ~ '.rakumod';

    # 作者名：从 auth 的 ':' 后取（gitee:skyter10086 → skyter10086）；auth 空则空数组
    my @authors = $auth-final.chars
        ?? [ ($auth-final.split(':', 2))[1] // $auth-final ]
        !! [];

    my %meta = %(
        name        => $name,
        version     => $version-final,
        auth        => $auth-final,
        api         => '1',
        description => "TODO: describe {$name}",
        authors     => @authors,
        license     => 'Artistic-2.0',
        raku        => '6.d',
        provides    => { $name => $mod-rel },
        depends     => %(
            runtime => %(
                requires => [],
            ),
        ),
        test-depends => ['Test'],
    );

    # 文件计划：相对路径 => 内容
    my %plan = %(
        $mod-rel => "unit module {$name};\n\nour sub hello(--> Str) \{\n    \"Hello from {$name}\"\n\}\n",
        't/01-basic.rakutest' => "use Test;\nuse-ok '{$name}';\ndone-testing;\n",
        'Changes' => "# Change log for {$name}\n\n## {$version-final}\n\n- Initial release.\n",
        '.gitignore' => "# Rakudo precompiled bytecode\n.precomp/\n",
    );
    if $bin.defined && $bin.trim.chars {
        my $bn = $bin.trim;
        %plan{"bin/$bn.raku"} = "#!/usr/bin/env raku\nuse {$name};\nsay \"Hello from {$name}\";\n";
        %meta<bin> = ["bin/$bn.raku"];
    }
    if $with-readme {
        %plan{'README.md'} = "# {$name}\n\nTODO: write a description.\n\n## Installation\n\n    raku-pm install {$name}\n\n## Usage\n\n    use {$name};\n";
    }
    %plan{'META6.json'} = to-json(%meta, :sorted-keys);

    say "==> 创建发行版骨架：{$dist-dir}";
    for %plan.kv -> $rel, $content {
        my $f = $dist-dir.add($rel);
        say "  · {$rel}";
        next if $dry;
        $f.parent.mkdir(:parents) unless $f.parent.e;
        $f.spurt($content);
    }
    if $dry {
        say "  （--dry：仅预览，未写入任何文件）";
        return;
    }
    say "  ✓ 完成。下一步：cd {$dist-dir} && raku-pm refresh && raku-pm install .";
}
