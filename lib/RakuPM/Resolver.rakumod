# RakuPM::Resolver — 依赖解析器
#
# 这是包管理器的灵魂。给定「我要装哪些模块」，输出一个「安装顺序」：
#   1. 从仓库找到能提供该模块的发行版
#   2. 递归解析它的依赖（用版本约束挑版本）
#   3. 检测冲突（同一模块被两个版本约束要求）
#   4. 拓扑排序（依赖先于被依赖者安装）
#
# 对应 zef 的 find-candidates + find-prereq-candidates。

use RakuPM::Distribution;
use RakuPM::Version;
use RakuPM::Repository;

unit class RakuPM::Resolver;

has RakuPM::Repository @.repos;

# 已选择的发行版：模块名 => Distribution（保证每个模块只装一份）
has %!chosen;
# 正在解析中的栈，用于检测循环依赖
has @!stack;
# 解析过程中发现的依赖环。生态数据里真实存在互相依赖的发行版
# （典型：NativeLibs 提供模块 NativeHelpers::Blob，而 NativeHelpers::Blob
#  又声明依赖 NativeLibs），直接 die 会把一大批包误杀掉，所以这里只记录 + 提示。
has @!cycles;

# 供调用方（Client）在解析后读取，用于打印提示
method cycles(--> List) { @!cycles.List }

# 调试/诊断用：解析结果「模块名 => 发行版名」
method chosen(--> Hash) {
    my %h;
    for %!chosen.kv -> $m, $d { %h{$m} = $d.name ~ ':' ~ $d.version }
    %h
}

# 入口：解析一个模块名 + 可选版本约束，返回拓扑排序后的发行版列表
# :auth 用于 zef 风格的 `Foo:ver<1.0>:auth<zef:x>` —— 只在候选里挑 auth 匹配的那份
method resolve(Str $module, Str $constraint = '', Str :$auth = '' --> List) {
    # 注意：不能写成 `resolve-all([%( module => ..., constraint => ... )])`。
    # `[ ... ]` 会把 %() 展平成【两个独立的 Pair】，于是 resolve-all 收到的是
    # 两个「哈希」而不是一个含一个哈希的数组，%s<module> 拿到 Nil。
    # 用 `(%spec,)` 这种尾逗号写法才能构造出「单元素列表里的一个哈希」。
    my %spec = %( module => $module, constraint => $constraint, auth => $auth );
    self.resolve-all((%spec,));
}

# 同时解析多个根模块。每项形如 %( module => 'Foo', constraint => '1.0+' )。
# auth 可选（依赖串里也可能带 :auth<>，但生态数据里同一个模块通常只有一个 auth，
# 所以只支持在顶层指定，传递依赖不按 auth 过滤）。
#
# 与「逐个调用 resolve 再把结果拼起来」的区别：整批共享同一份 %!chosen，
# 所以
#   · 同一模块只会被选一次，不会装两份；
#   · 跨依赖的版本冲突能被检出（A 要 Foo>=2，B 要 Foo<2 会报冲突）；
#   · 拓扑排序一次完成，安装顺序是自底向上的全局顺序。
# git 安装就是典型场景：目标包的依赖是一组根，而不是单个根。
method resolve-all(@specs --> List) {
    %!chosen = Hash.new;
    @!stack  = ();
    @!cycles = ();
    for @specs -> %s {
        self!resolve-one(%s<module>, %s<constraint> // '', %s<auth> // '');
    }
    self!topo-sort;
}

# 递归解析单个模块
method !resolve-one(Str $module, Str $constraint, Str $auth = '') {
    # 【顺序很重要】先判「已选好」，再判环。
    # 生态里确实存在互相依赖的发行版，若先判环就会把它们全部误杀：
    #   解析 NativeLibs -> 其 provides 含 NativeHelpers::Blob
    #                   -> 后者依赖 NativeLibs（此刻 NativeLibs 还在栈里）
    # 由于 NativeLibs 已经选定了版本，直接返回即可，不会死递归。
    if %!chosen{$module}:exists {
        my $existing = %!chosen{$module};
        # 版本冲突检测：新约束与已选版本是否兼容
        if $constraint.trim ne '' && $constraint.trim ne '*' {
            my $v = RakuPM::Version.from-string($existing.version);
            unless $v.satisfies($constraint) {
                die "依赖冲突：模块 '$module' 已被选为 {$existing.version}，" ~
                    "但约束要求 '$constraint'";
            }
        }
        return;
    }

    # 兜底防死递归：模块在解析栈中且尚未选定。正常流程到不了这里
    # （入栈与选定是同时发生的），留着是为了逻辑完备 + 记录环。
    if $module (elem) @!stack {
        @!cycles.push((@!stack, $module).join(' -> '));
        return;
    }

    # 找能提供这个模块的发行版
    my $dist = self!find-best($module, $constraint, $auth);
    unless $dist {
        my $extra = $constraint && $constraint.trim ne '' ?? " (约束 $constraint)" !! '';
        $extra ~= " (auth $auth)" if $auth.trim ne '';
        die "在所有已配置的仓库里都找不到模块 '$module'$extra。\n"
          ~ "  已配置的仓库：{@!repos.map(*.id).join(', ')}\n"
          ~ "  提示：\n"
          ~ "    · 用 `raku-pm repos list` 看当前挂了哪些仓库；\n"
          ~ "    · 用 `raku-pm repos add rea` 加上 Raku 生态存档（收录更全，含历史版本）；\n"
          ~ "    · 也可以直接装 git 仓库：`raku-pm install https://github.com/<owner>/<repo>.git`";
    }

    @!stack.push($module);
    %!chosen{$module} = $dist;

    # 递归解析依赖
    for $dist.depends.kv -> $dep-module, $dep-constraint {
        self!resolve-one($dep-module, $dep-constraint);
    }

    @!stack.pop;
}

# 在所有仓库里找到「满足约束的最佳发行版」。
#
# 挑版本有三个坑，这里逐一处理：
#   1) 同一发行版的 provides 会随版本变化 —— 必须先按「该版本确实提供此模块」
#      过滤，否则会挑中一个根本不含该模块的高版本
#      （DBIish 0.6.8 之于模块 NativeLibs 就是这种）。
#   2) 不同发行版之间的版本号没有可比性 —— 优先选「发行版名与模块名一致」
#      的正主（NativeLibs 模块应由 NativeLibs 发行版提供），再比版本高低。
#   3) 版本比较必须走 semver，不能用字符串 cmp（"0.9" > "0.10" 是错的）。
#
# $auth 非空时只在 auth 匹配的候选里挑 —— 对应 zef 的 `Foo:ver<1.0>:auth<x>`。
method !find-best(Str $module, Str $constraint, Str $auth = '' --> RakuPM::Distribution) {
    # 找到所有「某版本曾提供过」该模块的发行版名字
    my @dist-names;
    for @!repos -> $repo {
        @dist-names.append(|$repo.find-providers($module));
    }
    @dist-names = @dist-names.unique;

    # 展开成「确实提供该模块」的 (发行版, 版本) 组合
    my @cands;
    for @dist-names -> $dn {
        for @!repos -> $repo {
            for $repo.versions-providing($module, $dn) -> $v {
                @cands.push(%( name => $dn, version => $v ));
            }
        }
    }
    return Nil unless @cands.elems;
    # 同一个 (发行版,版本) 可能在多个索引里重复出现，去重保证结果稳定
    @cands = @cands.unique(as => { .<name> ~ "\0" ~ .<version> });

    # 版本约束过滤（空串与 '*' 在 satisfies 里视为「任意」）
    @cands = @cands.grep({
        RakuPM::Version.from-string(.<version>).satisfies($constraint)
    });
    return Nil unless @cands.elems;

    # 排序：同名正主优先 → 版本降序 → 名字字典序（保证结果稳定可复现）
    my @sorted = @cands.sort: -> $a, $b {
        my $ca = ($a<name> eq $module) ?? 1 !! 0;
        my $cb = ($b<name> eq $module) ?? 1 !! 0;
        ($cb <=> $ca)
            || (RakuPM::Version.from-string($b<version>)
                  .cmp(RakuPM::Version.from-string($a<version>)))
            || ($a<name> cmp $b<name>)
    };

    # 按偏好顺序逐个物化，取第一个能拿到的。
    # 要按 auth 过滤时在【已排序】的候选上自上而下挑，于是结果仍是
    # 「满足约束且 auth 匹配的最高版本」——而不必为过滤 auth 去物化所有候选。
    for @sorted -> $c {
        for @!repos -> $repo {
            next unless $c<version> (elem) $repo.available-versions($c<name>);
            my $d = $repo.fetch-distribution($c<name>, $c<version>);
            next unless $d.defined;
            return $d if $auth.trim eq '' || $d.auth eq $auth;
        }
    }
    Nil
}

# 拓扑排序：用 Kahn 算法，确保依赖先于被依赖者
method !topo-sort(--> List) {
    # %deps{A} = [B, C] 表示 A 依赖 B、C（安装时 B、C 应在 A 之前）
    my %deps;
    my %in-degree;   # A 的入度 = A 还有多少个依赖没装
    my %by-name;
    for %!chosen.values -> $dist {
        %by-name{$dist.name} = $dist;
        %in-degree{$dist.name} //= 0;
        for $dist.depends.keys -> $dep {
            # 依赖模块名 -> 提供它的发行版名字
            my $dep-dist-name = self!dist-name-for-module($dep);
            # 自环（发行版依赖自己提供的模块）会让入度永远减不到 0，直接忽略
            %deps{$dist.name}.push($dep-dist-name)
                if $dep-dist-name && $dep-dist-name ne $dist.name;
        }
    }

    # 计算入度：A 依赖 B，则 A 的入度 +1（A 要等 B 装完）
    for %deps.kv -> $dist-name, @ds {
        %in-degree{$dist-name} += @ds.elems;
    }

    # Kahn 拓扑排序：入度为 0（无未满足依赖）的先装
    my @queue = %in-degree.keys.grep({ %in-degree{$_} == 0 }).sort;
    my @result;
    my %visited;
    while @queue {
        my $name = @queue.shift;
        next if %visited{$name}++;
        @result.push($name);
        # A 装好后，所有「依赖 A」的包（B where deps[B] 含 A）入度 -1
        for %deps.kv -> $depender, @ds {
            if $name (elem) @ds {
                %in-degree{$depender}--;
                @queue.push($depender) if %in-degree{$depender} == 0;
            }
        }
    }

    # 生态数据里存在真实的依赖环（如 NativeLibs ⟷ NativeHelpers::Blob），
    # Kahn 算法排不出来。这部分绝不能丢掉——否则包会静默消失、装完却用不了。
    # 兜底：按名字排序补在最后，并记录到 @!cycles 让调用方提示用户。
    if @result.elems < %by-name.elems {
        my %done = @result.map({ $_ => True });
        my @left = %by-name.keys.grep({ !%done{$_} }).sort;
        if @left {
            @!cycles.push(@left.join(' ⟷ '));
            @result.append(@left);
        }
    }

    # 返回发行版对象（按安装顺序：依赖在前）
    @result.map({ %by-name{$_} }).grep(*.defined).List
}

# 通过模块名找到「提供它的发行版名字」
method !dist-name-for-module(Str $module --> Str) {
    for %!chosen.kv -> $mod, $dist {
        return $dist.name if $mod eq $module;
    }
    Str
}
