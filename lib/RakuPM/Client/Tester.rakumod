# RakuPM::Client::Tester — role（从 RakuPM::Client 拆出）

use RakuPM::Distribution;

unit role RakuPM::Client::Tester;
# 在源码目录上运行 t/ 下的测试（用 raku -I 同时加载源码 lib 与已装依赖）。
# 任一测试失败即中止安装（除非调用方已传 :no-test 跳过，或 :allow-test-failure
# 软通过 —— 后者只打 warning 不中断，给已知平台 bug 留逃生口）。
method !run-tests(RakuPM::Distribution $dist, IO::Path $source,
                  Bool :$allow-test-failure = False --> Nil) {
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

    # 测试辅助模块（如 HTTP::Tiny 的 HTTP::Tiny::Test）放在 t/lib 下，
    # 不在 lib/ 里。显式挂上，别指望 Rakudo 的隐式行为 —— 它是按【CWD】
    # 去找 t/lib 的，CWD 不对就会找到别处去（详见下面 :cwd）。
    my @inc = '-I', $lib.Str;
    @inc.push('-I', $source.add('t/lib').Str) if $source.add('t/lib').d;
    @inc.push('-I', $repo-spec);

    # 【关键】预编译阶段：native 包用 `is native(%?RESOURCES<libraries/...>)`
    # 定位动态库，而 %?RESOURCES 只在模块从 CompUnit::Installation 加载、或
    # 【已从源码目录预编译过】时才被填充。raku-pm 用 `raku -I lib` 从平铺源码
    # 目录跑测试，模块首次编译时 %?RESOURCES 为空 → is native(...) 拿到空
    # Slip → NativeCall 崩溃（"expected IO::Path but got Slip (Empty)"）。
    # zef 在构建阶段预编译了模块，把资源解析烘焙进 .precomp，测试复用该
    # 预编译就正常。这里照做：测试前先把本发行版提供的模块从源码目录
    # 预编译一次（与上面 @inc 同环境，保证预编译键一致、测试能复用）。
    # best-effort：预编译失败不中断 —— 退回「测试时现场编译」的旧行为。
    self!precompile-source($dist, $source, @inc);

    my @fails;   # 收集「重试也挂」的用例文件名（--allow-test-failure 时不中断）
    my $fail = 0;
    for @tests -> $test {
        if self!run-one-test($test, @inc, $source) {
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
        if self!run-one-test($test, @inc, $source) {
            say "    ✓ {$test.basename}（重试通过 —— 这个用例本身不稳定）";
        }
        else {
            note "    ✗ {$test.basename}（重试仍失败）";
            $fail++;
            @fails.push($test.basename);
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
        die "测试失败：{$dist.name} 有 $fail 个用例未通过（已自动重试过一次；"
          ~ "仍要用 --no-test 跳过，或用 --allow-test-failure 软通过）";
    }
}
# 测试前预编译本发行版提供的模块（best-effort）。
# 见 !run-tests 里的注释：native 包靠 %?RESOURCES<libraries/...> 定位动态库，
# 该资源元数据只在「从 CUR 加载」或「已从源码目录预编译过」时存在。从平铺
# 源码目录 `raku -I lib` 首次编译时 %?RESOURCES 为空 → NativeCall 崩溃。
# 这里用与测试相同的 @inc 把模块预编译一次，把资源解析烘焙进 .precomp，
# 测试复用该预编译即正常（zef 也是构建阶段预编译，机理一致）。
# 预编译失败不中断：退回「测试时现场编译」的旧行为，不影响非 native 包。
method !precompile-source(RakuPM::Distribution $dist, IO::Path $source, @inc --> Nil) {
    my @mods = $dist.provides;
    return unless @mods.elems;
    return unless $source.add('lib').d;
    # 用 `use` 触发预编译（不跑模块 INIT——预编译期不执行模块体）。
    # 模块名里可能含 ::，直接拼进 -e 的 use 语句即可。
    my $code = @mods.map({ "use $_;" }).join(' ') ~ q{ say 'precomp-ok'; };
    try {
        my $proc = run('raku', |@inc, '-e', $code, :out, :err);
        # 成功与否都不回显：失败只是退回旧行为，不是安装错误。
        $proc.out.close if $proc.out;
        $proc.err.close if $proc.err;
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
#     「$?FILE 相对性」的关键（Log::Async 12-context 依赖它），不能让；
#   · 折中成「超时后放弃等待」实测更糟 —— 外层的 run 会一直等子进程
#     及其后代持有的 stdout 管道关闭，孙子进程（sleep 300）不死就永远不返回。
# 要真正落地得走 shell wrapper（sh -c / cmd /c + cd + 路径转义）并杀进程树，
# 那会引入命令注入面，收益（防坏包挂死）配不上这个风险，暂不做。
method !run-one-test(IO::Path $test, @inc, IO::Path $source --> Bool) {
    # 【关键一】用【相对路径】调用测试文件（zef 语义）。zef 是在发行版根目录下
    # 跑 `raku t/foo.rakutest` 的，不少上游测试会把 $?FILE / callframe 的 file
    # 写进断言（实测 Log::Async 0.0.17 的 12-context.rakutest 期望
    # "file t/12-context.rakutest, line 18"）—— 传绝对路径的话编译器记录的
    # 就是绝对路径，这类用例【必然】失败，且重试也没用（不是偶发，是路径形态）。
    my $rel  = self.test-invocation-rel-path($test, $source);
    my @cmd  = 'raku', |@inc, $rel;
    # 【关键二】必须把工作目录切到包自己的源码目录。理由见调用处的注释，
    # 不设 :cwd 会让相对路径与 t/lib 全部错位 —— 那是「zef 能装、raku-pm
    # 装不了」的主因之一（zef 是在发行版根目录跑测试的）。
    my $proc = run(|@cmd, :cwd($source.Str), :out, :err);
    return True if $proc.exitcode == 0;
    note $proc.out.slurp(:close) if $proc.out;
    note $proc.err.slurp(:close) if $proc.err;
    False
}
