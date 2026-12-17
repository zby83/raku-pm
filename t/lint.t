use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use JSON::Fast;

# t/lint.t — `raku-pm lint` 适配器行为测试（v1.13.0 起实现委托 Reku）
# 规则本身测试在 Reku 仓库；这里只验证 RakuPM 的 CLI 转发/退出码/基线/缺失降级。

my $level = 1;
my $base = $*TMPDIR.add("rakupm-lint-adapter-{$*PID}-" ~ now.floor);
LEAVE {
    sub rm(IO::Path $d) {
        return unless $d.e;
        for $d.dir -> $e { $e.d ?? rm($e) !! (try $e.unlink) }
        try $d.rmdir;
    }
    rm($base) if $base.defined && $base.e;
}
sub mk(IO::Path $p, Str $content = '') {
    $p.parent.mkdir(:parents);
    $p.spurt($content, :enc('utf8'));
}

# 优先用同工作区的 Reku 开发树（若存在）；否则 PATH 上的 reku。
my $local-reku = $*PROGRAM.parent(3).add('Reku/bin/reku.raku');
my $reku-env = %*ENV<RAKUPM_REKU>;
%*ENV<RAKUPM_REKU> = $local-reku.f ?? $local-reku.absolute.Str !! ($reku-env // 'reku')
    unless %*ENV<RAKUPM_REKU>:exists && %*ENV<RAKUPM_REKU>.chars;
LEAVE {
    %*ENV<RAKUPM_REKU> = $reku-env if $reku-env.defined;
}

my $bin = $*PROGRAM.parent(2).add('bin/raku-pm.raku');
sub run-cli(*@args, :%env) {
    my $p = run('raku', $bin.absolute.Str, |@args, :out, :err, |%env);
    my $out = $p.out.slurp(:close);
    my $err = $p.err.slurp(:close);
    ($p.exitcode, $out, $err)
}

# ---------- 夹具 ----------
my $root = $base.add('Demo-Dist');
mk($root.add('lib/Demo/Util.rakumod'), "unit module Demo::Util;\nour sub helper() is export { 1 }\n");
mk($root.add('lib/Bad.rakumod'), q:to/RAKU/);
unit module Bad;
use JSON::Fast;
my $unused = 1;
RAKU
mk($root.add('lib/Broken.rakumod'), "unit module Broken;\nsub \{\n");

my ($ec, $out, $err) = run-cli('lint', $root.absolute.Str);
is $ec, 1, '有发现时 CLI 退出码 1';
like $out, /'prefer-bind'/, 'CLI 输出规则标签 prefer-bind';
like $out, /'parse-error'/, 'CLI 输出 parse-error 硬错误';
like $out, /'发现'/, 'CLI 输出发现汇总';

my $clean = $base.add('Clean-Dist');
mk($clean.add('lib/Clean.rakumod'), q:to/RAKU/);
unit module Clean;
class K {
    method m(Int $x --> Int) { $x }
}
my $v := 1;
say $v;
RAKU
($ec, $out, $err) = run-cli('lint', $clean.absolute.Str);
is $ec, 0, '无发现时 CLI 退出码 0';
like $out, /'未发现问题'/, 'CLI 干净时输出未发现问题';

# ---------- baseline ----------
($ec, $out, $err) = run-cli('lint', '--write-baseline', $root.absolute.Str);
my $bl-file = $root.add('lint-baseline.json');
ok $bl-file.e, '--write-baseline 写出 lint-baseline.json';
like $out, /'基线已写入'/, '打印基线写入提示';

($ec, $out, $err) = run-cli('lint', '--baseline', $root.absolute.Str);
is $ec, 1, '--baseline：仅剩 parse-error 仍退出 1';
like $out, /'基线豁免'/, '打印基线豁免计数';
unlike $out, /'prefer-bind'/, '基线内建议不再显示';

# ---------- Reku 缺失：明确提示，不崩其他命令 ----------
{
    my $saved = %*ENV<RAKUPM_REKU>;
    %*ENV<RAKUPM_REKU> = $base.add('no-such-reku').absolute.Str;
    my ($c, $o, $e) = run-cli('lint', $clean.absolute.Str);
    is $c, 1, 'Reku 缺失时 lint 退出 1 而非崩溃';
    like $e, /'Reku'/, 'stderr 提示 Reku 未找到';
    like $e, /'raku-pm install Reku'/, 'stderr 给出安装建议';
    my ($c2, $o2, $e2) = run-cli('version');
    is $c2, 0, 'Reku 缺失不影响 version 命令';
    like $o2, /'raku-pm'/, 'version 正常输出';
    %*ENV<RAKUPM_REKU> = $saved;
}

# ---------- --staged 透传 ----------
{
    my $sg = $base.add('Staged-Dist');
    mk($sg.add('lib/Only.rakumod'), "unit module Only;\nmy \$lonely = 1;\n");
    run('git', 'init', $sg.absolute.Str, :out, :err);
    run('git', '-C', $sg.absolute.Str, 'add', 'lib/Only.rakumod', :out, :err);
    my ($c, $o, $e) = run-cli('lint', '--staged', $sg.absolute.Str);
    is $c, 0, '--staged 无基线时仅建议不阻断（exit 0）';
    like $o, /'prefer-bind'/, '--staged 只查暂存文件并报告';
}

done-testing;
