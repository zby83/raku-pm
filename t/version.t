use Test;
use RakuPM::Version;

plan 15;

# 版本解析
my $v = RakuPM::Version.from-string("1.2.3");
is $v.major, 1, 'major';
is $v.minor, 2, 'minor';
is $v.patch, 3, 'patch';

# 约束匹配
ok RakuPM::Version.from-string("1.2.0").satisfies(">= 1.0.0"), '>= 满足';
ok RakuPM::Version.from-string("1.5.0").satisfies(">=1.0.0, <2.0.0"), '区间约束';
nok RakuPM::Version.from-string("0.9.0").satisfies(">= 1.0.0"), '不满足 >=';
ok RakuPM::Version.from-string("0.0.1").satisfies("*"), '通配符';

# 版本挑选
my $best = RakuPM::Version.new.pick-best(">= 1.0.0", <0.9.0 1.0.0 1.5.0 2.0.0>);
is $best, "2.0.0", 'pick-best 选最高满足版本';

# --- 生态索引里的脏版本号（回归：曾把 "v0.2" 丢给 + 直接抛异常） ---
my $v2 = RakuPM::Version.from-string("v0.2");
is $v2.major, 0, 'v 前缀：major';
is $v2.minor, 2, 'v 前缀：minor';
is RakuPM::Version.from-string("v1.2.3").patch, 3, 'v 前缀：patch';
is RakuPM::Version.from-string("2rc1").major, 2, '非数字尾巴退化为该段数字';
is RakuPM::Version.from-string("").major, 0, '空串不抛异常';
ok RakuPM::Version.from-string("v0.2").satisfies("0.2+"), 'v 前缀版本照常参与约束匹配';

# pick-best 必须返回仓库里的「原始串」，否则 0.2 会被归一成 0.2.0 而对不上
is RakuPM::Version.new.pick-best("0.2+", <0.1 0.2 0.3>), "0.3",
   'pick-best 返回原始版本串';

done-testing;
