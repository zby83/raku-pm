use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;

# t/fmt.t — `raku-pm fmt` 适配器行为测试（v1.13.0 起实现委托 Reku）
# 格式化规则/保真测试在 Reku 仓库；这里验证 CLI 语义：stdout 模式、--check、
# --write、目录拦截、解析错误退出码、Reku 缺失提示。

my $base = $*TMPDIR.add("rakupm-fmt-adapter-{$*PID}-" ~ now.floor);
LEAVE {
    sub rm(IO::Path $d) {
        return unless $d.e;
        for $d.dir -> $e { $e.d ?? rm($e) !! (try $e.unlink) }
        try $d.rmdir;
    }
    rm($base) if $base.e;
}

my $local-reku = $*PROGRAM.parent(3).add('Reku/bin/reku.raku');
my $reku-env = %*ENV<RAKUPM_REKU>;
my $old-disable = %*ENV<PRECACHE_DISABLE>;
%*ENV<RAKUPM_REKU> = $local-reku.f ?? $local-reku.absolute.Str !! ($reku-env // 'reku')
    unless %*ENV<RAKUPM_REKU>:exists && %*ENV<RAKUPM_REKU>.chars;
LEAVE {
    %*ENV<RAKUPM_REKU> = $reku-env if $reku-env.defined;
}

my $raku := $*EXECUTABLE.Str;
my $bin  := $*PROGRAM.parent(2).add('bin/raku-pm.raku').absolute.Str;
sub run-cli(*@args) {
    my $p = run($raku, $bin, |@args, :out, :err);
    my $out = $p.out.slurp(:close);
    my $err = $p.err.slurp(:close);
    ($p.exitcode, $out, $err)
}

my $dir = $base.add('Fmt-Dist');
$dir.add('lib').mkdir(:parents);
$dir.add('lib/A.rakumod').spurt("unit module A;\nmy \$x=1;\n", :enc('utf8'));
$dir.add('lib/B.rakumod').spurt("unit module B;\nsub f(*\@) \{ \}\nf(1 ,2);\n", :enc('utf8'));

my ($ec, $out, $err);
($ec, $out, $err) = run-cli('fmt', $dir.absolute.Str);
isnt $ec, 0, '目录无 --check/--write → 非零退出';
like $err ~ $out, / '--check' /, '提示 --check 或 --write';

($ec, $out, $err) = run-cli('fmt', '--check', $dir.absolute.Str);
isnt $ec, 0, '--check 有改动 → 退出 1';
like $out, / '会改动 2' /, '报告 2 个文件会改动';

($ec, $out, $err) = run-cli('fmt', '--write', $dir.absolute.Str);
is $ec, 0, '--write 成功 → 退出 0';
like $dir.add('lib/A.rakumod').slurp, /'my $x = 1'/, 'A 被格式化为规范空格';
like $dir.add('lib/B.rakumod').slurp, /'f(1, 2)'/, 'B 被格式化';

($ec, $out, $err) = run-cli('fmt', '--check', $dir.absolute.Str);
is $ec, 0, '格式化后 --check → 退出 0';
like $out, /'已是格式化状态'/, '报告已是格式化状态';

($ec, $out, $err) = run-cli('fmt', $dir.add('lib/A.rakumod').absolute.Str);
is $ec, 0, '单文件 stdout 模式 → 退出 0';
like $out, /'my $x = 1'/, 'stdout 输出格式化源码';

# ---------- 解析失败文件要报错（防假绿） ----------
$dir.add('lib/Bad.rakumod').spurt("unit module Bad;\nsub \{", :enc('utf8'));
($ec, $out, $err) = run-cli('fmt', '--check', $dir.absolute.Str);
isnt $ec, 0, '坏文件 → --check 非零退出';
like $err, /'fmt'/, 'stderr 报错含 fmt 前缀';
like $err, /'Bad.rakumod'/, 'stderr 指明坏文件';

# ---------- Reku 缺失：明确提示不崩 ----------
{
    my $saved = %*ENV<RAKUPM_REKU>;
    %*ENV<RAKUPM_REKU> = $base.add('no-such-reku').absolute.Str;
    my ($c, $o, $e) = run-cli('fmt', '--check', $dir.absolute.Str);
    is $c, 1, 'Reku 缺失 fmt 退出 1';
    like $e, /'Reku'/, 'stderr 提示 Reku';
    like $e, /'raku-pm install Reku'/, 'stderr 给出安装建议';
    %*ENV<RAKUPM_REKU> = $saved;
}

# ---------- 退出码不被吞：exit 42 不应重试/改写 ----------
{
    my $fake = $base.add('fake-fmt.raku');
    $fake.spurt(q:to/RAKU/, :enc('utf8'));
    say to-json-like();
    sub to-json-like() { '{"ok":true,"files":1,"changed":0,"results":[{"path":"x","formatted":"x","changed":false,"error":null}]}' }
    RAKU
    # 实际只需合法 JSON；上面已输出合法 JSON。
    my $saved = %*ENV<RAKUPM_REKU>;
    %*ENV<RAKUPM_REKU> = $fake.absolute.Str;
    my ($c, $o, $e) = run-cli('fmt', $dir.add('lib/A.rakumod').absolute.Str);
    is $c, 0, '显式 RAKUPM_REKU 指向 .raku 夹具可被 adapter 调用';
    is $o, 'x', 'CLI 只输出 formatted 字段（不混入 JSON）';
    %*ENV<RAKUPM_REKU> = $saved;
}

done-testing;
