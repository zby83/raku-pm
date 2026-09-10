use Test;
use RakuPM::HTTP::Curl;

# 回归：!curl-exe 必须【原样采用】RAKUPM_CURL 的值，而不是检测到该变量后
# 仍写死返回字面量 'curl'（0.36 审计快报「HTTP/Curl.rakumod 忽略 RAKUPM_CURL」）。
# 修复前：return 'curl' if %*ENV<RAKUPM_CURL>.defined;  ← 形同虚设。

my $curl = RakuPM::HTTP::Curl.new;
my $m    = RakuPM::HTTP::Curl.HOW.find_private_method(RakuPM::HTTP::Curl, 'curl-exe');

subtest 'RAKUPM_CURL 被原样采用' => {
    temp %*ENV<RAKUPM_CURL> = '/opt/my-curl';
    is $m($curl), '/opt/my-curl',
       '设了 RAKUPM_CURL 时返回该值（非标准路径/别名均生效）';
};

subtest '未设置时回退到默认查找' => {
    temp %*ENV<RAKUPM_CURL>;
    %*ENV<RAKUPM_CURL>:delete;
    my $fallback = $m($curl);
    ok $fallback.chars > 0 && $fallback ~~ Str,
       "未设置时回退到一个可执行名（本机为 '$fallback'）";
};

done-testing;
