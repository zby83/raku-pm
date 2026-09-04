use Test;
use JSON::Fast;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Distribution;
use RakuPM::Store;
use RakuPM::Repository::Local;
use RakuPM::Client;

# 两个 bug 的回归：
#   1. bin 字段不被 CUR::Installation 自动处理 → $!target/bin/ 应当出现 wrapper；
#   2. installed-versions 字符串字典序排序 → 多版本装好后激活版本错了
#      （0.13.0 < 0.9.2 因为 '1' < '9'）。

sub rmrf(IO::Path $p) {
    return unless $p.e;
    if $p.d {
        rmrf($_) for $p.dir;
        try { $p.rmdir }
    }
    else {
        try { $p.unlink }
    }
}

my $tmp = $*TMPDIR.add('rakupm-bin-sort-' ~ $*PID ~ '-' ~ now.floor);
$tmp.mkdir;
LEAVE { rmrf($tmp) }

# ---------- 1. bin 字段被处理 ----------
{
    my $client = RakuPM::Client.new(
        :target($tmp.add('bin-target')),
        :repos([RakuPM::Repository::Local.new(:root($tmp.add('empty-repo-b').mkdir))]),
    );
    my $src = $tmp.add('b-src').mkdir;
    $src.add('lib').mkdir;
    $src.add('lib').add('BMod.rakumod').spurt('unit module BMod;');
    $src.add('bin').mkdir;
    # 关键：脚本第一行是 shebang —— 装好后作为可执行命令能找到 raku 解释器
    $src.add('bin').add('mytool.raku').spurt(
        "#!/usr/bin/env raku\n" ~
        "use BMod;\n" ~
        "say \"mytool ran\";\n");
    $src.add('META6.json').spurt(to-json({
        name => 'BMod', version => '0.1', auth => 'demo',
        provides => { BMod => 'lib/BMod.rakumod' },
        bin => ['bin/mytool.raku'],
        depends => {},
    }, :sorted-keys));

    $client.install-from-dir($src, :no-test);

    my $bin-dir = $client.target.add('bin');
    ok $bin-dir.d, 'target/bin/ 创建出来了';

    my $wrapper = $bin-dir.add('mytool');
    ok ($wrapper.e || $wrapper.l),
       'mytool wrapper 出现（POSIX 软链或实际文件）';
    # 源脚本有 shebang
    my $read-back = $wrapper.l ?? $wrapper.resolve.Str.IO.slurp !! $wrapper.slurp;
    ok $read-back.contains('#!/usr/bin/env raku'),
       'wrapper 内容包含 shebang（无论软链还是复制）';
    ok $read-back.contains('say "mytool ran"'),
       'wrapper 内容是原脚本';

    # 没 bin 字段的发行版不应创建 wrapper 或破坏 bin/ 目录
    my $src-nobin = $tmp.add('nb-src').mkdir;
    $src-nobin.add('lib').mkdir;
    $src-nobin.add('lib').add('NoBin.rakumod').spurt('unit module NoBin;');
    $src-nobin.add('META6.json').spurt(to-json({
        name => 'NoBin', version => '1.0', auth => 'demo',
        provides => { NoBin => 'lib/NoBin.rakumod' },
        depends => {},
    }, :sorted-keys));
    $client.install-from-dir($src-nobin, :no-test);
    ok $bin-dir.d, '无 bin 字段时 bin/ 还在（不要被清空）';
    nok $bin-dir.add('nobin').e, '无 bin 字段时不应创建 wrapper';
}

# ---------- 2. installed-versions 按 semver 排序 ----------
# 关键案例：0.9.2 与 0.13.0 —— 字符串字典序里 0.13.0 < 0.9.2（'1' < '9'），
# 旧 sort 取到的「最高」是 0.9.2，是错的。
{
    my $client = RakuPM::Client.new(
        :target($tmp.add('sort-target')),
        :repos([RakuPM::Repository::Local.new(:root($tmp.add('empty-repo-s').mkdir))]),
    );
    my $src = $tmp.add('s-src').mkdir;
    $src.add('lib').mkdir;
    $src.add('lib').add('SortProbe.rakumod').spurt('unit module SortProbe;');
    $src.add('META6.json').spurt(to-json({
        name => 'SortProbe', version => '0.9.2', auth => 'demo',
        provides => { SortProbe => 'lib/SortProbe.rakumod' },
        depends => {},
    }, :sorted-keys));
    $client.install-from-dir($src, :no-test);

    my @vs = $client.installer.installed-versions('SortProbe');
    is-deeply @vs, ['0.9.2'], '单版本：装 0.9.2';

    # 手工往账本里塞一个 0.13.0，模拟「已装 0.9.2、又装了一个新版本」
    my $json-path = $client.target.add('installed.json');
    my @list = from-json($json-path.slurp);
    my $entry = @list.first({ $_<name> eq 'SortProbe' });
    $entry<version> = '0.13.0';
    $entry<versions> = ['0.9.2', '0.13.0'];
    $json-path.spurt(to-json(@list, :sorted-keys));

    @vs = $client.installer.installed-versions('SortProbe');
    is-deeply @vs, ['0.9.2', '0.13.0'], '两版本按 semver 升序，不是字典序';

    is $client.installer.installed-version('SortProbe'), '0.13.0',
       '激活版本 = 最高版本（0.13.0，不是字典序里的 0.9.2）';

    # 再加一个更新版 1.0.0，确认三版本排序正确
    @list = from-json($json-path.slurp);
    $entry = @list.first({ $_<name> eq 'SortProbe' });
    $entry<version> = '1.0.0';
    $entry<versions> = ['0.9.2', '0.13.0', '1.0.0'];
    $json-path.spurt(to-json(@list, :sorted-keys));

    @vs = $client.installer.installed-versions('SortProbe');
    is-deeply @vs, ['0.9.2', '0.13.0', '1.0.0'], '三版本升序';
    is $client.installer.installed-version('SortProbe'), '1.0.0',
       '激活版本 = 最高 1.0.0';

    # 字符串字典序里 1.0.0 > 0.13.0 是 True，但 0.13.0 > 0.9.2 在字典序是 False；
    # semver 排序下三者的真正顺序是 0.9.2 < 0.13.0 < 1.0.0，旧 sort 会排成
    # 0.13.0 < 0.9.2 < 1.0.0 把 0.13.0 错当成「最低」。
}

# ---------- 3. 自装 RakuPM 生成「自包含 bash wrapper」 ----------
# 用户实测：自装后 ~/.raku-pm/bin/raku-pm 已经有了，但敲 `raku-pm` 仍然跑到
# zef 装的旧 wrapper（断链）。wrapper 必须自包含：
#   · 不靠 Raku 软链解析（不同版本 Raku 对 $*PROGRAM 的软链处理不一致）
#   · 不靠外部 RAKULIB（用户很少主动设）
#   · 不靠 $0 推断 lib/（复制品场景下 $0 在 ~/.raku-pm/bin 而 lib/ 在别处）
# 而要：
#   · hardcode target 绝对路径（target 一般 ~/.raku-pm 固定）
#   · 启动时挑 store/RakuPM 里最新版本
#   · 自动 export RAKULIB=inst#<target>/site
#   · exec raku <store/.../bin/raku-pm.raku>
{
    my $client = RakuPM::Client.new(
        :target($tmp.add('self-target')),
        :repos([RakuPM::Repository::Local.new(:root($tmp.add('empty-repo-self').mkdir))]),
    );

    # 模拟自装 RakuPM（用一个简单测试 fixture：name=RakuPM、bin 字段是普通脚本）
    my $src = $tmp.add('self-src').mkdir;
    $src.add('lib').mkdir;
    $src.add('lib').add('RakuPM.rakumod').spurt('unit module RakuPM;');
    $src.add('bin').mkdir;
    # 原始脚本里的 shebang + use lib，模拟真实 raku-pm.raku 第一段
    $src.add('bin').add('raku-pm.raku').spurt(
        "#!/usr/bin/env raku\n" ~
        "use lib \$*PROGRAM.parent.parent.add('lib').Str;\n" ~
        "say \"REAL script ran\";\n");
    $src.add('META6.json').spurt(to-json({
        name => 'RakuPM', version => '0.99', auth => 'gitee:test',
        api => '1',
        provides => { RakuPM => 'lib/RakuPM.rakumod' },
        bin => ['bin/raku-pm.raku'],
        depends => {},
    }, :sorted-keys));

    $client.install-from-dir($src, :no-test);

    my $wrapper = $client.target.add('bin').add('raku-pm');
    ok $wrapper.e, 'wrapper 存在（~/.raku-pm/bin/raku-pm）';

    my $body = $wrapper.slurp;
    ok $body.starts-with("#!/usr/bin/env bash\n"), 'wrapper 是 bash 脚本（自包含）';
    ok $body.contains('export RAKULIB='),
       'wrapper 自自动设 RAKULIB（不依赖外部环境变量）';
    ok $body.contains("TARGET='"),
       'wrapper hardcode 了 target 绝对路径（TARGET=...）';
    ok $body.contains("store/RakuPM/\$LATEST/bin/raku-pm.raku"),
       'wrapper 从 store 里挑最新版的 RakuPM 跑';
    ok $body.contains('sort -V 2>/dev/null'),
       'wrapper 优先 GNU sort -V（semver）';
    ok $body.contains('| sort | tail -1'),
       'wrapper 有 BSD sort 兜底（macOS 没有 -V）';
    ok ($body.contains("exec raku") || $body.contains("RAKUPM_RAKU")),
       'wrapper 最终 exec raku（PATH 优先，硬编码 fallback）';
    ok $body.contains("RAKUPM_RAKU="),
       'wrapper 硬编码了安装时的 raku 路径（bash 子进程可能找不到 raku）';

    # Windows：cmd/PowerShell 需要 .bat wrapper（zef 同款）
    if $*DISTRO.is-win {
        my $bat = $client.target.add('bin').add('raku-pm.bat');
        ok $bat.e, 'Windows 下额外生成 raku-pm.bat';
        my $bat-body = $bat.slurp;
        ok $bat-body.contains('raku-pm.raku'), '.bat 指向真正入口脚本';
        ok $bat-body.contains('store\\RakuPM\\0.99\\bin'),
           '.bat 写死了本次装的版本路径（cmd 没有 semver sort，升级重装会刷新）';
        ok $bat-body.contains('RAKUPM_RAKU'),
           '.bat 硬编码了安装时的 raku 路径（cmd 里 PATH 可能找不到 raku）';
    }

    # wrapper 一定不是原脚本（不再依赖 *PROGRAM.parent.parent）
    nok $body.contains('*PROGRAM.parent.parent.add'),
       'wrapper 不再依赖源脚本里的 *PROGRAM 路径推断';
    nok $body.contains('REAL script ran'),
       'wrapper 不是原脚本（已被替换）';
}

# ---------- 4. detect-bin-on-path 扫 PATH 候选 ----------
# 用户的实测场景：zef 装过 raku-pm 留下 rakudo/share/perl6/site/bin/raku-pm 软链，
# 后来旧版被清；敲 `raku-pm` 命中它就报 "No such file or directory"。
# 我们的 show-env 应该列出所有候选并建议清理。
#
# 注：Windows 上创建软链需要 SeCreateSymbolicLinkPrivilege（开发者模式或管理员）；
#）普通用户用 IO::Path.symlink 会失败。这里只测「正常存在的候选」——断链分支
# 逻辑独立，靠代码走查验证（结构简单：$io.l && !$resolved.IO.e 就是 broken）。
{
    # Git Bash 的 which 只认 POSIX 路径；Raku 的 /tmp 解析成 C:/tmp，bash 的
    # /tmp 是 cygwin 路径映射到 $TMPDIR，两者不同。改用 $*TMPDIR + cygpath
    # 让两边都看到同一个目录（POSIX 形态给 which 用）。
    my $bin = $*TMPDIR.add("rakupm-fake-bin-{ $*PID }");
    try $bin.rmdir;
    $bin.mkdir;
    my $real-fake = $bin.add('raku-pm');
    $real-fake.spurt("#!/bin/bash\n# fake\n");
    try $real-fake.chmod(0o755);
    # Raku 的路径转 cygwin POSIX 路径给 which（仅 Git Bash 有 cygpath）
    my $bin-posix = $bin.absolute.Str;
    try {
        my $r = run('cygpath', '-u', $bin.absolute.Str, :out, :err);
        if $r.defined && $r.exitcode == 0 {
            my $got = $r.out.slurp(:close).trim;
            $bin-posix = $got if $got.chars;
        }
    }

    my $self-bin = $*TMPDIR.add("rakupm-self-bin-{ $*PID }");
    my $self-target = $self-bin.add('bin').mkdir;
    my $self-wrapper = $self-target.add('raku-pm');
    $self-wrapper.spurt("#!/bin/bash\n# self\n");
    try $self-wrapper.chmod(0o755);

    my $old-path = %*ENV<PATH>;
    %*ENV<PATH> = "$bin-posix:$old-path";
    LEAVE { %*ENV<PATH> = $old-path;
            try $self-bin.rmdir if $self-bin.d }

    my $client = RakuPM::Client.new(
        :target($self-target.parent),
        :repos([RakuPM::Repository::Local.new(:root($tmp.add('empty-repo-p').mkdir))]),
    );
    my @cands = $client.detect-bin-on-path('raku-pm');
    ok @cands.elems >= 1, '扫到至少一个候选';

    my $first = @cands[0];
    ok $first, '第一个候选路径存在';
    ok $first<path> ~~ /raku\-pm$/, '第一个候选路径正确';
    ok ($first<status> eq 'real-file' || $first<status> eq 'symlink-ok'),
       "状态识别正确（real-file 或 symlink-ok），实际={$first<status>}";
    nok $first<ours>, 'fake-bin 不是自装的';
}

# ---------- 4.5 which / cygpath 失败/缺失时，PATH 自扫兜底仍能扫到候选 ----------
# 真实场景（WSL）：① 用户 PATH 里全是 zef 装的旧 wrapper 断链，debianutils which
# 遇断链 symlink 报错返回非 0；② WSL 上 cygpath 不存在，run('cygpath'...) exec
# 失败时 .out.slurp.trim 返回空字符串（不是 Nil/Failure），`//` 兜底不触发，
# ''.IO 报 "Must specify a non-empty string as a path"。
# 两个问题都要修：不依赖 which 退出码 + cygpath 失败显式判退出码与 .chars。
{
    my $bin = $*TMPDIR.add("rakupm-fallback-bin-{ $*PID }-{ now.floor }");
    try $bin.rmdir;
    $bin.mkdir;
    my $real-fake = $bin.add('raku-pm');
    $real-fake.spurt("#!/bin/bash\n# fallback fake\n");
    try $real-fake.chmod(0o755);

    # 造「假 which」+「假 cygpath」放 PATH 最前：永远 exit 1，stdout 空——
    # 模拟 which 遇断链报错 + cygpath 不存在（WSL）。
    my $wd = $*TMPDIR.add("rakupm-fake-utils-{ $*PID }-{ now.floor }");
    try $wd.rmdir;
    $wd.mkdir;
    my $fakewhich = $wd.add('which');
    $fakewhich.spurt("#!/bin/bash\nexit 1\n");
    try $fakewhich.chmod(0o755);
    my $fakecygpath = $wd.add('cygpath');
    $fakecygpath.spurt("#!/bin/bash\nexit 1\n");
    try $fakecygpath.chmod(0o755);

    my $bin-posix = $bin.absolute.Str;
    my $wd-posix  = $wd.absolute.Str;
    # 测试自身的 cygpath 转换也用显式退出码检查（跟 lib 同步）
    try {
        my $r = run('cygpath', '-u', $bin.absolute.Str, :out, :err);
        if $r.defined && $r.exitcode == 0 {
            my $got = $r.out.slurp(:close).trim;
            $bin-posix = $got if $got.chars;
        }
    }
    try {
        my $r = run('cygpath', '-u', $wd.absolute.Str, :out, :err);
        if $r.defined && $r.exitcode == 0 {
            my $got = $r.out.slurp(:close).trim;
            $wd-posix = $got if $got.chars;
        }
    }

    my $old-path = %*ENV<PATH>;
    %*ENV<PATH> = "$wd-posix:$bin-posix:$old-path";
    LEAVE { %*ENV<PATH> = $old-path;
            try $bin.rmdir if $bin.d;
            try $wd.rmdir if $wd.d }

    my $client = RakuPM::Client.new(
        :target($*TMPDIR.add("rakupm-fallback-target-{ $*PID }-{ now.floor }")),
        :repos([RakuPM::Repository::Local.new(:root($tmp.add('empty-repo-fb').mkdir))]),
    );
    my @cands = $client.detect-bin-on-path('raku-pm');
    ok @cands.elems >= 1, 'which+cygpath 全失败时自扫 PATH 仍找到至少一个候选';
    my $found = @cands.first({ .<status> eq 'real-file' });
    ok $found.defined, 'fake-bin 被识别为 real-file（自扫分支 + cygpath 兜底生效）';
    nok $found<ours>, 'fake-bin 不是自装的';
}

# ---------- 5. site-bin-dir + promote-to-site-bin（zef 同款：装完即用）----------
# zef 把 bin wrapper 放进 <rakudo>/share/perl6/site/bin/（默认在 PATH 上），
# 所以 `zef install Foo` 装完命令立即可用。我们模仿：wrapper 复制一份到
# site-bin-dir。测试不碰真实 rakudo —— 注入假 chain / 假 site-bin。
{
    my $client = RakuPM::Client.new(
        :target($tmp.add('promote-target')),
        :repos([RakuPM::Repository::Local.new(:root($tmp.add('empty-repo-pr').mkdir))]),
    );
    my $installer = $client.installer;

    # site-bin-dir 从注入的 chain 里挑 basename == 'site' 的仓库
    my $fake-site = $tmp.add('fake-rakudo').add('share').add('perl6').add('site');
    $fake-site.mkdir;
    my $fake-chain = [
        CompUnit::Repository::Installation.new(:prefix($fake-site.absolute)),
        # 另一个不像 site 的仓库（应被跳过）
        CompUnit::Repository::Installation.new(
            :prefix($tmp.add('fake-vendor').mkdir.absolute)),
    ];
    my $found = $installer.site-bin-dir(:chain($fake-chain));
    is $found.absolute, $fake-site.add('bin').absolute,
       'site-bin-dir：chain 里挑 basename==site 的仓库的 bin/';

    # promote：把一个 wrapper 复制进 site-bin
    my $wrapper = $tmp.add('promote-target').add('bin').add('raku-pm');
    $wrapper.parent.mkdir;
    $wrapper.spurt("#!/usr/bin/env bash\necho demo\n");
    try $wrapper.chmod(0o755);

    my $ok = $installer.promote-to-site-bin($wrapper, :site-bin($fake-site.add('bin')));
    ok $ok, 'promote 到假 site-bin 成功';
    ok $fake-site.add('bin').add('raku-pm').e, 'wrapper 出现在假 site/bin/ 下';
    ok $fake-site.add('bin').add('raku-pm').slurp.contains('demo'),
       'promote 的是同一个 wrapper（内容一致）';

    # 兜底：chain 里没有 site 时退回第一个 Installation 仓库
    my $only-vendor = [CompUnit::Repository::Installation.new(
        :prefix($tmp.add('only-vendor').mkdir.absolute))];
    is $installer.site-bin-dir(:chain($only-vendor)).absolute,
       $tmp.add('only-vendor').add('bin').absolute,
       'chain 无 site → 退回第一个 Installation 仓库';
}

# ---------- 6. 真跑自装 wrapper（模拟 Linux/WSL：装完即用）----------
# 前面测的都是「wrapper 文件长什么样」；这一段真的拿 bash 跑一遍生成的
# wrapper —— 证明自装后敲 `raku-pm`（即 target/bin/raku-pm）能定位 store
# 里的 RakuPM 副本、设好 RAKULIB 并 exec raku。
# Git Bash / Linux / macOS 都有 bash；缺 bash 或 raku 就跳过。
{
    my $has-bash = try { run('bash', '--version', :out, :err).exitcode == 0 } // False;
    # 必须用 bash 找 raku：run('raku') 走 Windows API 找 raku.exe，
    # 但 wrapper 在 bash 子进程里 `exec raku`，bash 用自己的 PATH 解析。
    my $has-raku = $has-bash
        ?? (try { run('bash', '-c', 'raku --version', :out, :err).exitcode == 0 } // False)
        !! False;
    skip '环境无 bash 或 bash 里找不到 raku，跳过端到端执行', 4 unless $has-bash && $has-raku;

    my $client = RakuPM::Client.new(
        :target($tmp.add('exec-target')),
        :repos([RakuPM::Repository::Local.new(:root($tmp.add('empty-repo-ex').mkdir))]),
    );

    # fixture：真实自装形态（bin/raku-pm.raku 打印自身信息，不依赖 RakuPM::Client）
    my $src = $tmp.add('exec-src').mkdir;
    $src.add('lib').mkdir;
    $src.add('lib').add('RakuPM.rakumod').spurt('unit module RakuPM;');
    $src.add('bin').mkdir;
    # 注意：
    #   1. 内容必须用单引号 heredoc（q:to）——双引号里 %*ENV<RAKULIB> 会被
    #      Raku hash 插值成空，生成的脚本直接编译错；
    #   2. 别用 `//` defined-or —— Raku 会把它解析成空 regex，用 ?? !!。
    my $rakusrc = q:to/RAKUSRC/;
#!/usr/bin/env raku
say "MARKER-SRC ", $*PROGRAM.IO.basename;
my $rl = %*ENV<RAKULIB>;
say "MARKER-RAKULIB ", ($rl.defined ?? $rl !! '(none)');
RAKUSRC
    $src.add('bin').add('raku-pm.raku').spurt($rakusrc);
    $src.add('META6.json').spurt(to-json({
        name => 'RakuPM', version => '0.99', auth => 'gitee:test', api => '1',
        provides => { RakuPM => 'lib/RakuPM.rakumod' },
        bin => ['bin/raku-pm.raku'], depends => {},
    }, :sorted-keys));

    $client.install-from-dir($src, :no-test);

    my $wrapper = $client.target.add('bin').add('raku-pm');
    ok $wrapper.e, '自装后 wrapper 存在';

    my $proc = run('bash', $wrapper.Str, :out, :err);
    my $out  = $proc.out.slurp(:close);
    is $proc.exitcode, 0, '直接跑 wrapper 退出码 0（bash，模拟 Linux 形态）';
    ok $out.contains('MARKER-SRC raku-pm.raku'),
       'wrapper 定位并 exec 了 store 里的 raku-pm.raku（不是复制品/断链）';
    ok $out.contains('MARKER-RAKULIB inst#'), 'wrapper 自动设好了 RAKULIB';
}

# ---------- 7. macOS：BSD sort 没有 -V 时 wrapper 仍能跑 ----------
# wrapper 里挑最新版本用 `sort -V`（GNU 扩展）；macOS 自带的 BSD sort 遇到
# -V 会报错且无输出。伪造一个「无 -V 的 sort」放 PATH 最前，模拟 macOS，
# 验证 wrapper 退回字典序后仍能定位 RakuPM 并执行。
{
    my $has-bash = try { run('bash', '--version', :out, :err).exitcode == 0 } // False;
    my $has-raku-in-bash = $has-bash
        ?? (try { run('bash', '-c', 'raku --version', :out, :err).exitcode == 0 } // False)
        !! False;
    skip '环境无 bash 或 bash 里找不到 raku，跳过 macOS sort 模拟', 2 unless $has-raku-in-bash;

    # 复用 section 6 的 target（已在 store 里放了 RakuPM 0.99）
    my $client = RakuPM::Client.new(
        :target($tmp.add('exec-target')),
        :repos([RakuPM::Repository::Local.new(:root($tmp.add('empty-repo-ex2').mkdir))]),
    );
    my $wrapper = $client.target.add('bin').add('raku-pm');
    ok $wrapper.e, 'wrapper 还在（与前一段同一 target）';

    # fakebin/sort：凡是带 -V 就直接失败（模拟 BSD sort），否则委托真 sort
    my $fakebin = $tmp.add('fake-bsd-bin').mkdir;
    my $fake-sort = $fakebin.add('sort');
    $fake-sort.spurt("#!/usr/bin/env bash\n" ~
        "for a in \"\$@\"; do\n" ~
        "    if [ \"\$a\" = \"-V\" ]; then\n" ~
        "        exit 1\n" ~
        "        fi\n" ~
        "    done\n" ~
        "exec /usr/bin/sort \"\$@\"\n");
    try $fake-sort.chmod(0o755);

    my $old-path = %*ENV<PATH>;
    %*ENV<PATH> = "$fakebin.absolute:{ $old-path }";
    LEAVE { %*ENV<PATH> = $old-path }

    # Git Bash 的 which/bash 子进程要 POSIX 形态的 PATH —— 上面拼的是 Windows
    # 路径，Raku run 的子进程（bash）看得到 env，但 Windows 反斜杠在 bash 里
    # 不认。把 fakebin 转成 POSIX 再拼。
    my $fake-posix = try { run('cygpath', '-u', $fakebin.absolute.Str,
                               :out).out.slurp(:close).trim } // $fakebin.absolute.Str;
    %*ENV<PATH> = "$fake-posix:$old-path";

    my $proc = run('bash', $wrapper.Str, :out, :err);
    my $out  = $proc.out.slurp(:close);
    is $proc.exitcode, 0, 'BSD sort 无 -V：wrapper 兜底后仍正常执行';
    ok $out.contains('MARKER-SRC raku-pm.raku'),
       '字典序兜底也定位到了正确的 raku-pm.raku';
}

done-testing;