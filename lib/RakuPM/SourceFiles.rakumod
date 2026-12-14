unit class RakuPM::SourceFiles;

use RakuPM::Distribution;   # 扩展名唯一出处（原先靠加载链隐式可见，显式化）

# =============================================================================
# 源文件发现（唯一口径，lint 与 fmt 共用 —— 两套实现必然漂移）：
#   - lib/ bin/ t/ tools/ xt/ 递归（硬编码目录名单，与既有 lint 行为完全一致）
#   - 根目录散落的源码文件
# 模块扩展名一律取 RakuPM::Distribution.module-extensions（provides 生成的
# 同一出处；别再内联一份 —— ghost-provides.t 的静态守卫盯着呢）；
# 测试/脚本扩展名（.raku .rakutest .t）是另一回事，单独列。
#
# 以 class + method 形式暴露（项目惯例：our sub 不进包 stash，一律
# unit class + method；参照 RakuPM::Distribution.module-extensions 的类方法
# 调用方式）。行为改动必须同步补 t/lint.t 与 t/fmt.t 两侧断言。
# =============================================================================

my @SOURCE-EXTS = (|RakuPM::Distribution.module-extensions, |<.raku .rakutest .t>);

method source-file(IO::Path:D $e --> Bool) {
    so @SOURCE-EXTS.first({ $e.basename.ends-with($_) })
}

method discover(IO::Path:D $dir --> List) {
    my @out;
    my sub walk(IO::Path:D $d) {
        for $d.dir -> $e {
            next if $e.basename.starts-with('.');    # .git / .precomp / 隐藏项
            if $e.d { walk($e) }
            elsif $e.f && self.source-file($e) { @out.push: $e }
        }
    }
    for <lib bin t tools xt> -> $name {
        my $d = $dir.add($name);
        walk($d) if $d.d;
    }
    for $dir.dir -> $e {                            # 根目录散落的源码
        next unless $e.f && !$e.basename.starts-with('.');
        @out.push: $e if self.source-file($e);
    }
    @out.sort(*.absolute.Str).List
}
