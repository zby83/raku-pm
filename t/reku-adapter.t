use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Reku;
use JSON::Fast;

# t/reku-adapter.t — RakuPM::Reku 可选 adapter（T0.3）
# 覆盖：显式查找、缺失、超时、非法 JSON、非零退出、版本兼容判断、真实 Reku 契约。

my $base = $*TMPDIR.add("rakupm-reku-adapter-{$*PID}-" ~ now.floor);
$base.mkdir(:parents);
LEAVE {
    sub rm(IO::Path $d) {
        return unless $d.e;
        for $d.dir -> $e { $e.d ?? rm($e) !! (try $e.unlink) }
        try $d.rmdir;
    }
    rm($base) if $base.e;
}
sub mk(Str $name, Str $code) {
    my $p = $base.add($name);
    $p.spurt($code, :enc('utf8'));
    $p
}
sub with-reku(&block, Str $path) {
    my $saved = %*ENV<RAKUPM_REKU>;
    my $had = %*ENV<RAKUPM_REKU>:exists;
    %*ENV<RAKUPM_REKU> = $path;
    my $out = block();
    if $had { %*ENV<RAKUPM_REKU> = $saved } else { %*ENV<RAKUPM_REKU>:delete }
    $out
}

# ---------- 版本比较 ----------
is RakuPM::Reku.new.compatible-version('1.6.0'), True, '1.6.0 满足最低契约';
is RakuPM::Reku.new.compatible-version('1.5.2'), False, '1.5.2 过旧';
is RakuPM::Reku.new.compatible-version('2.0.0'), True, '2.0.0 兼容';
is RakuPM::Reku.new.compatible-version('1.10.0'), True, '1.10.0 兼容（数值比较非字典序）';
is RakuPM::Reku.new.compatible-version(''), False, '空版本不兼容';

# ---------- 缺失 ----------
{
    my $r = with-reku({ RakuPM::Reku.new.lint($base) }, $base.add('nope').absolute.Str);
    ok $r<unavailable>, '不存在路径 → unavailable=True';
    ok $r<error>.defined, '返回 error 说明';
    nok $r<ok>, 'ok=False';
    ok !with-reku({ RakuPM::Reku.new.available }, $base.add('nope').absolute.Str),
        '显式不存在路径 → available=False';
}

# ---------- 显式 .raku 夹具：正常 JSON ----------
{
    my $ok = mk('ok.raku', q:to/RAKU/);
    my $cmd = @*ARGS[0] // '';
    if $cmd eq 'version' { say 'reku 1.6.0'; exit 0 }
    if $cmd eq 'files' { say '{"ok":true,"root":".","count":2,"files":["a.rakumod","lib/b.rakumod"]}'; exit 0 }
    say '{"ok":true,"files":2,"findings":[],"baselined":0,"baseline-written":0,"changed":0,"results":[]}';
    exit 0;
    RAKU
    my $a = RakuPM::Reku.new(:path($ok.absolute.Str));
    ok $a.available, '显式路径可用';
    is $a.version, '1.6.0', 'version 解析 reku X.Y.Z';
    ok $a.compatible-version($a.version), '版本兼容';
    my %r = $a.lint($base);
    ok %r<ok>, 'lint 夹具 JSON 解析成功';
    is %r<files>, 2, 'lint 结构字段保留';
    is-deeply $a.files($base), ('a.rakumod', 'lib/b.rakumod').List, 'files 返回相对路径 List';
}

# ---------- 非法 JSON ----------
{
    my $bad = mk('bad.raku', q:to/RAKU/);
    say 'not-json-at-all';
    exit 0;
    RAKU
    my %r = with-reku({ RakuPM::Reku.new.lint($base) }, $bad.absolute.Str);
    nok %r<ok>, '非法 JSON → ok=False';
    like %r<error>, /'不是合法 JSON'/, '错误说明指出非法 JSON';
    ok %r<findings> ~~ Positional, 'findings 回退为空列表';
}

# ---------- 非零退出 ----------
{
    my $ex = mk('exit.raku', q:to/RAKU/);
    $*ERR.say('boom-from-fake');
    exit 3;
    RAKU
    my %r = with-reku({ RakuPM::Reku.new.fmt($base) }, $ex.absolute.Str);
    nok %r<ok>, '非零退出 → ok=False';
    like %r<error>, /'exit 3'/, '错误说明带退出码';
    like %r<error>, /'boom-from-fake'/, '错误说明带 stderr 首行';
}

# ---------- 超时 ----------
{
    my $slow = mk('slow.raku', q:to/RAKU/);
    sleep 30;
    RAKU
    my $t0 = now;
    my %r = with-reku({ RakuPM::Reku.new(:timeout(1)).lint($base) }, $slow.absolute.Str);
    my $dt = now - $t0;
    nok %r<ok>, '超时 → ok=False';
    like %r<error>, /'超时'/, '错误说明指出超时';
    ok $dt < 8, "超时在限定时间内返回（实测 {$dt.Int}s）";
}

# ---------- 真实 Reku 契约（同工作区 Reku 1.6+ 或 PATH 上的 reku） ----------
{
    my $repo = $*PROGRAM.parent.parent;
    my $reku = %*ENV<RAKUPM_REKU>;
    unless $reku.defined && $reku.chars {
        my $local = $repo.parent.add('Reku/bin/reku.raku');
        $reku = $local.f ?? $local.absolute.Str !! 'reku';
    }
    my $a = RakuPM::Reku.new(:path($reku));
    my $v = $a.version;
    if $a.compatible-version($v) {
        my $d = $base.add('real');
        $d.add('lib').mkdir(:parents);
        $d.add('lib/Real.rakumod').spurt("unit module Real;\nmy \$x=1;\nsay \$x;\n", :enc('utf8'));
        is-deeply $a.files($d), ('lib/Real.rakumod',).List, '真实 Reku files 契约';
        my %l = $a.lint($d);
        ok %l<ok>:exists && %l<findings> ~~ Positional, '真实 Reku lint JSON 契约';
        my %f = $a.fmt($d, :check(True));
        ok %f<changed> == 1, '真实 Reku fmt --json changed=1';
        ok %f<results>[0]<formatted>.contains('my $x = 1;'), '真实 Reku fmt JSON 含 formatted';
    }
    else {
        skip '本机无 Reku 1.6+（skill: 安装/指向本地 Reku 后重跑）', 4;
    }
}

done-testing;
