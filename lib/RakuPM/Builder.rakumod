# RakuPM::Builder — 构建阶段（Build.pm / META6 builder）
#
# native 包常在安装前需要编译 C 源、生成 resources/libraries/*.so，
# 这一步由包自带的构建脚本完成。zef 有两种构建机制，这里照搬同样的语义：
#
# 1) 【Legacy Build 文件】（大部分生态包用这种）
#    发行版根目录有 Build.rakumod / Build.pm6 / Build.pm（META6 里【不声明】它）。
#    zef 的 Zef::Service::Shell::LegacyBuild 起 raku 子进程执行：
#        require '<Build 文件绝对路径>';
#        ::('Build').new.build('<发行版根目录>') ?? exit(0) !! exit(1);
#    即约定：Build 文件里要定义一个 Build 类，build 方法返回真/假。
#    cwd 是发行版根目录 —— 构建脚本里所有相对路径都以此为基准。
#
# 2) 【META6 builder 字段】（MakeFromJSON 等，较新）
#    META6.json 写 "builder": "Distribution::Builder::MakeFromJSON"。
#    zef 的 Zef::Service::Shell::DistributionBuilder 起子进程：
#        (require ::(builder)).new(:meta(发行版元数据)).build(发行版根目录)
#    返回真则 exit 0。注意短名 MakeFromJSON 要补全成 Distribution::Builder:: 前缀。
#
# 与 zef 的差异（教学版的取舍，都在注释里写明）：
#   · zef 用异步流式收集输出，我们用 run + :out/:err（简单，输出在结束时一次性回显）；
#   · builder 类本身若是独立包（MakeFromJSON 通常在 build-depends 里），
#     依赖解析由 Client 在构建前补装（ensure-build-deps）。
#
# 【阶段顺序】构建在入 store 之前（生成的资源要被复制进 store），
# 也在跑测试之前（测试可能要用构建产物）—— 与 zef 的 build → test → install 一致。

use RakuPM::Distribution;

unit class RakuPM::Builder;

# 生态惯例的文件名优先级（与 zef 的 !guess-build-file 完全一致）
my @BUILD-FILES = <Build.rakumod Build.pm6 Build.pm>;

# 找到构建文件（没有则 Nil）
method build-file(IO::Path $source --> IO::Path) {
    @BUILD-FILES.map({ $source.add($_) }).first(*.e)
}

# META6 的 builder 字段归一化：短名 MakeFromJSON 补全名（zef 同款兼容逻辑）
method builder-name(RakuPM::Distribution $dist --> Str) {
    my $b = $dist.builder;
    return '' unless $b.defined && $b.trim ne '';
    $b.trim eq 'MakeFromJSON' ?? 'Distribution::Builder::MakeFromJSON' !! $b.trim
}

# 是否需要构建：有 Build 文件，或 META6 声明了 builder
method needs-build(IO::Path $source, RakuPM::Distribution $dist --> Bool) {
    self.build-file($source).defined || self.builder-name($dist) ne ''
}

# 执行构建。返回 True/False（False = 构建失败，调用方应中止安装）。
# :repo-spec 传 Installer.raku-lib-spec（inst#<target>/site）——
# Build 脚本里 use 的依赖（如 LibraryMake）从这里加载：自底向上安装保证了
# 该包的 runtime 依赖此刻已经装好。
method run(RakuPM::Distribution $dist, IO::Path $source,
           Str :$repo-spec = '', Bool :$quiet = False --> Bool) {

    my $bf = self.build-file($source);
    my $bn = self.builder-name($dist);
    return True unless $bf.defined || $bn ne '';
    die "构建目标目录不存在：{$source}" unless $source.d;

    # -I 搜索路径：包自己的 lib + 已装依赖所在的 site 仓库
    my $lib = $source.add('lib');
    my @inc;
    @inc.push('-I', $lib.Str) if $lib.d;
    @inc.push('-I', $repo-spec) if $repo-spec ne '';

    my ($cmd, $label);
    if $bf.defined {
        # —— Legacy：require Build 文件，调 ::('Build').new.build(<dist 路径>)
        my $esc     = self!quote($bf.absolute);
        my $esc-src = self!quote($source.absolute);
        $cmd   = "require '$esc'; ::('Build').new.build('$esc-src')"
               ~ " ?? exit(0) !! exit(1);";
        $label = $bf.basename;
    }
    else {
        # —— META6 builder：new(:meta(元数据)).build(<dist 路径>)
        # 元数据用 Distribution::Path 从源码目录现读（builder 类可能要用
        # META6 里的非标准字段，比如 MakeFromJSON 的 "build" 哈希）。
        my $meta-file = $source.add('META6.json');
        $meta-file = $source.add('META.json') unless $meta-file.e;
        die "{$dist.name}：META6 声明了 builder '$bn' 但找不到 META6.json/META.json"
            unless $meta-file.e;

        my $esc-src  = self!quote($source.absolute);
        my $esc-meta = self!quote($meta-file.absolute);
        # builder 名同样要转义，且别用 q|...| 做分隔符：
        # 它来自 META6.json 的 "builder" 字段，名字里含 | 就会提前闭合分隔符，
        # 后半截被当成代码拼进 -e（恶意包可注入）。统一走单引号 + !quote。
        my $esc-bn   = self!quote($bn);
        $cmd   = "exit((require ::('$esc-bn')).new("
               ~ ":meta(Distribution::Path.new('$esc-src'.IO,"
               ~ ":meta-file('$esc-meta'.IO)).meta.hash)"
               ~ ").build('$esc-src') ?? 0 !! 1);";
        $label = $bn;
    }

    # :quiet 静默模式：预期失败的调用方（比如测试里的「构建返回 False」用例）
    # 不该把 die 的堆栈回溯喷到输出里 —— zef install . 跑测试套件时那些
    # "boom" 堆栈会原样出现在用户面前，看着像出了大事，其实测试是过的。
    say "  · 构建：{$dist.name} {$dist.version}（$label）" unless $quiet;
    my $proc = run('raku', |@inc, '-e', $cmd,
                   :cwd($source.Str), :out, :err);
    if $quiet {
        # 仍要读完管道（防子进程写满缓冲区卡死），只是不回显
        $proc.out.slurp(:close);
        $proc.err.slurp(:close);
    }
    else {
        # 构建脚本往往打进度信息，原样回显（带 | 前缀区分是我们的转发）
        for $proc.out.lines -> $l { say "    | $l" }
        my $err = $proc.err.slurp(:close);
        note "    ! $err".trim-trailing if $err.trim ne '';
    }
    $proc.exitcode == 0
}

# 把路径塞进 Raku 单引号字符串前要转义的字符：反斜杠 + 单引号。
# 【顺序不能反】必须先把 \ 转义成 \\，再把 ' 转义成 \'：
#   · 先 ' 后 \ 的话，刚生成的 \' 里的 \ 会被二次转义成 \\，引号又裸了。
#   · 不转义 \ 的话，路径以反斜杠结尾时（C:\Users\Admin\、盘符根 C:\）
#     末尾的 \ 会和收尾的 ' 连成 \' —— 被解析成【转义的引号】，字符串
#     没闭合，生成的 -e 代码直接编译失败（实测 exit=1 / ===SORRY!===）。
#     Windows 路径必然含 \，所以这不是理论边界，是必现 bug。
# 用 chr(39) / chr(92) 写字面量，避免源码里引号与反斜杠的嵌套地狱。
method !quote(Str $p --> Str) {
    my $bs = chr(92);   # \
    my $q  = chr(39);   # '
    $p.trans([$bs, $q] => [$bs ~ $bs, $bs ~ $q])
}
