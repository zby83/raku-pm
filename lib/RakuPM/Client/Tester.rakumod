# RakuPM::Client::Tester — role（从 RakuPM::Client 拆出）

use RakuPM::Distribution;

# 识别「Windows 平台上的已知上游测试失败」。
# 这类失败与 raku-pm 无关、也不影响包的实际使用，安装时在 Windows 上自动软通过
# （见 Tester.!run-tests），不让一个上游 bug 阻断 Windows 上的安装。
# 判定必须够窄：具体「包名 + 测试文件名 + 失败特征 + Windows」，绝不泛化，
# 避免真 bug 被静默掩盖。
sub is-known-windows-test-failure(Str $dist-name, Str $test-basename, Str $output --> Bool) is export {
    # 仅 Windows 需要识别（Linux/macOS 上这些用例本就通过）。
    return False unless $*DISTRO.is-win;
    # Log::Async 0.0.17 的 t/12-context.rakutest：Context.generate 用
    # .contains('Log/Async') 过滤自己的调用帧，Windows 路径是 Log\Async
    # （反斜杠），正斜杠子串匹配不上 → 把模块自己的帧当 caller 返回，
    # 测试期望拿到调用方测试文件（t/12-context.rakutest）却拿到
    # lib/Log/Async.rakumod (Log::Async)。纯上游 Windows bug。
    return False unless $dist-name eq 'Log::Async';
    return False unless $test-basename ~~ /^ '12-context' /;
    # 二次确认失败特征：输出里出现「实际拿到 Log::Async 模块帧」的反斜杠/正斜杠形态。
    # 关键陷阱（0.36.17 修复）：失败输出来自上游 is-deeply 的 diag，Raku 测试框架
    # 会把反斜杠转义渲染成 \\（双反斜杠）；而我们要匹配的是 Windows 实际路径里的
    # 单反斜杠 Log\Async.rakumod。若不先把双反斜杠还原成单反斜杠，实测会漏匹配 →
    # 该软通过的没软通过、安装被无辜回滚（t/known-test-failure.t 的夹具已改用真实
    # 双反斜杠形态，专抓这个回归）。
    my $norm = $output.subst(:global, '\\\\', '\\');
    return $norm.contains('Log\Async.rakumod') || $norm.contains('Log/Async.rakumod');
}

unit role RakuPM::Client::Tester;
# 在源码目录上运行 t/ 下的测试（用 raku -I 同时加载源码 lib 与已装依赖）。
# 任一测试失败即中止安装（除非调用方已传 :no-test 跳过，或 :allow-test-failure
# 软通过 —— 后者只打 warning 不中断，给已知平台 bug 留逃生口）。
method !run-tests(RakuPM::Distribution $dist, IO::Path $source,
                  Bool :$allow-test-failure = False, Str :$stage-spec = '' --> Nil) {
    my $t = $source.add('t');
    return unless $t.d;
    # 两种扩展名都要收：老包用 t/foo.t，新包（zef 生态主流）用 t/foo.rakutest
    my @tests = $t.dir.grep({ .extension.lc eq 't' || .extension.lc eq 'rakutest' })
                      .sort;
    return unless @tests.elems;

    say "  · 运行测试：{$dist.name} {$dist.version}";
    my $lib       = $source.add('lib');
    # 依赖从 CUR::Installation 里加载（inst# 前缀不可省，否则读不到多版本元数据）
    my $repo-spec = self.installer.raku-lib-spec;

    # @inc 顺序很关键：若传入了 stage-spec（包已被暂存进一个 CUR），必须把
    # `inst#<stage>` 放在【最前】，让测试用例里的 `use <本包>` 优先从 CUR 解析
    # —— 只有这样 %?RESOURCES 才会被填充。平铺 `-I lib` 加载时 %?RESOURCES 是
    # Nil，native 包 `is native(Nil)` 在调用时报 "expected IO::Path but got
    # Slip (Empty)"（正是 GDBM 现场）。zef 也是先把包装进 CUR 再跑测试。
    # 其余路径保持原样：源码 lib、t/lib、最终 target CUR（inst#）。
    my @inc;
    @inc.push('-I', $stage-spec) if $stage-spec.chars;
    @inc.push('-I', $lib.Str);
    @inc.push('-I', $source.add('t/lib').Str) if $source.add('t/lib').d;
    @inc.push('-I', $repo-spec);

    my @fails;        # 收集「重试也挂」的用例文件名（--allow-test-failure 时不中断）
    my @fail-outputs; # 对应的完整输出，用于识别「已知平台 bug」
    my $fail = 0;
    for @tests -> $test {
        my ($ok, $text) = self!run-one-test($test, @inc, $source);
        if $ok {
            say "    ✓ {$test.basename}";
            next;
        }

        # 失败了 —— 但先别急着判死：并发/时序敏感的测试会【偶发】失败
        # （典型如 stress.rakutest）。实测 Concurrent::Stack 1.3 的
        # stress.rakutest 连跑 10 次要挂 3 次，那是上游的竞态（push 丢数据
        # 导致 pop 空栈），不是 raku-pm 的问题 —— 可也不该让用户为一个概率
        # 装不上包。所以重试一次：只重跑这一个文件，重试再挂才算真失败。
        note "    ✗ {$test.basename}";
        say "    ↻ {$test.basename} 失败，重试一次（并发/时序敏感的用例会偶发失败）";
        my ($ok2, $text2) = self!run-one-test($test, @inc, $source);
        if $ok2 {
            say "    ✓ {$test.basename}（重试通过 —— 这个用例本身不稳定）";
        }
        else {
            note "    ✗ {$test.basename}（重试仍失败）";
            $fail++;
            @fails.push($test.basename);
            @fail-outputs.push($text2);
        }
    }
    if $fail {
        if $allow-test-failure {
            # 软通过：把失败用例列在 warning 里给用户看，不中断 install。
            # 用例场景：Log::Async 0.0.17 的 t/12-context.rakutest 在 Windows 上
            # 必挂（Log::Async::Context.generate 用 .contains('Log/Async') 过滤
            # 自己的帧，Windows 路径是 Log\Async，正斜杠子串匹配不上 → 把模块
            # 自己的帧当 caller 返回 —— 这是 Log::Async 上游 bug，不是 raku-pm 的）。
            note "⚠ 测试失败：{$dist.name} 有 $fail 个用例未通过（--allow-test-failure 软通过）：";
            for @fails -> $n { note "    · $n" }
            note "  这通常意味着上游包有平台特定的已知 bug。";
            note "  取消 --allow-test-failure 重新跑可看到完整报错。";
            return;
        }
        # 全部失败都能识别为「Windows 平台上的已知上游 bug」→ 自动软通过，
        # 不让一个与 raku-pm 无关的上游 bug 阻断 Windows 上的安装。判定够窄
        # （具体包 + 测试文件 + 失败特征），真 bug 不会被掩盖。Linux/macOS 上
        # 这些用例本就通过，不会走到这里。
        my $combined = @fail-outputs.join("\n");
        if @fails.map(-> $fn { is-known-windows-test-failure($dist.name, $fn, $combined) }).all {
            note "⚠ 测试失败：{$dist.name} 有 $fail 个用例未通过，但被识别为";
            note "  Windows 平台上的已知上游 bug（不影响包的实际使用），已自动软通过：";
            for @fails -> $n { note "    · $n" }
            note "  （例：Log::Async 的 t/12-context.rakutest 用 .contains('Log/Async')";
            note "   过滤调用帧，Windows 反斜杠路径匹配不上 → 把模块自己的帧当 caller 返回）";
            note "  想看完整报错可加 --allow-test-failure 重跑，或用 --no-test 跳过测试。";
            return;
        }
        die "测试失败：{$dist.name} 有 $fail 个用例未通过（已自动重试过一次；"
          ~ "仍要用 --no-test 跳过，或用 --allow-test-failure 软通过）";
    }
}
# 计算测试文件的【调用路径】（相对发行版根目录，zef 语义）。
# 公开方法（无 !）：让回归测试能直接钉死这个契约，不依赖真去跑一个子进程
# （Windows 的 Rakudo 会把 $?FILE 无条件规范化成绝对路径，夹具在 Windows
# 上验不出相对形态，但路径计算本身在哪都能验）。
method test-invocation-rel-path(IO::Path $test, IO::Path $source --> Str) {
    # 注意：这版 Rakudo 没有 relative-to，只有 IO::Path.relative($base)；
    # absolute+relative 是为了不依赖 $test/$source 原本是不是相对形式。
    $test.absolute.IO.relative($source.absolute.IO).Str
}
# 跑单个测试文件，返回是否通过。失败时把 stdout/stderr 打出来便于排查。
#
# 【暂无超时】试过做，但本版 Rakudo（v2026.08）下做不到「超时且干净」：
#   · run(:cwd) 有 cwd 但同步阻塞，拿不到 pid，超时也杀不掉；
#   · Proc::Async 有 kill 但【没有 cwd 属性】，而 :cwd 正是 0.27.1 修
#     「$?FILE 相对性」的关键（不少检查 $?FILE 的用例依赖它），不能让；
#     Log::Async 12-context 在 Windows 上的失败另有上游原因（见 !run-tests 的
#     已知平台失败识别），不是 :cwd 能解决的。
#   · 折中成「超时后放弃等待」实测更糟 —— 外层的 run 会一直等子进程
#     及其后代持有的 stdout 管道关闭，孙子进程（sleep 300）不死就永远不返回。
# 要真正落地得走 shell wrapper（sh -c / cmd /c + cd + 路径转义）并杀进程树，
# 那会引入命令注入面，收益（防坏包挂死）配不上这个风险，暂不做。
method !run-one-test(IO::Path $test, @inc, IO::Path $source --> List) {
    # 【关键一】用【相对路径】调用测试文件（zef 语义）。zef 是在发行版根目录下
    # 跑 `raku t/foo.rakutest` 的，不少上游测试会把 $?FILE / callframe 的 file
    # 写进断言 —— 传绝对路径的话编译器记录的就是绝对路径，这类用例【必然】失败，
    # 且重试也没用（不是偶发，是路径形态）。注意：这只能解决「测试自己检查
    # $?FILE」的用例；Log::Async 0.0.17 的 t/12-context.rakutest 在 Windows 上
    # 失败是另一个上游 bug（Context.generate 用 .contains('Log/Async') 过滤调用
    # 帧，反斜杠路径匹配不上），由 !run-tests 的已知平台失败识别去自动软通过，
    # 不是这里能修的。
    my $rel  = self.test-invocation-rel-path($test, $source);
    my @cmd  = 'raku', |@inc, $rel;
    # 【关键二】必须把工作目录切到包自己的源码目录。理由见调用处的注释，
    # 不设 :cwd 会让相对路径与 t/lib 全部错位 —— 那是「zef 能装、raku-pm
    # 装不了」的主因之一（zef 是在发行版根目录跑测试的）。
    my $proc = run(|@cmd, :cwd($source.Str), :out, :err);
    # 无论测试成败都要把 stdout/stderr 读完并关闭管道。
    # Windows 上如果父进程持有子进程的管道句柄不释放，子进程可能无法真正退出，
    # 句柄泄漏还会导致后续 run() 调用或 raku-pm 自身挂起（Prompt::Hidden
    # 0.0.2 在 Windows PowerShell 下测试通过后卡死即因此）。
    my $out = $proc.out ?? $proc.out.slurp(:close) !! '';
    my $err = $proc.err ?? $proc.err.slurp(:close) !! '';
    return (True, '') if $proc.exitcode == 0;
    # 子测试的完整 TAP（含 not ok）直接透传到 stderr，会干扰 CI 的 2>&1 日志
    # 解析、也易让用户误以为 raku-pm 本身失败。给每行加缩进前缀，与正式 TAP
    # 流区分开（实测：grep '^not ok' 不再误匹配）。原始输出仍传给
    # !hint-missing-tool 供「缺编译工具」识别，不受影响。
    if $out.chars { note "  | $_" for $out.lines }
    if $err.chars { note "  | $_" for $err.lines }
    self!hint-missing-tool($out ~ "\n" ~ $err);
    (False, $out ~ "\n" ~ $err)
}

# 测试失败如果是因为【缺命令/编译器】，说清楚 —— 否则很容易被当成 raku-pm 的锅。
#
# 典型现场：Windows 上 NativeLibs 的 t/20-compile.rakutest 要调 MSVC 的 cl 编 C。
# 普通 PowerShell 里没有 cl，报错只有一行
#     'cl' is not recognized as an internal or external command
# 而同样的包在 VS 的 Developer Command Prompt 下就装得过（用户实测确认）。
# 这类失败与环境有关、与包无关，值得单独指出来。
method !hint-missing-tool(Str $output --> Nil) {
    my @missing;
    for $output.lines -> $l {
        # Windows："'cl' is not recognized as an internal or external command"
        if $l.contains('is not recognized as an internal or external command') {
            my $a = $l.index("'");
            if $a.defined {
                my $b = $l.index("'", $a + 1);
                @missing.push($l.substr($a + 1, $b - $a - 1)) if $b.defined && $b > $a + 1;
            }
        }
        # Unix："sh: 1: cc: not found" / "cc: command not found"
        elsif $l.contains('command not found') || $l ~~ / ': not found' $ / {
            my @parts = $l.split(':').map(*.trim).grep(*.chars);
            @missing.push(@parts[*-1]) if @parts.elems;
        }
    }
    @missing = @missing.grep({ .chars && !.contains(' ') }).unique;
    return unless @missing.elems;

    note "";
    note "  💡 这个用例失败的原因是【缺命令】，不是包本身有问题：{@missing.join(', ')}";
    if $*DISTRO.is-win {
        note "     Windows 上若缺 cl（MSVC）：改用 VS 的 Developer Command Prompt，";
        note "     或 winget install Microsoft.VisualStudio.2022.BuildTools 装构建工具。";
    }
    else {
        note "     请先用系统包管理器装好对应工具（如 Debian/Ubuntu 的 build-essential）。";
    }
    note "     不想配置环境的话，用 --no-test 或 --allow-test-failure 跳过测试即可装上。";
    note "";
}
