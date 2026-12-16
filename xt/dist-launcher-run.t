use Test;
use File::Temp;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Installer::ShellTemplates;
use RakuPM::Platform;
use RakuPM::Fs;

# 真跑一遍第三方发行版 bin 的「自带 RAKULIB」启动器（1.12.0 新增），验证：
#   · 不设 RAKULIB 时，启动器自己把 inst#<target>/site 塞进链里 —— 这是
#     「装完就能敲」的关键（WSL 现场：装完 reku version 直接 Could not find
#     Reku::Reach，因为模块在独立前缀仓库里、脚本自己 use 不到）；
#   · 用户已有的 RAKULIB 追加保留（与自装 wrapper 同一语义，见 wrapper-rakulib-run.t）；
#   · 参数原样透传、**不注入** --target（与自装 wrapper 的区别）；
#   · 退出码原样透传（CLI 正常失败 exit 1/3 不能被启动器吞掉）。
# t/installer-shell-templates.t 只断言生成文本，验不了 shell 语义，所以放 xt/。
# bash 探测逻辑与 wrapper-rakulib-run.t 相同：要真 bash，Windows 上排除 WSL。

sub find-real-bash(--> IO::Path) {
    my $git = find-executable('git');
    if $git.defined {
        my $root = $git.parent.parent;
        for $root.add('bin', 'bash.exe'), $root.add('usr', 'bin', 'bash.exe') -> $c {
            return $c if $c.e;
        }
    }
    for < bash bash.exe > -> $n {
        my $p = find-executable($n);
        next unless $p.defined;
        my $s = $p.Str.lc;
        next if $s.contains('system32') || $s.contains('windowsapps');
        return $p;
    }
    IO::Path
}

my $bash = find-real-bash;
unless $bash.defined {
    skip '找不到可用的 Git Bash（WSL 的 bash 不算），跳过真实执行验证；文本层由 t/installer-shell-templates.t 覆盖', 8;
    exit 0;
}

plan 8;

my $root = $*TMPDIR.add("rakupm-dist-launch-{$*PID}");
LEAVE { rm-tree($root) if $root.defined && $root.e }

# 假发行版入口：store/Foo/1.2.3/bin/foo.raku —— 打印它看到的 RAKULIB、参数、并退出 3。
my $entry = $root.add('store', 'Foo', '1.2.3', 'bin', 'foo.raku');
mkdir-p($entry.parent);
$entry.spurt(
    q{say 'SEEN=' ~ (%*ENV<RAKULIB> // '(none)');} ~ "\n" ~
    q{say 'ARGS=' ~ @*ARGS.join('|');} ~ "\n" ~
    q{exit 3;} ~ "\n");

my &fwd = -> $p { $p.absolute.Str.subst('\\', '/', :g) };
my $site := fwd($root.add('site'));
my $body := dist-bash-body($site, $*EXECUTABLE.Str.subst('\\', '/', :g), fwd($entry), 'Foo 1.2.3');
my $sh = $root.add('foo.sh');
$sh.spurt($body);

my $bash-x := fwd($bash);
my $sh-x   := fwd($sh);

sub run-launcher(Str $pre --> List) {
    my $script := ($pre.chars ?? "{$pre}; " !! '') ~ "'{$bash-x}' '{$sh-x}' a b";
    my $p = run($bash.Str, '-c', $script, :out, :err);
    my $out = $p.out.slurp(:close);
    my $err = $p.err.slurp(:close);
    ($p.exitcode, $out, $err)
}

# 1) 语法
{
    my $p = run($bash.Str, '-n', $sh-x, :out, :err);
    $p.out.slurp(:close);
    my $err = $p.err.slurp(:close);
    is $p.exitcode, 0, 'bash -n 通过（生成的 dist 启动器语法正确）' or diag $err;
}

# 2) 用户没设 RAKULIB → 启动器自己塞进 inst#<site>
{
    my ($rc, $out, $err) = run-launcher('unset RAKULIB');
    is $rc, 3, '不带 RAKULIB：正常执行并把子进程退出码 3 原样透传' or diag $err;
    is $out.lines[0].trim, "SEEN=inst#{$site}",
       '不带 RAKULIB：模块链里只有 raku-pm 的 site（装完就能敲，无需用户配 RAKULIB）';
    is $out.lines[1].trim, 'ARGS=a|b',
       '参数原样透传（"$@"），且不注入 --target（与自装 wrapper 的区别）';
}

# 3) 用户设有 RAKULIB → 追加保留，site 仍在前
{
    # 用带盘符的 Windows 路径：MSYS2 在 spawn Windows raku 时会把 POSIX 风格
    # （/tmp/...）的值翻译成 C:/Users/.../Temp/...，用盘符路径可以免掉这层干扰，
    # 直接断言「追加在 site 之后、内容原样」。
    my ($rc, $out, $err) = run-launcher("export RAKULIB='C:/users-own-repo'");
    is $rc, 3, '带原 RAKULIB：正常执行，退出码透传';
    is $out.lines[0].trim, "SEEN=inst#{$site},C:/users-own-repo",
       '原 RAKULIB 被追加在 raku-pm 的 site 之后（不是整条替换）';
}

# 4) 入口缺失（store 被清）时给出人话而不是裸报错
{
    my $sh2 = $root.add('foo-missing.sh');
    $sh2.spurt(dist-bash-body($site, $*EXECUTABLE.Str.subst('\\', '/', :g),
        fwd($root.add('store', 'Foo', '9.9.9', 'bin', 'foo.raku')), 'Foo 9.9.9'));
    my $p = run($bash.Str, '-c', "'{$bash-x}' '{fwd($sh2)}'", :out, :err);
    my $err = $p.err.slurp(:close);
    is $p.exitcode, 127, 'store 源文件缺失 → 127，且给一句话';
    ok $err.contains('不存在'), '缺失提示里带人话（重装即可）';
}
