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
    my $out := block();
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
    my $r := with-reku({ RakuPM::Reku.new.lint($base) }, $base.add('nope').absolute.Str);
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
    my $t0 := now;
    my %r = with-reku({ RakuPM::Reku.new(:timeout(1)).lint($base) }, $slow.absolute.Str);
    my $dt := now - $t0;
    nok %r<ok>, '超时 → ok=False';
    like %r<error>, /'超时'/, '错误说明指出超时';
    ok $dt < 8, "超时在限定时间内返回（实测 {$dt.Int}s）";
}

# ---------- .bat 启动器：拆包时必须把 RAKULIB 一起搬（Reku 1.24 现场，2026-12-22） ----------
# 背景：raku-pm 生成的 .bat 启动器会 `set "RAKULIB=inst#<前缀>/site"`，模块的预编译件
# 只在那个 Installation 仓库里。argv-for 为了绕过 cmd 直接拿当前 raku 跑包装的 .raku，
# 若不把 RAKULIB 补回去，子进程只剩 store 里的散装源码（`use Reku::AST::Stats` 编译失败）
# → 版本探测空串 → 被误判成「Reku 1.6+ 不可用」。下面两个断言就是那条链路的阴性对照：
# 探针只在 RAKULIB 正确时打印版本，没搬过来就 exit 3（bug 存在时这两条必红）。
{
    my $d = $base.add('bat-launcher');
    $d.mkdir;
    my $site := 'inst#/tmp/rakupm-fake-site';
    my $probe = $d.add('probe.raku');
    $probe.spurt(q:to/RAKU/.subst(/ '@SITE@' /, $site, :g), :enc('utf8'));
        my $want = @*ARGS[0] // '';
        my Str $lib = (%*ENV<RAKULIB> // '').Str;
        my Str $site = '@SITE@';
        if $want eq 'version' {
            say 'reku 1.7.0' and exit 0 if $lib eq $site;
            say 'reku 1.7.1' and exit 0 if $lib eq $site ~ ',userlib';
            note 'RAKULIB 没搬过来：[' ~ $lib ~ ']';
            exit 3;
        }
        exit 3;
        RAKU
    # 与 raku-pm 生成的启动器同构：先存旧 RAKULIB，再写死自己的 site，旧值非空则追加。
    my $bat = $d.add('probe.bat');
    $bat.spurt(q:to/BAT/.subst(/ '@PROBE@' /, $probe.absolute.Str, :g).subst(/ '@SITE@' /, $site, :g), :enc('utf8'));
        @echo off
        set "RAKUPM_PREV_LIB=%RAKULIB%"
        set "RAKULIB=@SITE@"
        if defined RAKUPM_PREV_LIB set "RAKULIB=@SITE@,%RAKUPM_PREV_LIB%"
        set "RAKUPM_RAKU=C:\\rakudo\\bin\\raku.exe"
        raku "@PROBE@" %*
        exit /b %RAKUPM_EXIT%
        BAT
    my $had = %*ENV<RAKULIB>:exists;
    my $saved = %*ENV<RAKULIB>;
    %*ENV<RAKULIB>:delete;
    my $v1 := RakuPM::Reku.new(:path($bat.absolute.Str)).version;
    is $v1, '1.7.0', '.bat 启动器拆包时搬运 RAKULIB（否则子进程找不到已装模块）';
    %*ENV<RAKULIB> = 'userlib';
    my $v2 := RakuPM::Reku.new(:path($bat.absolute.Str)).version;
    is $v2, '1.7.1', '父进程已有 RAKULIB 时按启动器语义追加在自己的 site 之后';
    if $had { %*ENV<RAKULIB> = $saved } else { %*ENV<RAKULIB>:delete }
    is (%*ENV<RAKULIB> // '<unset>'), ($had ?? ($saved // '<unset>') !! '<unset>'),
        '调用后父进程 RAKULIB 原样还原（不污染后续调用）';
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
    my $v := $a.version;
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
