use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Repositories;

# 默认索引覆盖回归测试（0.36.8）。
#
# 背景：用户 `zef install raku-pm` 后装 `Terminal::Spinners` 报
# 「在所有已配置的仓库里都找不到模块」。根因不是解析代码坏掉，而是
# 默认只挂了 zef 一个索引，而该模块只在 cpan / REA 里有。这次把默认
# 索引扩成 zef + cpan + rea，本地目录仍挂 local。
#
# 本测试只验证「无 repositories.json 时默认 entries 的名字集合」，不触网，
# 也不依赖本地缓存索引内容——保证 `zef install` 一次就能拿到完整候选来源。

plan 6;

my $tmp = $*TMPDIR.add("rakupm-repdef-{+$*PID}");
$tmp.mkdir;
END { try $tmp.rmdir }

# 不存在的 config 文件 → 走默认分支
my $repos = RakuPM::Repositories.new(
    :config-file($tmp.add('repositories.json')),
    :cache-root($tmp), :repo-root($tmp.Str));
$repos.load;

my @names = $repos.entries.map(*<name>);
is @names.join(', '), 'zef, cpan, rea, local',
    '默认索引为 zef + cpan + rea + 本地';

# 顺序也要稳定：zef 在前（主索引），local 在最后
is @names[0], 'zef', 'zef 是第一个默认索引';
is @names[*-1], 'local', 'local 在默认列表末尾';

# 本地仓库路径统一成平台形态：配置里的 `C:/…`（正斜杠）在 Windows 上要变成
# 反斜杠，否则 `repos list` 与仓库 id（`local:<路径>`）会混两种分隔符；
# 非 Windows 原样保留（不能篡改）。
{
    my $cfg = $tmp.add('repositories-win.json');
    $cfg.spurt('{"version":1,"repos":[{"name":"local","type":"local","path":"C:/my-repo"}]}');
    {
        my $*DISTRO = Distro.new(:name('win32'));
        my $r = RakuPM::Repositories.new(:config-file($cfg), :cache-root($tmp),
                                         :repo-root('.'));
        $r.load;
        is $r.entries[0]<path>, 'C:\my-repo',
           'win32：配置里的 C:/… 本地仓库路径载入即归一成反斜杠';
        ok $r.describe.contains('C:\my-repo'),
           'win32：repos list（describe）打印反斜杠路径，不混 /';
    }
    {
        my $*DISTRO = Distro.new(:name('linux'));
        my $r = RakuPM::Repositories.new(:config-file($cfg), :cache-root($tmp),
                                         :repo-root('.'));
        $r.load;
        is $r.entries[0]<path>, 'C:/my-repo',
           'linux：本地仓库路径原样保留（不篡改）';
    }
}
