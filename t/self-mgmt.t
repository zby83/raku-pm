use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Client;
use RakuPM::Repository;
use RakuPM::Distribution;

# self-upgrade / self-remove 命令的测试。
#
# 设计上这两个命令最常踩的坑是：
#   · self-upgrade 不能依赖「自家账本有没有记录 RakuPM」（zef 装的就不在账本里）；
#   · self-remove 误删 / 漏删 —— 所以 --dry 必须真的只报告不落地。
#
# 为了避免网络（真实生态索引），self-upgrade 的两条分支用【注入假仓库】的
# Client 单测覆盖；self-remove 走 CLI、用临时 RAKUPM_TARGET 并种入假文件，
# 全程离线、确定性。

# ---------- 注入假仓库：只实现 self-upgrade 会用到的几个方法 ----------
class FakeRepo does RakuPM::Repository {
    has Str            $.id       = 'fake';
    has %.versions is rw;   # 发行版名 => 版本列表

    method find-providers(Str $m --> List) {
        %.versions{$m}:exists ?? ($m,) !! ()
    }
    method all-distributions(--> List) { %.versions.keys.List }
    method available-versions(Str $n --> List) {
        (%.versions{$n} // []).List
    }
    method fetch-distribution(Str $n, Str $v --> RakuPM::Distribution) {
        RakuPM::Distribution.new(:name($n), :version($v))
    }
    method source-dir-for(Str $n, Str $v --> IO::Path) { IO::Path }
}

# 临时目录 + 进程级清理
my $base = $*TMPDIR.add('rakupm-selfmgmt-' ~ $*PID ~ '-' ~ now.floor);
$base.mkdir;
END {
    try {
        # 递归删临时根（Raku 没有 rmtree，手动来）
        sub rm(IO::Path $d) {
            for $d.dir -> $e { $e.d ?? rm($e) !! $e.unlink }
            $d.rmdir;
        }
        rm($base) if $base.d;
    }
}

# 把 $*OUT 临时重定向到文件，返回 slurp 后的内容。
# 用于断言 Client 方法的 say 输出（self-upgrade 的"已是最新"提示）。
sub capture(&block --> Str) {
    my $f = $base.add('cap-' ~ $*PID ~ '-' ~ now.Num ~ '.txt');
    my $fh = $f.open(:w);
    {
        my $*OUT = $fh;
        &block();
    }
    $fh.close;
    my $txt = $f.slurp;
    $f.unlink;
    $txt
}

# =========================================================================
# 一、self-upgrade —— Client 单测（注入假仓库，离线）
# =========================================================================

# 1) 已是最高版本：仓库最高 == 当前 → 直接报告"已是最新"，且不进入 install（无网络）
{
    my $tmp = $base.add('up-latest');
    $tmp.mkdir;
    my $client = RakuPM::Client.new(
        :target($tmp),
        :repos([ FakeRepo.new(versions => { RakuPM => ['0.22.2'] }) ]),
    );
    my $out = capture { $client.self-upgrade(:current('0.22.2'), :dry) };
    like $out, /'已是最新版本 0.22.2'/,
        'self-upgrade: 当前==仓库最高 → 报"已是最新"，不进入安装';
}

# 2) 仓库里找不到 RakuPM → 直接 die 提示，而不是默默装错东西
{
    my $tmp = $base.add('up-empty');
    $tmp.mkdir;
    my $client = RakuPM::Client.new(
        :target($tmp),
        :repos([ FakeRepo.new(versions => {}) ]),
    );
    my $died = False;
    try {
        $client.self-upgrade(:current('0.22.2'));
        CATCH { default { $died = True; ok .Str.contains('找不到 RakuPM'),
                            'self-upgrade: 无可用版本 → 报错提示'; } }
    }
    ok $died, 'self-upgrade: 仓库无 RakuPM 时抛出异常（不静默继续）';
}

# 3) 仓库更高：dry 模式下只解析不落地（不真正 install）。
#    这里验证"更高才动手"的判断 —— 输出应出现升级方向提示，且确实没装进去。
{
    my $tmp = $base.add('up-newer');
    $tmp.mkdir;
    my $client = RakuPM::Client.new(
        :target($tmp),
        :repos([ FakeRepo.new(versions => { RakuPM => ['0.99.0'] }) ]),
    );
    my $out = capture { $client.self-upgrade(:current('0.22.2'), :dry) };
    like $out, /'升级 raku-pm：0.22.2 -> 0.99.0'/,
        'self-upgrade: 仓库更高 → 报出升级方向（0.22.2 -> 0.99.0）';
    # 真正的保证：--dry 没有把 RakuPM 装进 site / 账本（不依赖"空目录是否被建"这种实现细节）
    ok $client.installer.installed-versions('RakuPM').elems == 0,
        'self-upgrade --dry：未真正激活（RakuPM 未进入账本/site）';
    # .e 比 .d 稳：本机 Raku 里 .d 对不存在路径会抛 X::IO::DoesNotExist
    ok $tmp.add('site').e === False,
        'self-upgrade --dry：未创建 site/ 目录';
}

# =========================================================================
# 二、self-remove —— CLI 测试（临时 target，种入假文件，离线）
# =========================================================================

my $bin = $*PROGRAM.parent(2).add('bin').add('raku-pm.raku');
ok $bin.e, 'bin/raku-pm.raku 存在';

sub run-self($args, $target --> Proc) {
    my %env = %( %*ENV, RAKUPM_TARGET => $target.absolute );
    run('raku', $bin.absolute.Str, |$args, :out, :err, :env(%env));
}

# 4) self-remove --dry 在空 target 上：退出 0、报 dry-run、什么都没删
{
    my $tmp = $base.add('rm-dry-empty');
    $tmp.mkdir;
    my $proc = run-self(['self-remove', '--dry'], $tmp);
    is $proc.exitcode, 0, 'self-remove --dry（空 target）退出码 0';
    my $out = $proc.out.slurp(:close);
    ok $out.contains('未实际删除'), 'self-remove --dry：明确提示未实际删除';
    ok $tmp.d, 'self-remove --dry：target 目录仍存在（未删）';
}

# 5) self-remove --dry 不删除已种入的 wrapper 与 store 快照
{
    my $tmp = $base.add('rm-dry-planted');
    $tmp.mkdir;
    my $bin-dir = $tmp.add('bin');  $bin-dir.mkdir;
    my $wrap    = $bin-dir.add('raku-pm');  $wrap.spurt('# wrapper');
    my $snap    = $tmp.add('store').add('RakuPM').add('0.0.1');
    $snap.mkdir;  $snap.add('x.txt').spurt('hi');

    my $proc = run-self(['self-remove', '--dry'], $tmp);
    is $proc.exitcode, 0, 'self-remove --dry（已种入文件）退出码 0';
    ok $wrap.e,  'self-remove --dry：wrapper 未被删除';
    ok $snap.e,  'self-remove --dry：store 快照未被删除';
    ok $proc.out.slurp(:close).contains('未实际删除'),
        'self-remove --dry：输出含 dry-run 提示';
}

# 6) self-remove 真实运行：删掉 wrapper 与 store 快照，退出 0
{
    my $tmp = $base.add('rm-real');
    $tmp.mkdir;
    my $bin-dir = $tmp.add('bin');  $bin-dir.mkdir;
    my $wrap    = $bin-dir.add('raku-pm');  $wrap.spurt('# wrapper');
    my $wrap-bat= $bin-dir.add('raku-pm.bat'); $wrap-bat.spurt('@echo');
    my $snap    = $tmp.add('store').add('RakuPM').add('0.0.1');
    $snap.mkdir;  $snap.add('x.txt').spurt('hi');

    my $proc = run-self(['self-remove'], $tmp);
    is $proc.exitcode, 0, 'self-remove（真实）退出码 0';
    ok !$wrap.e,    'self-remove：wrapper raku-pm 已删除';
    ok !$wrap-bat.e,'self-remove：wrapper raku-pm.bat 已删除';
    ok !$snap.e && !$snap.parent.d, 'self-remove：store/RakuPM 快照已删除';
    my $out = $proc.out.slurp(:close);
    ok $out.contains('删除 wrapper'), 'self-remove：输出含"删除 wrapper"';
    ok $out.contains('已卸载 raku-pm'), 'self-remove：输出含"已卸载 raku-pm"';
}

done-testing;
