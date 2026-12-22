# RakuPM::Reku —— 可选 Reku adapter（T0.3）
#
# 职责边界：
#   RakuPM 不 `use Reku`；只按 CLI/JSON 契约启动子进程调用 Reku。
#   查找顺序：RAKUPM_REKU（显式覆盖；指向不存在路径 = 强制不可用，供测试/禁用）
#             → <prefix>/bin（RAKUPM_TARGET 或 ~/.raku-pm）→ PATH。
#   任何失败（找不到 / 超时 / 非法 JSON / 非零退出）都不 die：
#   返回带 ok=False 的 Hash，由调用方决定提示与退出码，其他命令不受影响。

use JSON::Fast;
use RakuPM::Platform;

unit class RakuPM::Reku;

my $MIN-VERSION = v1.6.0;

has Str $.explicit;
has Bool $.disabled = False;
has Int $.timeout = 60;
has $!cached-path;
has Bool $!probed = False;

submethod TWEAK(:$path, :$prefix, :$timeout) {
    $!explicit = $path.Str if $path.defined;
    $!timeout = $timeout.Int if $timeout.defined && $timeout.Int > 0;
}

#| 在某目录中按平台可执行后缀找 Reku 客户端。
our sub candidate-in-dir(IO::Path $dir --> IO::Path) {
    return IO::Path unless $dir.defined && $dir.d;
    my @names = is-windows()
        ?? <reku.exe reku.bat reku.cmd reku.raku reku>
        !! <reku reku.raku reku.exe reku.bat reku.cmd>;
    for @names -> $n {
        my $p = $dir.add($n);
        return $p if $p.f;
    }
    IO::Path
}

#| 解析候选路径：相对/裸名只在显式设置时按路径或 PATH 查找。
method !resolve-explicit(Str $raw --> IO::Path) {
    my $s = $raw.trim;
    return IO::Path unless $s.chars;
    if $s.contains('/') || $s.contains('\\') || $s.starts-with('.') {
        my $p = $s.IO;
        return $p if $p.f;
        # Windows 下无后缀显式路径也试 PATHEXT 常见后缀
        if is-windows() && !$s.contains('.') {
            for <exe bat cmd raku> -> $ext {
                my $q := "$s.$ext".IO;
                return $q if $q.f;
            }
        }
        return IO::Path;
    }
    # 裸命令名：先在 PATH 里找
    for path-dirs() -> $d {
        my $p = candidate-in-dir($d.IO);
        return $p if $p.defined && $p.basename.lc eq $s.lc
                  || ($p.defined && $p.basename.lc.starts-with($s.lc ~ '.'));
    }
    return IO::Path;
}

#| 找到的 Reku 客户端路径；没有返回 IO::Path 类型对象。
method client-path(--> IO::Path) {
    return $!cached-path if $!probed;
    $!probed = True;

    if $!explicit.defined {
        # 构造时显式 :path = 固定指向该客户端（不存在也不回退）
        return $!cached-path = self!resolve-explicit($!explicit);
    }
    if %*ENV<RAKUPM_REKU>:exists {
        my $raw := (%*ENV<RAKUPM_REKU> // '').Str;
        # 显式设成空串 / 不存在路径 = 明确禁用，不再回退 PATH（测试与部署开关）
        return $!cached-path = self!resolve-explicit($raw);
    }

    my $target = (%*ENV<RAKUPM_TARGET> // '').Str;
    if !$target.chars {
        my $home := %*ENV<HOME> // %*ENV<USERPROFILE> // '';
        $target = "$home/.raku-pm" if $home.chars;
    }
    if $target.chars {
        my $p = candidate-in-dir($target.IO.add('bin'));
        return $!cached-path = $p if $p.defined;
    }
    for path-dirs() -> $d {
        my $p = candidate-in-dir($d.IO);
        return $!cached-path = $p if $p.defined;
    }
    $!cached-path = IO::Path;
}

method available(--> Bool) { self.client-path.defined }

#| 从 .bat/.cmd 启动器里解析它对子进程设置的环境变量（如 RAKULIB）。
#| 【为什么要有它】argv-for 对 raku-pm 生成的 .bat 启动器做了「拆包」优化：绕过
#| cmd，直接拿当前 raku 跑它包装的 .raku。但启动器的价值不只是一条命令行 ——
#| 它还会 `set "RAKULIB=inst#<前缀>/site"`，那正是 rakudo 找到已安装模块的入口。
#| 只拆命令行不搬环境变量，子进程就只剩 store 里的散装源码：Reku 1.24 现场
#| （2026-12-22）表现为 `use Reku::AST::Stats` 编译失败（New type Stash for
#| Scalar is not a mixin type）→ 版本探测拿到空串 → 当成「Reku 1.6+ 不可用」。
#| 这里只取「字面量赋值」；值里带 % 的是运行时展开（RAKUPM_PREV_LIB 那种），
#| 归下面的 `if defined X set "VAR=base,%X%"` 分支处理：别名指向的父进程变量
#| 非空时把原值追加在后面（与 cmd 的展开语义一致）。
method !launcher-env(IO::Path $p --> Hash) {
    my %env;
    my %alias;                       # 启动器内部别名 → 父进程变量名（set "X=%Y%"）
    return %env unless $p.defined && $p.f;
    my $ext := ($p.extension // '').lc;
    return %env unless $ext eq 'bat' || $ext eq 'cmd';
    my $txt = '';
    try { $txt = $p.slurp(:enc('utf8')) };
    return %env unless $txt.chars;
    for $txt.lines -> $line {
        my $s = $line.trim;
        if $s ~~ /:i ^ 'set "' (<[A..Z a..z]> <[A..Z a..z 0..9 _]>*) '=' '%' (<[A..Z a..z]> <[A..Z a..z 0..9 _]>*) '%' '"' $/ {
            %alias{~$0.uc} = ~$1.uc;
        }
        elsif $s ~~ /:i ^ 'set "' (<[A..Z a..z]> <[A..Z a..z 0..9 _]>*) '=' (<-[% "]>+) '"' $/ {
            my $name := ~$0.uc;
            %env{$name} = ~$1 unless $name.starts-with('RAKUPM_');
        }
        elsif $s ~~ /:i ^ 'if defined ' (\S+) ' set "' (<[A..Z a..z]> <[A..Z a..z 0..9 _]>*) '=' (<-[% "]>+) ',%' (\S+) '%' '"' $/ {
            my $cond := ~$0.uc;
            my $name := ~$1.uc;
            my $base := ~$2;
            my $ref  := ~$3.uc;
            next if $name.starts-with('RAKUPM_') || $cond ne $ref;
            my $src = %alias{$ref};
            my $parent := $src.defined ?? (%*ENV{$src} // '').Str !! '';
            %env{$name} = $parent.chars ?? $base ~ ',' ~ $parent !! $base;
        }
    }
    %env;
}

#| 构造实际 exec 前缀（按候选文件类型）。
method !argv-for(IO::Path $p, @args --> List) {
    my $ext := ($p.extension // '').lc;
    my $s = $p.absolute;
    if $ext eq 'raku' {
        return ($*EXECUTABLE.Str, $s, |@args).List;
    }
    # Windows .bat/.ps1 若是 raku-pm 启动器，优先解析出它包装的 .raku 源脚本，
    # 直接用当前 raku 执行：绕过 cmd 的中文代码页解码问题与二次引号解析。
    if $ext eq 'bat' || $ext eq 'cmd' || $ext eq 'ps1' {
        my $txt = '';
        try { $txt = $p.slurp(:enc('utf8')) } if $p.f;
        if $txt.chars {
            for $txt.lines -> $line {
                next unless $line.contains('raku ') || $line.contains('& raku');
                if $line ~~ /(<-[ " ' \t ]>+) '.raku'/ {
                    my $cand = ~$0;
                    $cand ~= '.raku' unless $cand.ends-with('.raku');
                    return ($*EXECUTABLE.Str, $cand, |@args).List if $cand.IO.f;
                }
            }
        }
    }
    if $ext eq 'bat' || $ext eq 'cmd' {
        # cmd /c 对"首尾引号"有特殊剥离规则：整条命令串用外层双引号包住。
        my sub q(Str $x) { '"' ~ $x.subst('"', '""', :g) ~ '"' }
        my $line := '"' ~ q($s) ~ ' ' ~ @args.map({ q($_.Str) }).join(' ') ~ '"';
        return ('cmd.exe', '/d', '/s', '/c', $line).List;
    }
    if $ext eq 'ps1' {
        return ('powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass',
                '-File', $s, |@args).List;
    }
    if $ext eq 'exe' {
        return ($s, |@args).List;
    }
    # 无扩展名：看首行 shebang 是否 raku
    my $shebang = '';
    try {
        my $fh = $p.open(:bin);
        my $head = $fh.read(128);
        $fh.close;
        my $txt = try { $head.decode('utf-8') } // '';
        $shebang = $txt.lines[0] // '';
    }
    if $shebang.starts-with('#!') && ($shebang.contains('raku') || $shebang.contains('perl6')) {
        return ($*EXECUTABLE.Str, $s, |@args).List;
    }
    return ($s, |@args).List;
}

#| 运行 Reku 子命令（绝不 die）。返回 %(ok, exit, out, err, reason, path)。
method run(@args, Int :$timeout = 0 --> Hash) {
    my $p = self.client-path;
    unless $p.defined {
        return %( ok => False, unavailable => True, exit => -1, out => '', err => '',
                 reason => 'reku 未找到（请 raku-pm install Reku，或设置 RAKUPM_REKU）',
                 path => '' );
    }
    my @argv = self!argv-for($p, @args>>.Str.List);
    # 启动器设置的环境变量（RAKULIB 等）要跟着 argv 一起搬（理由见 launcher-env）。
    # Proc::Async 的 :env 在 Windows 不生效（CODEBUDDY 坑清单），只能临时改 %*ENV：
    # 子进程在 start 时快照父进程环境，所以 start 之后 LEAVE 里还原即可。
    my %saved-env;
    for self!launcher-env($p).kv -> $k, $v {
        %saved-env{$k} = %*ENV{$k};
        %*ENV{$k} = $v;
    }
    LEAVE {
        for %saved-env.kv -> $k, $v {
            if $v.defined { %*ENV{$k} = $v } else { %*ENV{$k}:delete }
        }
    }
    my Int $secs := $timeout > 0 ?? $timeout !! $!timeout;
    my @out; my @err;
    my $proc;
    try {
        $proc = Proc::Async.new(|@argv);
        $proc.stdout.tap(-> $c { @out.push($c) });
        $proc.stderr.tap(-> $c { @err.push($c) });
        CATCH { default { return %( ok => False, exit => -1, out => '', err => '',
                                    reason => 'spawn failed: ' ~ .message, path => $p.absolute ) } }
    }
    my $start = try $proc.start;
    unless $start.defined {
        return %( ok => False, exit => -1, out => @out.join, err => @err.join,
                 reason => 'spawn failed', path => $p.absolute );
    }
    await Promise.anyof($start, Promise.in($secs));
    if $start.status ~~ Planned {
        try $proc.kill;
        return %( ok => False, exit => -1, out => @out.join, err => @err.join,
                 reason => "timeout>{$secs}s", timeout => True, path => $p.absolute );
    }
    my $res = try { await $start };
    my Int $code := ($res.defined && $res ~~ Proc) ?? $res.exitcode !! -1;
    %( ok => $code == 0, exit => $code, out => @out.join, err => @err.join,
       reason => '', path => $p.absolute );
}

#| 版本探测：返回 Str（失败返回 ''）。
#| 超时给 30s：Reku 启动要编译/加载整套模块，本机实测 5–20s（机器一忙就顶到 10s
#| 上限）；10s 的超时会让版本探测偶发拿到空串 → 被误判成「Reku 1.6+ 不可用」
#| → precomp 退化成无模块计划（t/receipt-json.t 2026-12-22 的失败现象之一）。
method version(--> Str) {
    my %r = self.run(('version',), :timeout(30));
    return '' unless %r<out>.defined;
    my $out := %r<out>.Str.trim;
    return '' unless $out ~~ /^ 'reku ' (<[0..9]>+ '.' <[0..9]>+ '.' <[0..9]>+)/;
    ~$0
}

#| 版本是否满足最低契约版本。
method compatible-version(Str $v --> Bool) {
    return False unless $v.chars;
    my ($a, $b, $c) = $v.split('.').map(*.Int);
    my ($x, $y, $z) = $MIN-VERSION.Str.split('.').map(*.Int);
    return True if $a > $x;
    return False if $a < $x;
    return True if $b > $y;
    return False if $b < $y;
    return $c >= $z;
}

method !parse-json-or-error(%r, Str $what --> Hash) {
    if %r<unavailable> {
        return %( ok => False, unavailable => True, error => %r<reason>,
                  findings => [], files => 0, baselined => 0, baseline-written => 0,
                  results => [], changed => 0 );
    }
    if %r<timeout> {
        return %( ok => False, error => "reku {$what} 超时（{%r<reason>}）",
                  findings => [], files => 0, baselined => 0, baseline-written => 0,
                  results => [], changed => 0 );
    }
    my $j := try from-json(%r<out>);
    if $j.defined && $j ~~ Hash {
        return $j;
    }
    my $detail := (%r<err>.lines.first(*.chars) // %r<out>.lines.first(*.chars) // '').trim;
    my $snip := $detail.chars > 120 ?? $detail.substr(0, 120) ~ '...' !! $detail;
    return %( ok => False, error => "reku {$what} 失败（exit {%r<exit>}）：输出不是合法 JSON"
                 ~ ($snip.chars ?? "（{$snip}）" !! ''),
              findings => [], files => 0, baselined => 0, baseline-written => 0,
              results => [], changed => 0 );
}

#| lint（结构化结果；带 --json）。字段见 Reku 1.6.0 契约。
method lint(IO::Path $path, Bool :$baseline = False, Bool :$write-baseline = False,
            Bool :$staged = False, Int :$jobs = 8, Str :$severity = 'info' --> Hash) {
    my @a = ('lint', $path.absolute.Str, '--json', '--jobs=' ~ ($jobs > 0 ?? $jobs !! 8),
             '--severity=' ~ $severity);
    @a.push('--baseline') if $baseline;
    @a.push('--write-baseline') if $write-baseline;
    @a.push('--staged') if $staged;
    self!parse-json-or-error(self.run(@a), 'lint');
}

#| fmt（结构化结果；带 --json）。check/write/staged 透传。
method fmt(IO::Path $path, Int :$jobs = 8, Int :$indent = 4, Int :$width = 80,
           Bool :$check = False, Bool :$write = False, Bool :$staged = False --> Hash) {
    my @a = ('fmt', $path.absolute.Str, '--json', '--jobs=' ~ ($jobs > 0 ?? $jobs !! 8),
             '--indent=' ~ $indent, '--width=' ~ $width);
    @a.push('--check') if $check;
    @a.push('--write') if $write;
    @a.push('--staged') if $staged;
    self!parse-json-or-error(self.run(@a), 'fmt');
}

#| check（结构化结果；带 --json）。
method check(IO::Path $path, Int :$jobs = 8, Str :$severity = 'info', Bool :$staged = False --> Hash) {
    my @a = ('check', $path.absolute.Str, '--json', '--jobs=' ~ ($jobs > 0 ?? $jobs !! 8),
             '--severity=' ~ $severity);
    @a.push('--staged') if $staged;
    self!parse-json-or-error(self.run(@a), 'check');
}

#| files（源文件枚举；带 --json）→ List of relative Str。失败返回空 List。
method files(IO::Path $path --> List) {
    my %r = self!parse-json-or-error(self.run(('files', $path.absolute.Str, '--json')), 'files');
    return () unless %r<ok>;
    @(%r<files> // ()).map(*.Str).List;
}

#| reach 原始 Hash（给后续预编译闭包用；失败返回空 Hash）。
method reach(IO::Path $root, Str :$entry!, Str :$mode = 'eval', Int :$timeout = 180 --> Hash) {
    my %r = self.run(('reach', $entry, $root.absolute.Str, '--mode=' ~ $mode, '--json'), :$timeout);
    if %r<unavailable> || %r<timeout> {
        return %( ok => False, error => (%r<reason> // 'reku unavailable') );
    }
    my $j := try from-json(%r<out>);
    return %( ok => False, error => 'reku reach 输出不是合法 JSON' )
        unless $j.defined && $j ~~ Hash;
    $j;
}
