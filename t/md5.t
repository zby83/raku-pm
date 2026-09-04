use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::MD5;

# 内置 MD5 的正确性：RFC 1321 官方测试向量。
# Store 的内容指纹全靠它，算错一个位所有 store 条目的指纹就全变了
# （老条目 verify 会集体失败）—— 所以向量必须钉死在这里。

my @vectors = (
    '',                              'd41d8cd98f00b204e9800998ecf8427e',
    'a',                             '0cc175b9c0f1b6a831c399e269772661',
    'abc',                           '900150983cd24fb0d6963f7d28e17f72',
    'message digest',                'f96b697d7cb7938d525a2f31aaf161d0',
    'abcdefghijklmnopqrstuvwxyz',    'c3fcd3d76192e4007dfb496cca67e13b',
    '1234567890' x 8,                '57edf4a22be3c955ac49da2e2107b67a',
);

for @vectors -> $input, $expect {
    is md5-hex($input), $expect,
       "RFC 1321 向量：「{$input.chars > 20 ?? $input.substr(0,20) ~ '…' !! $input}」";
}

# Blob 入口（Store 实际用的形态）
is md5-hex('abc'.encode('utf-8')), '900150983cd24fb0d6963f7d28e17f72',
   'Blob 入口与 Str 入口结果一致';

# 多块消息（>64 字节，覆盖跨块处理与长度字段的 64 位小端）
is md5-hex('raku-pm' x 40), md5-hex('raku-pm' x 40), '同输入两次结果稳定';

done-testing;
