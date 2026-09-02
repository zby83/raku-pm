# RakuPM::Version — 语义化版本 (semver) 的解析、比较、约束匹配
#
# 支持约束： "1.2.3"（精确）、">= 1.0"、">1.0"、"<=2.0"、">=1.0, <2.0"（区间）、
#           "*" 或空（任意版本）。
# 这是「解析阶段」的核心：判断「某版本是否满足某约束」。

unit class RakuPM::Version;

has Int $.major = 0;
has Int $.minor = 0;
has Int $.patch = 0;
has Str $.prerelease = '';

# 从 "1.2.3" 或 "1.2.3-alpha" 解析
method from-string(Str $s --> RakuPM::Version) {
    my ($core, $pre) = $s.split('-', 2);
    my @parts = $core.split('.');
    RakuPM::Version.new:
        :major(+(@parts[0] // 0)),
        :minor(+(@parts[1] // 0)),
        :patch(+(@parts[2] // 0)),
        :prerelease($pre // '');
}

# 数值化：转成可比较的元组。正式版 > 预发布版（同 core 时）
method key(--> List) {
    ($!major, $!minor, $!patch, $!prerelease eq '' ?? 1 !! 0)
}

# 三向比较：返回 Order::Less / Same / More
method cmp(RakuPM::Version $other --> Order) {
    self.key cmp $other.key
}

# 便捷运算符
multi sub infix:<eqv-ver>(RakuPM::Version $a, RakuPM::Version $b --> Bool) { $a.cmp($b) == Same }
multi sub infix:«<ver»(RakuPM::Version $a, RakuPM::Version $b --> Bool) { $a.cmp($b) == Less }

# ============ 约束解析 ============

# 检查某个版本是否满足一个「约束字符串」
method satisfies(Str $constraint --> Bool) {
    return True if $constraint.trim eq '' or $constraint.trim eq '*';

    # 用逗号拆成多个子约束，必须「全部」满足（AND 关系）
    for $constraint.split(',') -> $part {
        my $p = $part.trim;
        next if $p eq '';

        # 用字符串前缀匹配解析运算符，避免正则里 < > 的歧义
        my ($op, $ver) = self.parse-constraint-part($p);
        my $target = RakuPM::Version.from-string($ver);
        my $c = self.cmp($target);

        given $op {
            # 注意：'=' 与 '==' 是「精确匹配」，只接受相等，不能放宽成 >=
            when '==' | '=' { return False unless $c == Same; }
            when '>=' | ''  { return False unless $c == More || $c == Same; }
            when '>'        { return False unless $c == More; }
            when '<='       { return False unless $c == Less || $c == Same; }
            when '<'        { return False unless $c == Less; }
            default         { die "未知的约束运算符: $op"; }
        }
    }
    True
}

# 解析单个子约束，如 ">= 1.0.0" -> (">=", "1.0.0")
method parse-constraint-part(Str $p --> List) {
    # 注意顺序：先匹配双字符运算符，再匹配单字符
    my @ops = ['>=', '<=', '==', '>', '<', '='];
    for @ops -> $op {
        if $p.starts-with($op) {
            my $ver = $p.substr($op.chars).trim;
            return ($op, $ver);
        }
    }
    # 没有运算符，视为精确匹配
    return ('=', $p);
}

# 从一组可用版本里挑出「满足约束的最高版本」（返回版本字符串或空串）
method pick-best(Str $constraint, @versions --> Str) {
    my @ok = @versions
        .map({ RakuPM::Version.from-string($_) })
        .grep({ $_.satisfies($constraint) })
        .sort({ $^b.cmp($^a) });          # 从高到低
    return '' unless @ok;
    my $b = @ok[0];
    "{$b.major}.{$b.minor}.{$b.patch}"    # 返回规范化字符串
}
