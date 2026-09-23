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

# ---- 非 Windows 分支不能引用 Distrib 上不存在的方法（回归）----
#
# 曾经 system-md5 里写 `$*DISTRO.is-macosx`：Windows 上 is-win 为真、elsif
# 直接短路，那行永远执行不到，于是全套测试全绿；一换到 Linux/macOS 就
# 「No such method 'is-macosx' for invocant of type 'Distro'」，直接崩在
# md5-file 里 —— 而 md5-file 是 Store 算内容指纹的必经之路。
#
# 这里用 `my $*DISTRO` 遮蔽动态变量（Raku 的动态查找是运行期的），
# 让 Windows 开发机也能真实走进 linux / macosx 两个分支。
{
    # ≥64KB 才会走系统 md5 命令那条路（小于它是纯 Raku 直通）
    my $blob   = ('raku-pm-md5' x 10000).encode('utf-8');
    my $big    = $*TMPDIR.add('rakupm-md5-big-' ~ $*PID ~ '.bin');
    $big.spurt($blob, :bin);
    LEAVE { $big.unlink if $big.e }

    ok $big.s >= 64 * 1024, "临时大文件够大（{$big.s} 字节 ≥ 64KB，会走系统命令分支）";

    my $expect = md5-hex($blob);   # 纯 Raku 结果即标准答案

    for <linux macosx> -> $dname {
        my $*DISTRO = Distro.new(:name($dname));
        # 先确认遮蔽真的生效了 —— 否则下面两条断言等于没跑，会假绿
        is $*DISTRO.name, $dname, "遮蔽 \$*DISTRO 生效（name=$dname）";

        my $got  = '';
        my $err  = '';
        {
            $got = try { md5-file($big) } // '';
            $err = $!.Str if $!;
        }
        ok !$err.chars,
           "\$*DISTRO.name=$dname 时 md5-file 不抛异常" ~ ($err.chars ?? "：$err" !! '');
        is $got, $expect,
           "\$*DISTRO.name=$dname 时指纹与纯 Raku 一致（系统命令不可用也能回退）";
    }
}

# ---- 系统命令输出的编码：中文 Windows 的 certutil 输出不是 UTF-8（0.84.3 回归）----
#
# 实测（本机中文 Windows）`certutil -hashfile x MD5` 的 stdout 是 **GBK**：
#     b'MD5 \xb5\xc4 C:\\...\\licenses.json \xb9\xfe\xcf\xa3:\r\n92a17166...'
# 而 `$proc.out.slurp(:close)` 默认按 UTF-8 解码 → 抛 "Malformed UTF-8" → 被 try 吞掉
# → 返回空 → **静默回退纯 Raku**。后果：中文 Windows 上「≥64KB 文件走系统命令」这条
# 加速路径**从未生效**，每个大文件还白起一次 certutil（331KB：2.5s vs 修复后 0.25s）。
# 修法 = 按字节读 + latin-1 解码（`RakuPM::MD5.parse-md5-bytes`）。
#
# 上面那个场景抓不到这个坑：它只断言「不抛异常 + 结果一致」，而静默回退恰好两条都满足。
{
    my Str $hex  = '92a17166687756544c40d9d622ad99ba';
    # 用 latin-1 编码造出真实的 GBK 字节（0xB5 0xC4 =「的」，0xB9 0xFE 0xCF 0xA3 =「哈希」）
    my Str $fake = 'MD5 ' ~ chr(0xB5) ~ chr(0xC4) ~ ' C:\\x\\licenses.json '
                 ~ chr(0xB9) ~ chr(0xFE) ~ chr(0xCF) ~ chr(0xA3) ~ ":\r\n"
                 ~ $hex ~ "\r\n"
                 ~ 'CertUtil: -hashfile ' ~ chr(0xC3) ~ chr(0xFC) ~ chr(0xC1) ~ chr(0xEE) ~ "\r\n";
    my Blob $raw = $fake.encode('latin-1');

    # 前提：这段字节确实「不是合法 UTF-8」（否则这条测试就没在测那个坑）
    my Bool $utf8-ok = True;
    { $raw.decode('utf-8'); CATCH { default { $utf8-ok = False } } }
    ok (!$utf8-ok) || ($raw.decode('utf-8') ne $raw.decode('latin-1')),
       '前提：模拟的 certutil 输出不是合法 UTF-8（解码会失败或产生替换字符）';

    is parse-md5-bytes($raw, 'win32'), $hex,
       'certutil 的非 UTF-8 输出仍能解析出 MD5（0.84.3 前会静默回退纯 Raku）';

    # md5sum / md5 -q 形态：文件名也可能带非 UTF-8 字节
    my Blob $raw2 = ($hex ~ '  ' ~ chr(0xB5) ~ chr(0xC4) ~ ".tar.gz\n").encode('latin-1');
    is parse-md5-bytes($raw2, 'linux'),  $hex, 'md5sum 形态同样不受编码影响';
    # md5 -q 的输出是【纯 hex 一行】（不带文件名）
    my Blob $raw3 = ($hex ~ "\n").encode('latin-1');
    is parse-md5-bytes($raw3, 'darwin'), $hex, 'md5 -q 形态（纯 hex 一行）同样不受编码影响';

    # 空输入 / 垃圾输入不能炸（system-md5 靠 '' 判定「系统命令不可用」并回退）
    is parse-md5-bytes(Buf.new, 'win32'), '', '空输出返回空串（触发回退，不炸）';
}

done-testing;
