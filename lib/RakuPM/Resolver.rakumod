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

# 入口：解析一个模块名 + 可选版本约束，返回拓扑排序后的发行版列表
method resolve(Str $module, Str $constraint = '' --> List) {
    %!chosen = Hash.new;
    @!stack  = ();
    self!resolve-one($module, $constraint);
    self!topo-sort;
}

# 递归解析单个模块
method !resolve-one(Str $module, Str $constraint) {
    # 循环依赖检测：如果该模块正在解析栈中，说明存在环
    if $module (elem) @!stack {
        die "检测到循环依赖：" ~ (@!stack, $module).join(' -> ');
    }

    # 已经选好了，检查版本是否兼容（冲突检测）
    if %!chosen{$module}:exists {
        my $existing = %!chosen{$module};
        if $constraint.trim ne '' && $constraint.trim ne '*' {
            my $v = RakuPM::Version.from-string($existing.version);
            unless $v.satisfies($constraint) {
                die "依赖冲突：模块 '$module' 已被选为 {$existing.version}，" ~
                    "但约束要求 '$constraint'";
            }
        }
        return;
    }

    # 找能提供这个模块的发行版
    my $dist = self!find-best($module, $constraint);
    unless $dist {
        my $extra = $constraint && $constraint.trim ne '' ?? " (约束 $constraint)" !! '';
        die "本地仓库找不到模块 '$module'$extra。\n"
          ~ "  提示：教学版目前只支持本地 repo/ 扫描。\n"
          ~ "  想装远程包请直接传 git URL：`raku-pm install https://github.com/<owner>/<repo>.git`";
    }

    @!stack.push($module);
    %!chosen{$module} = $dist;

    # 递归解析依赖
    for $dist.depends.kv -> $dep-module, $dep-constraint {
        self!resolve-one($dep-module, $dep-constraint);
    }

    @!stack.pop;
}

# 在所有仓库里找到「满足约束的最高版本」发行版
method !find-best(Str $module, Str $constraint --> RakuPM::Distribution) {
    # 找到所有能提供该模块的发行版名字
    my @dist-names;
    for @!repos -> $repo {
        @dist-names.append(|$repo.find-providers($module));
    }
    @dist-names = @dist-names.unique;

    # 汇总这些发行版的所有版本，挑出满足约束的最高版本
    my %candidates;   # dist-name => 最高版本
    for @dist-names -> $dn {
        my @versions;
        for @!repos -> $repo {
            @versions.append(|$repo.available-versions($dn));
        }
        @versions = @versions.unique;
        my $best = RakuPM::Version.new.pick-best($constraint, @versions);
        # pick-best 返回空串表示没有满足约束的版本
        if $best ne '' {
            %candidates{$dn} = $best;
        }
    }

    return Nil unless %candidates.elems;

    # 在「各发行版满足约束的最高版本」中再选全局最高（当多个发行版同名提供时）
    my $top = %candidates.pairs.sort({ $^b.value cmp $^a.value })[0];
    my $best-name = $top.key;
    my $best-ver  = $top.value;

    for @!repos -> $repo {
        if $best-ver (elem) $repo.available-versions($best-name) {
            return $repo.fetch-distribution($best-name, $best-ver);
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
            %deps{$dist.name}.push($dep-dist-name) if $dep-dist-name;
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
