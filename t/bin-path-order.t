use Test;
use File::Temp;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Client::Reporter;
use RakuPM::Fs;

# `raku-pm env` 的「敲 raku-pm 实际跑哪一份」判定。
#
# 0.48.0 修的两件事，这里各钉一条：
#   ① 顺序以前来自 which/where 的输出，而 Windows 的 where 会按自己的顺序列
#      （实测：无扩展名 → .bat → .exe），与系统解析（PATHEXT：.EXE 优先）不符
#      → env 指错了「实际执行的那份」。现在自己按 PATH×PATHEXT 模拟解析。
#   ② 目录顺序优先于扩展名优先级：PATH 靠前的目录里的 .bat 胜过后一个目录里的 .exe。
#      这一点常被搞反 —— 只有**同一目录内**才是扩展名说了算。
#
# Reporter 是 role，直接构造宿主即可（只需要 target 访问器）。
# 注意 `:dirs([...])` 要显式写成数组：`:dirs($a, $b)` 会被解析成单个参数
# 传给 slurpy 数组、类型检查失败（写这条测试时踩到）。

class BinProbe does RakuPM::Client::Reporter {
    has IO::Path $.target is required;
}

plan 7;

my $root = $*TMPDIR.add("rakupm-binpath-{$*PID}");
LEAVE { rm-tree($root) if $root.defined && $root.e }

# ---------- 1. 目录顺序优先（跨目录）----------
{
    my $a = $root.add('a'); mkdir-p($a);
    my $b = $root.add('b'); mkdir-p($b);
    $a.add('cmd-a.bat').spurt('x');
    $b.add('cmd-a.exe').spurt('x');
    my $p = BinProbe.new(:target($root.add('tgt')));
    my @got = $p.detect-bin-on-path('cmd-a', :dirs([$a.absolute.Str, $b.absolute.Str]));
    is @got.elems, 2, '两个目录各有一个候选';
    is @got[0]<path>.IO.basename, 'cmd-a.bat',
       'PATH 靠前的目录优先（即使后面的目录里有 .exe）';
    is @got[1]<path>.IO.basename, 'cmd-a.exe', '第二个候选来自后面的目录';
}

# ---------- 2. 同一目录内：扩展名优先级（.exe 胜 .bat）----------
# 用户现场就是这三份并存：raku-pm 写的 bash wrapper + 它写的 .bat + zef 残留的 .exe
{
    my $dir-b = $root.add('c'); mkdir-p($dir-b);
    $dir-b.add('cmd-b').spurt('x');
    $dir-b.add('cmd-b.bat').spurt('x');
    $dir-b.add('cmd-b.exe').spurt('x');
    my $p = BinProbe.new(:target($root.add('tgt')));
    my @got = $p.detect-bin-on-path('cmd-b', :dirs([$dir-b.absolute.Str]));
    is @got.elems, 1, '同一目录只产生一个候选（只有它会被执行，其余都进不来）';
    is @got[0]<path>.IO.basename, 'cmd-b.exe',
       '同目录内 .exe 优先（PATHEXT）—— 这正是「升级了却还是旧版」的成因';
}

# ---------- 3. ours 标记：位于 <target>/bin 下才算「自装的」----------
{
    my $tgt = $root.add('tgt2');
    my $tb = $tgt.add('bin'); mkdir-p($tb);
    $tb.add('cmd-c.bat').spurt('x');
    my $p = BinProbe.new(:target($tgt));
    my @got = $p.detect-bin-on-path('cmd-c', :dirs([$tb.absolute.Str]));
    ok @got.elems && @got[0]<ours>, '位于 <target>/bin 下的候选被标记为 ours';
}

# ---------- 4. 目录里没有该命令 → 不产生候选 ----------
{
    my $e = $root.add('empty'); mkdir-p($e);
    my $p = BinProbe.new(:target($root.add('tgt')));
    is $p.detect-bin-on-path('nope', :dirs([$e.absolute.Str])).elems, 0,
       '空目录不产生候选';
}
