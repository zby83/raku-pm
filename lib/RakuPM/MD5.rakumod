# RakuPM::MD5 — 内置的纯 Raku MD5（RFC 1321）
#
# 只有一个用途：Store 的内容指纹。之前依赖生态的 Digest::MD5
# （发行版名叫 "Digest"，grondilu 维护），但它的解析在部分环境
# （WSL 上 zef 报「已安装」而 use 找不到）极不可靠 —— raku-pm 自己
# 的安装/测试全被这一个外部依赖卡死。
#
# MD5 只用于「检测内容是否变化」，不用于密码学。RFC 1321 全套
# 测试向量在 t/md5.t 里钉死，指纹值与生态版完全一致（老 store 兼容）。

unit module RakuPM::MD5;

# RFC 1321 的 64 个移位位数
my @S = flat (7,12,17,22) xx 4, (5, 9,14,20) xx 4,
             (4,11,16,23) xx 4, (6,10,15,21) xx 4;

# 64 个常量：floor(2^32 × |sin(i+1)|)
my @K = (0..63).map(-> $i { (2**32 * abs(sin($i + 1))).floor +& 0xFFFFFFFF });

sub rol(uint32 $x, int $n --> uint32) {
    ((($x +< $n) +& 0xFFFFFFFF) +| ($x +> (32 - $n))) +& 0xFFFFFFFF
}

# 核心：对任意 Blob 做 MD5，返回 32 位小写十六进制
multi md5-hex(Blob $data --> Str) is export {
    # ---- 填充：消息 + 0x80 + 若干 0（到 ≡56 mod 64）+ 64 位小端长度 ----
    my @msg = $data.list;
    my $orig-len = @msg.elems;
    @msg.push(0x80);
    while @msg.elems % 64 != 56 { @msg.push(0); }
    my $bits = $orig-len * 8;
    for 0..7 -> $i { @msg.push(($bits +> (8 * $i)) +& 0xFF); }

    # ---- 初始化链接变量 ----
    my int $a0 = 0x67452301;
    my int $b0 = 0xEFCDAB89;
    my int $c0 = 0x98BADCFE;
    my int $d0 = 0x10325476;

    # ---- 逐 64 字节块处理 ----
    for @msg.rotor(64) -> @chunk {
        # 小端 32 位字
        my @M = flat @chunk.rotor(4).map(
            -> $w { $w[0] +| ($w[1] +< 8) +| ($w[2] +< 16) +| ($w[3] +< 24) });

        my int $A = $a0; my int $B = $b0; my int $C = $c0; my int $D = $d0;

        for 0..63 -> $i {
            my int $F; my int $g;
            if $i < 16 {
                $F = ($B +& $C) +| (($B +^ 0xFFFFFFFF) +& $D);
                $g = $i;
            }
            elsif $i < 32 {
                $F = ($D +& $B) +| (($D +^ 0xFFFFFFFF) +& $C);
                $g = (5 * $i + 1) % 16;
            }
            elsif $i < 48 {
                $F = $B +^ $C +^ $D;
                $g = (3 * $i + 5) % 16;
            }
            else {
                $F = $C +^ ($B +| ($D +^ 0xFFFFFFFF));
                $g = (7 * $i) % 16;
            }
            $F = ($F + $A + @K[$i] + @M[$g]) +& 0xFFFFFFFF;
            $A = $D;
            $D = $C;
            $C = $B;
            $B = ($B + rol($F, @S[$i])) +& 0xFFFFFFFF;
        }

        $a0 = ($a0 + $A) +& 0xFFFFFFFF;
        $b0 = ($b0 + $B) +& 0xFFFFFFFF;
        $c0 = ($c0 + $C) +& 0xFFFFFFFF;
        $d0 = ($d0 + $D) +& 0xFFFFFFFF;
    }

    # ---- 输出：四个字各按小端展开成十六进制（小写、零填充）----
    my $out = '';
    for $a0, $b0, $c0, $d0 -> $w {
        for 0..3 -> $i {
            $out ~= (($w +> (8 * $i)) +& 0xFF).fmt('%02x');
        }
    }
    $out
}

multi md5-hex(Str $s --> Str) is export {
    md5-hex($s.encode('utf-8'))
}
