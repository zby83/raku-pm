use lib 'lib';
use Test;

# P1 三个只读命令的回归：outdated / doctor / completions。
# 三者都不写任何东西（不进写锁、不改账本、不改 CUR），纯检查 / 纯输出。

sub rmrf(IO::Path $p) {
    return unless $p.e;
    if $p.d { rmrf($_) for $p.dir; try { $p.rmdir } }
    else    { try { $p.unlink } }
}

my $raku = $*EXECUTABLE.Str;
my $bin  = $*PROGRAM.parent.parent.add('bin/raku-pm.raku').absolute.Str;

sub run-cli(*@args) {
    my $p = run($raku, '-Ilib', $bin, |@args, :out, :err);
    my $out = $p.out.slurp(:close);
    my $err = $p.err.slurp(:close);
    ($p.exitcode, $out, $err)
}

my $tmp = $*TMPDIR.add("rakupm-p1-{$*PID}");
$tmp.mkdir;
LEAVE { rmrf($tmp) }

# ---- outdated：空前缀不报错，给出明确结论 ----
{
    my $tgt = $tmp.add('empty').absolute.Str;
    my ($code, $out, $err) = run-cli('outdated', "--target=$tgt");
    is $code, 0, 'outdated 退出码 0';
    my $all = $out ~ $err;
    ok $all.contains('还没有通过 raku-pm 安装任何包')
        || $all.contains('全部已是最新'),
       'outdated 在空前缀下给出明确结论';
}

# ---- doctor：五个小节都出现，退出码 0 ----
{
    my $tgt = $tmp.add('doctor').absolute.Str;
    my ($code, $out, $err) = run-cli('doctor', "--target=$tgt");
    is $code, 0, 'doctor 退出码 0';
    my $all = $out ~ $err;
    for '〔1/5〕RAKULIB', '〔2/5〕PATH', '〔3/5〕残留暂存',
        '〔4/5〕账本', '〔5/5〕运行环境', '总评' -> $sec {
        ok $all.contains($sec), "doctor 含小节：$sec";
    }
}

# ---- completions：四种 shell 都生成，且包含新命令 ----
{
    my ($b-code, $b-out, $b-err) = run-cli('completions', 'bash');
    is $b-code, 0, 'completions bash 退出码 0';
    ok ($b-out ~ $b-err).contains('_raku_pm'), 'bash 补全含 _raku_pm 函数';
    ok ($b-out ~ $b-err).contains('outdated')
        && ($b-out ~ $b-err).contains('doctor')
        && ($b-out ~ $b-err).contains('completions'),
       'bash 补全含三个新命令';

    # B1 回归：补全命令清单取自 %CMD_FLAGS 单一事实来源，'update' 此前漏进了
    # %CMD_FLAGS（命令实现了、help 也写了，但补全脚本里没有）。这里钉死它必须出现。
    ok ($b-out ~ $b-err).contains('update'),
       'bash 补全含 update（B1：补全脚本与 %CMD_FLAGS 同一来源）';

    my ($f-code, $f-out, $f-err) = run-cli('completions', 'fish');
    is $f-code, 0, 'completions fish 退出码 0';
    ok ($f-out ~ $f-err).contains('complete -c raku-pm'), 'fish 补全含 complete -c raku-pm';

    my ($z-code, $z-out, $z-err) = run-cli('completions', 'zsh');
    is $z-code, 0, 'completions zsh 退出码 0';
    ok ($z-out ~ $z-err).contains('bashcompinit'), 'zsh 补全含 bashcompinit 引导';

    my ($p-code, $p-out, $p-err) = run-cli('completions', 'pwsh');
    is $p-code, 0, 'completions pwsh 退出码 0';
    ok ($p-out ~ $p-err).contains('Register-ArgumentCompleter'),
       'pwsh 补全含 Register-ArgumentCompleter';
}

# ---- completions：不支持的 shell 报错（不静默） ----
{
    my ($code, $out, $err) = run-cli('completions', 'tcsh');
    isnt $code, 0, 'completions 不支持的 shell 非 0 退出';
    ok ($out ~ $err).contains('不支持的 shell'), '报错说明不支持的 shell';
}

done-testing;
