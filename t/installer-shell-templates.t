use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Installer::ShellTemplates;

# RakuPM::Installer::ShellTemplates 是 0.43.0 从 Installer 里提出来的纯字符串函数：
# 三段平台 shell 模板（bash / Windows .bat / PowerShell .ps1）不再埋在安装逻辑里。
#
# 这些模板是**用户可见契约**（wrapper 长什么样、设什么环境变量），历史上为它们 debug 过
# 好几轮（GNU vs BSD sort、cmd 的二次解析、PATHEXT、RAKUPM_RAKU 兜底），所以要用结构断言
# 钉住。改模板必须同时更新这些断言 —— 那条「改分支就要有人为触发该分支的测试」的规则。

# 0.78.0 起 bash wrapper 的入口写死为【安装时已知的版本路径】；写死路径不在时才
# 退回探测最新版本目录。给一个真实存在的入口路径，断言写死 + fallback 两段都在。
my $entry := '/tgt/store/RakuPM/1.2.3/bin/raku-pm.raku';
my $bash = bash-wrapper-body('/tgt', '/tgt/store/RakuPM', '/tgt/site', '/opt/raku/bin/raku', $entry);

ok $bash.starts-with('#!/usr/bin/env bash'), 'bash：以 shebang 开头（否则 exec 不了）';
nok $bash.contains("\r"), 'bash：必须是 LF（带 CR 会让 Unix 上的 exec 失败）';
ok $bash.contains("/tgt/store/RakuPM"), 'bash：内嵌 store 绝对路径（不靠符号链接解析）';
ok $bash.contains('export RAKULIB="inst#/tgt/site"'),
    'bash：设 RAKULIB 且带 inst# 前缀（少了它 Rakudo 读不出多版本元数据）';
ok $bash.contains("SRC='{$entry}'"),
    'bash：入口写死为安装时的版本（0.78.0 起免掉每次调用 ls|sort -V 的外部进程开销）';
ok $bash.contains('if [ ! -f "$SRC" ]'),
    'bash：写死入口不在时才退回探测最新版本（fallback）';
ok $bash.contains('sort -V'), 'bash：fallback 里优先用 GNU sort -V 挑最新版本';
ok $bash.contains('sort | tail -1'), 'bash：fallback 里 BSD sort 没有 -V 时退回字典序';
ok $bash.contains('command -v raku'), 'bash：优先用 PATH 上的 raku（跟系统更新走）';
ok $bash.contains("/opt/raku/bin/raku"),
    'bash：PATH 找不到 raku 时兜底到安装时的绝对路径（zef install 场景实测 exit 127）';
# 0.49.0：三段模板都必须把前缀显式传给 CLI —— 否则 CLI 回落到默认前缀，
# 而 wrapper 设的 RAKULIB 指向自己那份 site（命令装进 A、模块从 B 找）。
# 用 q{} 而不是 %Q{}：断言串里含 `$SRC`，双引号系会当场把它插值掉（写测试踩过）。
ok $bash.contains(q{exec raku "$SRC" '--target=/tgt'}),
    'bash：显式把前缀传给 CLI（--target），wrapper 属于哪个前缀就动哪个前缀';
# fallback 的运行时拼接不能写死 `/`：Windows 上 $STORE 是 `C:\…\store\RakuPM`，
# 写死 `/` 会拼出 `C:\…\store\RakuPM/9.9.9/bin/raku-pm.raku`（混合形态）。
# 现在用脚本变量 SEP，跟随 $STORE 的分隔符。
ok $bash.contains("SEP='/'"), 'bash：fallback 分隔符跟随 STORE（Unix 路径用 /）';
ok $bash.contains('SRC="$STORE${SEP}$LATEST${SEP}bin${SEP}raku-pm.raku"'),
    'bash：fallback 用 ${SEP} 拼接（不再写死 /）';
nok $bash.contains(q{$STORE/$LATEST/bin/raku-pm.raku}),
    'bash：fallback 不写死 / 拼接';

# 同一模板收到 Windows 路径时，SEP 必须变成反斜杠（否则生成物里路径混分隔符）
my $bash-win := bash-wrapper-body(q{C:\tgt}, q{C:\tgt\store\RakuPM}, q{C:\tgt\site},
                                  q{C:\raku\bin\raku.exe},
                                  q{C:\tgt\store\RakuPM\9.9.9\bin\raku-pm.raku});
ok $bash-win.contains("SEP='\\'"), 'bash（Windows 路径）：fallback 分隔符用反斜杠';
nok $bash-win.contains(q{$STORE/$LATEST}),
    'bash（Windows 路径）：fallback 不写死 /（否则 C:\…/9.9.9/bin/… 混合）';

my $bat = win-bat-body('1.2.3', 'C:/tgt', 'C:/tgt/site', 'C:/raku/bin/raku.exe',
                       'C:/tgt/store/RakuPM/1.2.3/bin/raku-pm.raku');

ok $bat.contains("\r\n"), '.bat：用 CRLF（cmd 的传统行尾）';
ok $bat.contains(q{set "RAKULIB=inst#C:\tgt\site"}), '.bat：设 RAKULIB（路径统一反斜杠）';
ok $bat.contains('1.2.3'), '.bat：注释里带生成时的版本号';
ok $bat.contains(q{C:\tgt\store\RakuPM\1.2.3\bin\raku-pm.raku}),
    '.bat：入口写死绝对路径（cmd 没有 semver sort，做不到运行时挑最新）';
ok $bat.contains('if errorlevel 1'), '.bat：有 fallback 分支（raku 不在 PATH 时用绝对路径）';
ok $bat.contains('rem 不要在前面探测'),
    '.bat：注释明确禁止在前面用 where 探测（where 不认 Git Bash 的 /c/... 路径，会误判找不到）';
ok $bat.contains(q{"--target=C:\tgt"}),
    '.bat：显式传前缀（整段加双引号，带空格的路径才传得完整）';
nok $bat.contains('C:/'), '.bat：路径参数统一反斜杠（输入 C:/… 也被归一，不留正斜杠）';

my $ps1 = win-ps1-body('1.2.3', 'C:/tgt', 'C:/tgt/site', 'C:/raku/bin/raku.exe',
                       'C:/tgt/store/RakuPM/1.2.3/bin/raku-pm.raku');

ok $ps1.contains("\r\n"), '.ps1：CRLF（仅为与 .bat 对齐，PowerShell 本身不挑）';
ok $ps1.contains(q{$env:RAKULIB = 'inst#C:\tgt\site'}), '.ps1：设 RAKULIB（路径统一反斜杠）';
ok $ps1.contains('@args'), '.ps1：用 @args 传参（绕开 cmd 的二次解析）';
ok $ps1.contains('try {'), '.ps1：有 try 块';
ok $ps1.contains('Win32Exception'),
    '.ps1：捕获 Win32Exception —— raku 不在 PATH 时 & 抛的就是它';
ok $ps1.contains(q{'--target=C:\tgt'}),
    '.ps1：显式传前缀（单引号串，不做插值）';
nok $ps1.contains('C:/'), '.ps1：路径参数统一反斜杠（输入 C:/… 也被归一，不留正斜杠）';

# ============ 第三方发行版 bin 的「自带 RAKULIB」启动器（1.12.0 新增） ============
# 与自装 wrapper 的区别：不注入 --target（发行版 CLI 的参数面原样透传），
# 入口写死为 store 里该版本的源文件（bin 属于具体版本，不做「挑最新」探测）。
my $db = dist-bash-body('/tgt/site', '/opt/raku/bin/raku', '/tgt/store/Foo/1.2.3/bin/foo.raku', 'Foo 1.2.3');
ok $db.starts-with('#!/usr/bin/env bash'), 'dist bash：shebang 开头';
ok $db.contains('export RAKULIB="inst#/tgt/site"'), 'dist bash：设 RAKULIB（inst# 前缀）';
ok $db.contains("SRC='/tgt/store/Foo/1.2.3/bin/foo.raku'"),
    'dist bash：入口写死 store 里该版本的源文件';
nok $db.contains('--target='), 'dist bash：不注入 --target（与自装 wrapper 的区别）';
ok $db.contains('command -v raku'), 'dist bash：优先 PATH 上的 raku';
ok $db.contains('/opt/raku/bin/raku'), 'dist bash：raku 不在 PATH 时兜底绝对路径';
ok $db.contains('exec raku "$SRC" "$@"'), 'dist bash：参数原样透传（"$@"，不透传 --target）';
nok $db.contains('sort -V'), 'dist bash：不做「挑最新版本」探测（bin 属于具体版本）';
ok $db.contains('raku-pm launcher'), 'dist bash：可辨识的抬头注释';

my $dbat = dist-win-bat-body('Foo 1.2.3', 'C:/tgt/site', 'C:/raku/bin/raku.exe', 'C:/tgt/store/Foo/1.2.3/bin/foo.raku');
ok $dbat.contains("\r\n"), 'dist .bat：CRLF';
ok $dbat.contains(q{set "RAKULIB=inst#C:\tgt\site"}), 'dist .bat：设 RAKULIB（路径统一反斜杠）';
ok $dbat.contains(q{C:\tgt\store\Foo\1.2.3\bin\foo.raku}), 'dist .bat：入口写死 store 源文件绝对路径';
ok $dbat.contains('if not errorlevel 9009'), 'dist .bat：只在命令找不到（9009）时 fallback';
ok $dbat.contains('exit /b %RAKUPM_EXIT%'), 'dist .bat：把子进程退出码透传（cmd 的 if 会吞 errorlevel）';
ok $dbat.contains(':raku-done'), 'dist .bat：用 goto 而不是括号块（%errorlevel% 在块内提前展开）';
ok $dbat.contains('if not exist "%RAKUPM_ENTRY%"'), 'dist .bat：入口缺失时给守卫检查（store 被清不报裸 No such file）';
ok $dbat.contains('exit /b 127'), 'dist .bat：入口缺失退出码 127（与 bash 版一致）';
nok $dbat.contains('--target='), 'dist .bat：不注入 --target';
nok $dbat.contains("\r\n\r\n"), 'dist .bat：无空行（空行会拖慢 cmd 解析）';
nok $dbat.contains('C:/'), 'dist .bat：路径参数统一反斜杠（不留正斜杠）';

my $dps1 = dist-win-ps1-body('Foo 1.2.3', 'C:/tgt/site', 'C:/raku/bin/raku.exe', 'C:/tgt/store/Foo/1.2.3/bin/foo.raku');
ok $dps1.contains("\r\n"), 'dist .ps1：CRLF';
ok $dps1.contains(q{$env:RAKULIB = 'inst#C:\tgt\site'}), 'dist .ps1：设 RAKULIB（路径统一反斜杠）';
ok $dps1.contains('@args'), 'dist .ps1：@args 透传';
ok $dps1.contains('Win32Exception'), 'dist .ps1：raku 不在 PATH 时的 catch';
ok $dps1.contains('Test-Path -LiteralPath $RAKUPM_ENTRY'), 'dist .ps1：入口缺失给守卫检查（store 被清不报裸 No such file）';
ok $dps1.contains('exit 127'), 'dist .ps1：入口缺失退出码 127';
nok $dps1.contains('--target='), 'dist .ps1：不注入 --target';
nok $dps1.contains('C:/'), 'dist .ps1：路径参数统一反斜杠（不留正斜杠）';

# precache 路径必须与 $bin-dir 同分隔符：旧模板写死 `/`（或硬编码 `\\`），
# 在 Windows 上产出 `C:\…\bin/precache.ps1` 混合形态。三个模板都应只用一种。
{
    my &mixed = -> $s { $s.contains('\\') && $s.contains('/') };
    my $ps1-pc := $dps1.lines.grep(*.contains('$RAKUPM_PC_BIN = ') && *.contains('precache.ps1')).first;
    ok $ps1-pc.defined && !mixed($ps1-pc),
       'dist .ps1：precache 路径不混分隔符（与 $bin-dir 同分隔符）';
    my $bat-pc := $dbat.lines.grep(*.contains('set "RAKUPM_PC_BIN=') && *.contains('precache.bat')).first;
    ok $bat-pc.defined && !mixed($bat-pc),
       'dist .bat：precache 路径不混分隔符（与 $bin-dir 同分隔符）';
    my $bash-pc := $db.lines.grep(*.contains("RAKUPM_PC_BIN='") && *.contains('precache')).first;
    ok $bash-pc.defined && !mixed($bash-pc),
       'dist bash：precache 路径不混分隔符（与 $bin-dir 同分隔符）';
}

done-testing;
