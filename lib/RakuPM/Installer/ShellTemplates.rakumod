# RakuPM::Installer::ShellTemplates — bin wrapper 的三段平台 shell 模板
#
# 【为什么单独成文件】
# 这三段模板（bash / Windows .bat / PowerShell .ps1）原本占了 Installer 约 150 行，
# 是那个文件里最"不像包管理器"的部分：Installer 的职责是「把 store 里的发行版交给
# CUR::Installation」，而这里是「怎么让用户在 PATH 上敲得到命令」。混在一起导致
# 平台细节（cmd 的二次解析、PATHEXT、GNU/BSD sort 差异）与安装事务逻辑纠缠。
#
# 【为什么是纯函数而不是类/role】
#   · role 不行：Raku 的 role 只能访问**自己在 role 内声明**的属性，访问宿主的
#     `$!target` 会直接编译报错（`Attribute $!target not declared in role`）——
#     本项目 Client 的四个 role 之所以能工作，是因为它们一律只走公开访问器。
#   · 带状态的类不必要：模板只需要几个**已经算好的绝对路径字符串**。把路径算好
#     传进来，模板就是纯字符串函数 —— 没有文件系统、没有 CUR，可以单独单测。
#
# 调用方（RakuPM::Installer）负责：算路径 + 落盘 + chmod + 打印。
#
# 【三段模板都必须收 target-abs 并把它传给 CLI】（0.49.0）：
# wrapper 属于某个前缀，敲它就该只动那个前缀。以前三份都不传 --target，
# 于是 CLI 回落到默认前缀（~/.raku-pm），而 wrapper 设的 RAKULIB 却指向自己那份
# site —— 自定义前缀下「命令装进了 A、模块却从 B 找」。等价于 venv 里
# <venv>/bin/python 却去动系统环境，属于根本性错误。

unit module RakuPM::Installer::ShellTemplates;

# Windows 模板（.bat / .ps1）里的路径参数统一成反斜杠：调用方万一给了 `C:/…`
# （测试夹具 / 手写 / 旧路径），生成的脚本里也不会出现 `/` 与 `\` 混用。
# 只在 Windows 专用模板上调用；bash 模板按 Unix 习惯保留传入形态。
sub win-path(Str $p --> Str) { $p.subst('/', '\\', :g) }

# ---- bash 自包含 wrapper（POSIX / Git Bash / WSL 通用）----
#
# 设计目标：「wrapper 在 PATH 哪里都能跑」，不依赖：
#   · 软链是否 resolve（Raku 各版本行为不一致；软链断了直接挂）
#   · $*PROGRAM.parent(2) 能否找到 lib/（复制品场景失）
#   · 外部 RAKULIB（用户很少主动设）
# 而是：hardcode target 绝对路径 → 运行时挑 store 里最新的 RakuPM → 自动
# export RAKULIB=inst#<target>/site → exec raku <store/.../bin/raku-pm.raku>。
#
# RAKUPM_RAKU fallback：bash 子进程在某些场景（zef install 流程、WSL Git Bash
# 隔离）PATH 里可能找不到 raku —— 实测 exit 127。直接用安装时的 raku 绝对路径
# 兜底，不调 which（which 在跨平台/断链时不可靠，是 0.18.0~0.19.0 一连串 bug 的根源）。
# 【入口写死版本】$entry-abs 是「安装时算好的 store/<版本>/bin/raku-pm.raku」绝对路径。
# 早期实现每次调用都 `ls -1 $STORE | sort -V | tail -1` 挑最新版本，光这一句在
# Windows/Git Bash 下就要 ~0.7s（起 ls / sort / tail 三个外部进程，且 ls 一个
# Windows 目录本就慢）。版本在生成 wrapper 时已知，直接写死即可（.bat/.ps1 早就
# 这么做）；写死路径万一不在（store 被 clean 清掉）才退回探测。
sub bash-wrapper-body(
    Str $target-abs,
    Str $store-abs,
    Str $site-abs,
    Str $raku-abs,
    Str $entry-abs,
    --> Str
) is export {
    # fallback 的运行时拼接要跟随 $store-abs 的分隔符：Windows 上 $store-abs 是
    # `C:\…\store\RakuPM`，写死 `/` 会拼出 `C:\…\store\RakuPM/9.9.9/bin/…` 混合。
    # 用 bash 变量 SEP（单引号里的字面反斜杠）而不是在双引号里直接写 `\`——
    # 双引号里 `\$` 会被 bash 当转义，反而丢掉变量展开。
    my $sep-line := $store-abs.contains("\x5C") ?? "SEP='\x5C'" !! "SEP='/'";
    "#!/usr/bin/env bash\n" ~
    "# raku-pm 自包含 wrapper —— 不管软链还是复制都能跑\n" ~
    "# 自动从 store 里挑最新版的 raku-pm，设好 RAKULIB 后 exec。\n" ~
    "# target 写死在下面：用户的 RAKUPM_TARGET 一般是 ~/.raku-pm，固定。\n" ~
    "TARGET='{$target-abs}'\n" ~
    "STORE='{$store-abs}'\n" ~
    "# 安装时的 raku 绝对路径作为 fallback（PATH 找不到时用这个）。\n" ~
    "RAKUPM_RAKU='{$raku-abs}'\n" ~
    "# 保留用户已有的 RAKULIB：追加在后面，而不是整条替换。\n" ~
    "# 旧实现直接 export RAKULIB=\"inst#...\"，会把用户自己设的仓库（例如一个\n" ~
    "# FileSystem 仓库 ~/raku-modules）整条挤掉 —— raku-pm 会话里那些模块就\n" ~
    "# 突然看不见了（用户现场实测）。raku-pm 的 site 排最前，保住\n" ~
    "# 「raku-pm 装的包优先」，用户原有的仓库接在后面。\n" ~
    "RAKUPM_PREV_LIB=\"\$RAKULIB\"\n" ~
    "export RAKULIB=\"inst#{$site-abs}\"\n" ~
    "if [ -n \"\$RAKUPM_PREV_LIB\" ]; then\n" ~
    "    export RAKULIB=\"inst#{$site-abs},\$RAKUPM_PREV_LIB\"\n" ~
    "    fi\n" ~
    "# 入口写死为【安装时的版本】（与 .bat / .ps1 同款）。版本号在生成 wrapper 时\n" ~
    "# 已知，直接写死即可 —— 升级 / 重装会重写本文件。\n" ~
    "SRC='{$entry-abs}'\n" ~
    "{$sep-line}\n" ~
    "# 写死路径不在时（store 被 clean 清掉 / 手工删）再退回探测最新版本目录；\n" ~
    "# 这条 fallback 才会用到外部进程，正常路径零开销。\n" ~
    "# GNU sort 支持 -V（semver）；macOS 自带的 BSD sort 没有 -V，报错且无输出\n" ~
    "# → 出错时退回字典序（store 里的版本目录足够近似，升级重装会重写 wrapper）\n" ~
    "if [ ! -f \"\$SRC\" ]; then\n" ~
    "    LATEST=\$(ls -1 \"\$STORE\" 2>/dev/null | sort -V 2>/dev/null | tail -1)\n" ~
    "    if [ -z \"\$LATEST\" ]; then\n" ~
    "        LATEST=\$(ls -1 \"\$STORE\" 2>/dev/null | sort | tail -1)\n" ~
    "        fi\n" ~
    '    SRC="$STORE${SEP}$LATEST${SEP}bin${SEP}raku-pm.raku"' ~ "\n" ~
    "    fi\n" ~
    "if [ ! -f \"\$SRC\" ]; then\n" ~
    "    echo \"raku-pm wrapper: \$SRC 不存在\" >&2\n" ~
    "    exit 1\n" ~
    "    fi\n" ~
    "# PATH 里有 raku 就用 PATH 里的（自动跟系统更新走），否则用安装时的绝对路径。\n" ~
    "# 【必须显式传 --target】wrapper 属于某个前缀，敲它就只该在那个前缀里干活。\n" ~
    "# 不传的话 CLI 会回落到默认前缀（~/.raku-pm），而 wrapper 设的 RAKULIB 却指向\n" ~
    "# 自己那份 site —— 两者不一致：命令装进了 A，模块却从 B 找（0.49.0 实测）。\n" ~
    "# 与 venv 的 <venv>/bin/python 同一语义：敲哪个前缀的 wrapper 就在哪个前缀里干活。\n" ~
    "if command -v raku >/dev/null 2>&1; then\n" ~
    "    exec raku \"\$SRC\" '--target={$target-abs}' \"\$@\"\n" ~
    "else\n" ~
    "    exec \"\$RAKUPM_RAKU\" \"\$SRC\" '--target={$target-abs}' \"\$@\"\n" ~
    "    fi\n";
}

# ---- Windows cmd 的 .bat wrapper ----
#
# .bat：raku "...raku-pm.raku" %* —— cmd 会二次解析 %*，< > & | 都会被当重定向符，
# 加引号也救不回来（引号在 CRT 阶段就剥掉）。所以 cmd 用户确实会撞墙；要完全绕开
# 必须走下面的 .ps1。
#
# 参数不带引号裸传是有意的：cmd 的 `%*` 只能在调用点展开。
# 版本号是生成时已知的，直接算出完整入口绝对路径（cmd 没有 bash、没有 semver sort，
# 做不到运行时挑最新；升级重装会重写这个文件）。
#
# --target 用双引号包整段（`"--target=C:\a b"`）：cmd 在 CRT 阶段会剥掉外层引号，
# 带空格的路径因此能作为一个参数完整传下去。
sub win-bat-body(
    Str $version,
    Str $target-abs is copy,
    Str $site-abs is copy,
    Str $raku-abs is copy,
    Str $entry-abs is copy,
    --> Str
) is export {
    # Windows 专用模板：所有路径参数统一反斜杠（见 win-path 说明）
    $target-abs = win-path($target-abs);
    $site-abs   = win-path($site-abs);
    $raku-abs   = win-path($raku-abs);
    $entry-abs  = win-path($entry-abs);
    "@echo off\r\n" ~
    "rem raku-pm wrapper (Windows cmd/PowerShell)\r\n" ~
    "rem Generated by raku-pm self-install. Pointing to store version {$version}.\r\n" ~
    "rem 保留用户已有的 RAKULIB：追加在后面而不是整条替换（见 bash 版说明）。\r\n" ~
    "rem --target 显式传前缀：wrapper 属于哪个前缀就在哪个前缀里干活（见 bash 版说明）。\r\n" ~
    "set \"RAKUPM_PREV_LIB=%RAKULIB%\"\r\n" ~
    "set \"RAKULIB=inst#{$site-abs}\"\r\n" ~
    "if defined RAKUPM_PREV_LIB set \"RAKULIB=inst#{$site-abs},%RAKUPM_PREV_LIB%\"\r\n" ~
    "set \"RAKUPM_RAKU={$raku-abs}\"\r\n" ~
    "rem 先直接调 raku —— cmd 会按 PATHEXT + PATH 顺序自己找；\r\n" ~
    "rem 不要在前面探测（where 不认 Git Bash 风格的 POSIX 路径 /c/...，\r\n" ~
    "rem 会误判\"找不到\"，然后 cmd 直接 exit，不触发下面的 fallback）。\r\n" ~
    "raku \"{$entry-abs}\" \"--target={$target-abs}\" %*\r\n" ~
    "if errorlevel 1 (\r\n" ~
    "    \"%RAKUPM_RAKU%\" \"{$entry-abs}\" \"--target={$target-abs}\" %*\r\n" ~
    "    )\r\n";
}

# ---- Windows PowerShell 的 .ps1 wrapper（优先于 .bat 被解析）----
#
# 为什么要多写一个 .ps1：cmd 的 .bat 对带 < > & | % 的参数会二次解析（即使用户
# 加了引号也救不回来）。PowerShell 走 .ps1 入口可绕开 cmd —— `& raku ...` 是
# PowerShell 直接 spawn raku 进程，会按 Windows CRT 规则给参数加引号，< > & | 全程安全。
#
# 前提：PowerShell 默认 PATHEXT 是 .COM;.EXE;.BAT;.CMD... **不含 .PS1**，所以 .ps1
# 要被命令解析找到，必须先加进 PATHEXT（最常用：
# `[Environment]::SetEnvironmentVariable('PATHEXT',$env:PATHEXT+';.PS1','User')`，
# 重开终端生效）。一旦加上，PowerShell 就会优先选 .PS1 而不是 .BAT。
#
# 实现注意：这里用 LF 拼，最后统一换成 CRLF 返回。
#   · Raku 字面量里裸 `\r` 在某些组合下会把词法器搞糊涂（试过 "{\r\n}" 直接 Confused）；
#   · PowerShell 本身不挑换行符，CRLF 只是为了与 .bat 对齐。
# 同样原因：`{` `}` 都写成 `\{` `\}`，否则 Raku 词法器以为在做字符串插值。
#
# --target 用单引号（PowerShell 里单引号串不做插值，含空格/反斜杠都原样传）。
# 注意这里只能传**第一个**位置参数 @args 之前，与 .bat 保持同样的参数顺序。
sub win-ps1-body(
    Str $version,
    Str $target-abs is copy,
    Str $site-abs is copy,
    Str $raku-abs is copy,
    Str $entry-abs is copy,
    --> Str
) is export {
    # Windows 专用模板：所有路径参数统一反斜杠（见 win-path 说明）
    $target-abs = win-path($target-abs);
    $site-abs   = win-path($site-abs);
    $raku-abs   = win-path($raku-abs);
    $entry-abs  = win-path($entry-abs);
    my $lf = "# raku-pm wrapper (PowerShell, 优先于 .bat 解析)\n" ~
        "# Generated by raku-pm self-install. Pointing to store version {$version}.\n" ~
        "# 跟 .bat 同样的入口/RAKULIB，但用 & raku ... 直接 spawn，不经 cmd，\n" ~
        "# 所以 < > & | % 都不会被 cmd 当重定向符二次解析。\n" ~
        "# 保留用户已有的 RAKULIB：追加在后面而不是整条替换（见 bash 版说明）。\n" ~
        "# --target 显式传前缀：wrapper 属于哪个前缀就在哪个前缀里干活（见 bash 版说明）。\n" ~
        "\$env:RAKUPM_PREV_LIB = \$env:RAKULIB\n" ~
        "\$env:RAKULIB = 'inst#{$site-abs}'\n" ~
        "if (\$env:RAKUPM_PREV_LIB) \{ \$env:RAKULIB = 'inst#{$site-abs},' + \$env:RAKUPM_PREV_LIB \}\n" ~
        "\$env:RAKUPM_RAKU = '{$raku-abs}'\n" ~
        "# 先用 PATH 里的 raku，找不到再 fallback 到 RAKUPM_RAKU\n" ~
        "try \{" ~ "\n" ~
        "    & raku '{$entry-abs}' '--target={$target-abs}' @args\n" ~
        "    exit \$LASTEXITCODE\n" ~
        "\} catch [System.ComponentModel.Win32Exception] \{" ~ "\n" ~
        "    # raku 不在 PATH 上时 & 抛 Win32Exception；用安装时的绝对路径再来一次\n" ~
        "    & '{$raku-abs}' '{$entry-abs}' '--target={$target-abs}' @args\n" ~
        "    exit \$LASTEXITCODE\n" ~
        "\}\n";
    $lf.subst("\n", "\r\n", :g)
}

# ---- 第三方发行版的 bin「自带 RAKULIB」启动器 ----
#
# 【为什么需要】（用户现场，WSL 实测，Reku 1.5.0）
# raku-pm 把模块装进 `<target>/site` —— 一个**独立的** CUR::Installation 仓库。
# 没有 `RAKULIB=inst#<target>/site` 时，Raku 的仓库链里根本没有它，于是装完敲
#   $ reku version
#   ===SORRY!=== Could not find Reku::Reach in: .../site/lib ...
# 直接挂在**脚本自己的 use 语句**上。此前第三方 bin 是「软链/复制 store 源文件」，
# 所以「装完就能敲」这句提示只在用户手工 export 了 RAKULIB 时才成立。
# 自装 raku-pm 从 0.48 起就用 wrapper 绕过了同一问题；本组模板把同一套做法
# 推广到所有 Raku 脚本形态的 bin（shebang 含 raku/perl6，或 .raku/.rakumod）：
# hardcode `inst#<target>/site` + store 里源文件的绝对路径，先设好 RAKULIB
# 再 exec raku。<target>/bin 与 promote 到 rakudo site/bin 的那份是同一段内容，
# 于是「PATH 上敲得到」与「模块解析得到」终于同时成立，不依赖用户在 shell 里
# 配过什么。
#
# 【与自装 wrapper 的差别】
#   · 不注入 `--target=`（这是给 raku-pm 自己 CLI 用的）；发行版 CLI 的参数面
#     原样透传 `"$@"`。
#   · 不做「挑 store 里最新版本」的探测：bin 属于**具体版本**的发行版，
#     多版本共存时每一版有自己的启动器，装哪版写哪版（重装/升级会重写）。
sub dist-bash-body(
    Str $site-abs,
    Str $raku-abs,
    Str $entry-abs,
    Str $label,
    Str $manifest = '',
    --> Str
) is export {
    my $mf = $manifest.subst("'", "'\\''", :g);
    my $bin-dir = $site-abs.IO.parent.add('bin').absolute.Str;
    # precache 用 IO::Path 拼，分隔符跟随 $bin-dir（Windows 反斜杠 / Unix 正斜杠）：
    # 旧写法写死 `/`，Windows 上产出 `C:\…\bin/precache` 混合形态。
    my $pc-bin := $bin-dir.IO.add('precache').Str;
    "#!/usr/bin/env bash\n" ~
    "# raku-pm launcher for {$label}\n" ~
    "# 该发行版的模块住在 raku-pm 的前缀仓库（inst#<target>/site）里；没有 RAKULIB\n" ~
    "# 时 `use <发行版模块>` 解析不到 —— 本启动器自己设好再 exec，用户不必配\n" ~
    "# 全局环境变量。用户原有的 RAKULIB 追加在后面，不整条挤掉（同自装 wrapper）。\n" ~
    "RAKUPM_PREV_LIB=\"\$RAKULIB\"\n" ~
    "export RAKULIB=\"inst#{$site-abs}\"\n" ~
    "if [ -n \"\$RAKUPM_PREV_LIB\" ]; then\n" ~
    "    export RAKULIB=\"inst#{$site-abs},\$RAKUPM_PREV_LIB\"\n" ~
    "    fi\n" ~
    "SRC='{$entry-abs}'\n" ~
    "RAKUPM_RAKU='{$raku-abs}'\n" ~
    "MANIFEST='{$mf}'\n" ~
    "# store 被 clean 清掉 / 手工删掉时给一句人话，别让 raku 报「No such file」。\n" ~
    "if [ ! -f \"\$SRC\" ]; then\n" ~
    "    echo \"raku-pm launcher ({$label}): \$SRC 不存在（store 被清掉了？重装即可）\" >&2\n" ~
    "    exit 127\n" ~
    "    fi\n" ~
    "# Precache 分派（默认直跑：实测脚本子进程模式下 shim+worker 开销 > 收益；\n" ~
    "# 只有显式设置 RAKUPM_PRECACHE=<客户端路径> 或 RAKUPM_PRECACHE=1 才启用）。\n" ~
    "# G5：precache exec 自己保证未命中/失败回退且只执行一次，本启动器不做二次试跑。\n" ~
    "RAKUPM_PC_BIN=''\n" ~
    "if [ -n \"\$RAKUPM_PRECACHE\" ] && [ \"\$RAKUPM_PRECACHE\" != \"0\" ] \\\n" ~
    "   && [ \"\$PRECACHE_DISABLE\" != \"1\" ] \\\n" ~
    "   && [ -n \"\$MANIFEST\" ] && [ -f \"\$MANIFEST\" ]; then\n" ~
    "    if [ -n \"\$RAKUPM_PRECACHE\" ] && [ -x \"\$RAKUPM_PRECACHE\" ]; then\n" ~
    "        RAKUPM_PC_BIN=\"\$RAKUPM_PRECACHE\"\n" ~
    "    elif [ -x '{$pc-bin}' ]; then\n" ~
    "        RAKUPM_PC_BIN='{$pc-bin}'\n" ~
    "    elif command -v precache >/dev/null 2>&1; then\n" ~
    "        RAKUPM_PC_BIN=\"\$(command -v precache)\"\n" ~
    "    fi\n" ~
    "    fi\n" ~
    "if [ -n \"\$RAKUPM_PC_BIN\" ]; then\n" ~
    "    exec \"\$RAKUPM_PC_BIN\" exec --manifest \"\$MANIFEST\" --direct \"\$SRC\" -- \"\$@\"\n" ~
    "    fi\n" ~
    "# PATH 里有 raku 就用 PATH 里的（自动跟系统更新走），否则用安装时的绝对路径。\n" ~
    "if command -v raku >/dev/null 2>&1; then\n" ~
    "    exec raku \"\$SRC\" \"\$@\"\n" ~
    "else\n" ~
    "    exec \"\$RAKUPM_RAKU\" \"\$SRC\" \"\$@\"\n" ~
    "    fi\n";
}

# Windows cmd：同自装 .bat，但参数原样透传、不注入 --target。
# fallback 用 `if errorlevel 9009`（cmd 的「命令找不到」），**不能**用 1 ——
# 发行版 CLI 正常退出 1（例如 `reku check` 发现 lint 问题）时，errorlevel 1
# 会让启动器把命令**再跑一遍**，带副作用的命令（fmt --write）会被执行两次。
sub dist-win-bat-body(
    Str $label,
    Str $site-abs is copy,
    Str $raku-abs is copy,
    Str $entry-abs is copy,
    Str $manifest is copy = '',
    --> Str
) is export {
    # Windows 专用模板：所有路径参数统一反斜杠（见 win-path 说明）
    $site-abs  = win-path($site-abs);
    $raku-abs  = win-path($raku-abs);
    $entry-abs = win-path($entry-abs);
    $manifest  = win-path($manifest);
    my $bin-dir = $site-abs.IO.parent.add('bin').absolute.Str;
    # precache 路径用 IO::Path 拼，分隔符跟随 $bin-dir（与 .ps1 / bash 模板一致）
    my $pc-bat := $bin-dir.IO.add('precache.bat').Str;
    my $pc-cmd := $bin-dir.IO.add('precache.cmd').Str;
    my $pc-exe := $bin-dir.IO.add('precache.exe').Str;
    # 注释一律 ASCII：cmd 按**控制台 OEM 码页**（简中机器上是 936）逐行解析 .bat，
    # 而本文件是 UTF-8 写入 —— 中文注释里的多字节序列在某些码页下会截断/续行，
    # 实测出现「'那会把…' 不是内部或外部命令」（注释中途被当成命令执行）。
    # 同族模板（win-bat-body）是 0.48 时代写的、恰好没踩到，但这是结构性风险，
    # 新模板从源头避开。
    "@echo off\r\n" ~
    "rem raku-pm launcher for {$label} (Windows cmd/PowerShell)\r\n" ~
    "rem Modules live in the raku-pm prefix repo; this launcher sets RAKULIB then\r\n" ~
    "rem runs the store copy, so `use <dist modules>` needs no global RAKULIB.\r\n" ~
    "set \"RAKUPM_PREV_LIB=%RAKULIB%\"\r\n" ~
    "set \"RAKULIB=inst#{$site-abs}\"\r\n" ~
    "if defined RAKUPM_PREV_LIB set \"RAKULIB=inst#{$site-abs},%RAKUPM_PREV_LIB%\"\r\n" ~
    "set \"RAKUPM_RAKU={$raku-abs}\"\r\n" ~
    "set \"RAKUPM_ENTRY={$entry-abs}\"\r\n" ~
    "rem Guard: store entry may be gone (clean/uninstall removed it) - say so\r\n" ~
    "rem instead of letting raku die with the raw \"Failed to stat file\".\r\n" ~
    "if not exist \"%RAKUPM_ENTRY%\" goto rakupm-missing\r\n" ~
    "goto rakupm-ok\r\n" ~
    ":rakupm-missing\r\n" ~
    "echo raku-pm launcher: {$label} - %RAKUPM_ENTRY% does not exist, store cleaned or reinstall needed\r\n" ~
    "exit /b 127\r\n" ~
    ":rakupm-ok\r\n" ~
    "set \"RAKUPM_MANIFEST={$manifest}\"\r\n" ~
    "rem Precache dispatch is OPT-IN: direct by default (script mode shim overhead\r\n" ~
    "rem outweighs gains). Set RAKUPM_PRECACHE=<client path> or 1 to enable.\r\n" ~
    "set \"RAKUPM_PC_BIN=\"\r\n" ~
    "if not defined RAKUPM_PRECACHE goto raku-direct\r\n" ~
    "if \"%RAKUPM_PRECACHE%\"==\"0\" goto raku-direct\r\n" ~
    "if \"%PRECACHE_DISABLE%\"==\"1\" goto raku-direct\r\n" ~
    "if not defined RAKUPM_MANIFEST goto raku-direct\r\n" ~
    "if not exist \"%RAKUPM_MANIFEST%\" goto raku-direct\r\n" ~
    "if defined RAKUPM_PRECACHE if not \"%RAKUPM_PRECACHE%\"==\"0\" if exist \"%RAKUPM_PRECACHE%\" set \"RAKUPM_PC_BIN=%RAKUPM_PRECACHE%\"\r\n" ~
    "if not defined RAKUPM_PC_BIN if exist \"{$pc-bat}\" set \"RAKUPM_PC_BIN={$pc-bat}\"\r\n" ~
    "if not defined RAKUPM_PC_BIN if exist \"{$pc-cmd}\" set \"RAKUPM_PC_BIN={$pc-cmd}\"\r\n" ~
    "if not defined RAKUPM_PC_BIN if exist \"{$pc-exe}\" set \"RAKUPM_PC_BIN={$pc-exe}\"\r\n" ~
    "if not defined RAKUPM_PC_BIN for %%I in (precache.bat precache.cmd precache.exe) do if not defined RAKUPM_PC_BIN if exist \"%%~\$PATH:I\" set \"RAKUPM_PC_BIN=%%~\$PATH:I\"\r\n" ~
    "if not defined RAKUPM_PC_BIN goto raku-direct\r\n" ~
    "rem precache exec handles profile matching + G5 fallback itself; never retry.\r\n" ~
    "call \"%RAKUPM_PC_BIN%\" exec --manifest \"%RAKUPM_MANIFEST%\" --direct \"%RAKUPM_ENTRY%\" -- %*\r\n" ~
    "set \"RAKUPM_EXIT=%errorlevel%\"\r\n" ~
    "if errorlevel 9009 goto raku-direct\r\n" ~
    "goto rakupm-done\r\n" ~
    ":raku-direct\r\n" ~
    "rem Run raku from PATH first; capture its exit code right away.\r\n" ~
    "raku \"{$entry-abs}\" %*\r\n" ~
    "set \"RAKUPM_EXIT=%errorlevel%\"\r\n" ~
    "rem Only retry when the command was NOT found (errorlevel 9009). Do NOT\r\n" ~
    "rem retry on other exit codes: a CLI that legitimately exits 1 (e.g. a\r\n" ~
    "rem linter reporting findings) would otherwise run twice.\r\n" ~
    "rem (goto instead of a parenthesized if: %errorlevel% would expand when the\r\n" ~
    "rem block is parsed, before the fallback ran, keeping the stale 9009.)\r\n" ~
    "if not errorlevel 9009 goto raku-done\r\n" ~
    "\"%RAKUPM_RAKU%\" \"{$entry-abs}\" %*\r\n" ~
    "set \"RAKUPM_EXIT=%errorlevel%\"\r\n" ~
    ":raku-done\r\n" ~
    ":rakupm-done\r\n" ~
    "exit /b %RAKUPM_EXIT%\r\n";
}

# PowerShell：`& raku ...` 直接 spawn，不经 cmd，< > & | % 不会被二次解析。
# 与 .bat 同款语义（参数透传、不注入 --target）。
sub dist-win-ps1-body(
    Str $label,
    Str $site-abs is copy,
    Str $raku-abs is copy,
    Str $entry-abs is copy,
    Str $manifest is copy = '',
    --> Str
) is export {
    # Windows 专用模板：所有路径参数统一反斜杠（见 win-path 说明）
    $site-abs  = win-path($site-abs);
    $raku-abs  = win-path($raku-abs);
    $entry-abs = win-path($entry-abs);
    $manifest  = win-path($manifest);
    my $bin-dir = $site-abs.IO.parent.add('bin').absolute.Str;
    # precache 路径用 IO::Path 拼，分隔符跟随 $bin-dir（与 .bat / bash 模板一致）
    my $pc-ps1 := $bin-dir.IO.add('precache.ps1').Str;
    my $pc-bat := $bin-dir.IO.add('precache.bat').Str;
    my $pc-exe := $bin-dir.IO.add('precache.exe').Str;
    my $mf = $manifest.subst("'", "''", :g);
    my $lf = "# raku-pm launcher for {$label} (PowerShell, 优先于 .bat 解析)\n" ~
        "# 模块在 raku-pm 的前缀仓库里；这里设好 RAKULIB 再跑 store 里的源文件\n" ~
        "# （见 bash 版说明）。参数 @args 原样透传，不注入 --target。\n" ~
        "\$env:RAKUPM_PREV_LIB = \$env:RAKULIB\n" ~
        "\$env:RAKULIB = 'inst#{$site-abs}'\n" ~
        "if (\$env:RAKUPM_PREV_LIB) \{ \$env:RAKULIB = 'inst#{$site-abs},' + \$env:RAKUPM_PREV_LIB \}\n" ~
        "\$RAKUPM_ENTRY = '{$entry-abs}'\n" ~
        "# Guard: store entry may be gone (clean/uninstall removed it) - say so\n" ~
        "# instead of letting raku die with the raw 'Failed to stat file'.\n" ~
        "if (-not (Test-Path -LiteralPath \$RAKUPM_ENTRY)) \{\n" ~
        "    Write-Error \"raku-pm launcher: {$label} - \$RAKUPM_ENTRY does not exist, store cleaned or reinstall needed\"\n" ~
        "    exit 127\n" ~
        "\}\n" ~
        "\$RAKUPM_PC_BIN = \$null\n" ~
        "\$RAKUPM_MANIFEST = '{$mf}'\n" ~
        "# Precache 分派为显式 opt-in（默认直跑）：RAKUPM_PRECACHE 非空且非 '0' 才启用\n" ~
        "if (\$env:RAKUPM_PRECACHE -and \$env:RAKUPM_PRECACHE -ne '' -and \$env:RAKUPM_PRECACHE -ne '0' -and \$env:PRECACHE_DISABLE -ne '1' -and \$RAKUPM_MANIFEST -and (Test-Path -LiteralPath \$RAKUPM_MANIFEST)) \{" ~ "\n" ~
        "    if (\$env:RAKUPM_PRECACHE -and \$env:RAKUPM_PRECACHE -ne '0' -and (Test-Path -LiteralPath \$env:RAKUPM_PRECACHE)) \{ \$RAKUPM_PC_BIN = \$env:RAKUPM_PRECACHE \}\n" ~
        # 与 .bat 模板同款：precache 路径用 IO::Path 拼，与 $bin-dir 同分隔符
        "    elseif (Test-Path -LiteralPath '{$pc-ps1}') \{ \$RAKUPM_PC_BIN = '{$pc-ps1}' \}\n" ~
        "    elseif (Test-Path -LiteralPath '{$pc-bat}') \{ \$RAKUPM_PC_BIN = '{$pc-bat}' \}\n" ~
        "    elseif (Test-Path -LiteralPath '{$pc-exe}') \{ \$RAKUPM_PC_BIN = '{$pc-exe}' \}\n" ~
        "    else \{ \$c = Get-Command precache -ErrorAction SilentlyContinue; if (\$c) \{ \$RAKUPM_PC_BIN = \$c.Source \} \}\n" ~
        "\}\n" ~
        "if (\$RAKUPM_PC_BIN) \{" ~ "\n" ~
        "    & \$RAKUPM_PC_BIN exec --manifest \$RAKUPM_MANIFEST --direct '{$entry-abs}' -- @args\n" ~
        "    exit \$LASTEXITCODE\n" ~
        "\}\n" ~
        "try \{" ~ "\n" ~
        "    & raku '{$entry-abs}' @args\n" ~
        "    exit \$LASTEXITCODE\n" ~
        "\} catch [System.ComponentModel.Win32Exception] \{" ~ "\n" ~
        "    # raku 不在 PATH 上时 & 抛 Win32Exception；用安装时的绝对路径再来一次\n" ~
        "    & '{$raku-abs}' '{$entry-abs}' @args\n" ~
        "    exit \$LASTEXITCODE\n" ~
        "\}\n";
    $lf.subst("\n", "\r\n", :g)
}
