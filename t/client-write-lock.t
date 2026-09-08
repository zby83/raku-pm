use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Client;
use RakuPM::Repository::Local;

# Client.with-write-lock：CLI 每个写命令都走它。这里钉死的是「加了但没加对」
# 最常见的三种走样：
#   1. 嵌套调用（install 内部再调 install）把自己锁死；
#   2. 提前 return（--no-lock）时 LEAVE 对未初始化的 $lock 调 release 而崩；
#   3. 持锁期间没给子进程开绿灯，导致 Build.pm 里再调 raku-pm 时自锁等到超时。

my $dir  = $*TMPDIR.add('rakupm-wl-' ~ $*PID ~ '-' ~ now.floor).mkdir;
LEAVE { try { .unlink } for $dir.dir; try { $dir.rmdir } }
my $lib-str = $*PROGRAM.parent.parent.add('lib').Str;
my $helper  = $*PROGRAM.parent.parent.add('t').add('file-lock-helper.raku');
my $lock-file = $dir.add('.raku-pm.run.lock');

# 用空的本地目录仓库，避免测试联网拉生态索引
my $empty-repo = $*TMPDIR.add('rakupm-wlrepo-' ~ $*PID ~ '-' ~ now.floor).mkdir;
LEAVE { try { $empty-repo.rmdir } }

my $client = RakuPM::Client.new(
    :target($dir),
    :repo-root('.'),
    :repos(RakuPM::Repository::Local.new(:root($empty-repo))),
);

# ---------- 1. 正常执行，返回 block 的值 ----------
{
    my $r = $client.with-write-lock({ '返回值' }, :what('测试'));
    is $r, '返回值', 'with-write-lock 返回 block 的值';
    ok $lock-file.e, '锁文件在 target 下被创建';
}

# ---------- 2. 持锁期间别的进程拿不到（CLI 层的锁真的生效） ----------
{
    $client.with-write-lock({
        my $p = run($*EXECUTABLE, '-I', $lib-str, $helper.Str,
                    $lock-file.Str, '1', 'try', :out, :err);
        is $p.out.slurp(:close).trim, 'FAIL', '持锁期间另一个进程拿不到锁';
    }, :what('外层'));

    my $p = run($*EXECUTABLE, '-I', $lib-str, $helper.Str,
                $lock-file.Str, '1', 'try', :out, :err);
    is $p.out.slurp(:close).trim, 'GOT', 'block 结束后锁被释放';
}

# ---------- 3. 嵌套调用不死锁（install 里再调 install 是常态） ----------
{
    my &nested = {
        $client.with-write-lock({
            $client.with-write-lock({ '内层' }, :what('内层'));
        }, :what('外层'));
    };
    lives-ok(&nested, '嵌套 with-write-lock 不死锁');
}

# ---------- 4. 持锁期间给子进程开绿灯，结束后恢复原值 ----------
{
    $client.with-write-lock({
        is %*ENV<RAKUPM_NO_LOCK>, '1',
           '持锁期间设了 RAKUPM_NO_LOCK=1（Build.pm 里再调 raku-pm 不会自锁）';
    }, :what('绿灯'));

    nok %*ENV<RAKUPM_NO_LOCK>.defined,
        'block 结束后 RAKUPM_NO_LOCK 被恢复（不能污染后续命令）';
}

# ---------- 5. --no-lock 跳过锁，且不会因 LEAVE 崩溃 ----------
{
    my $r = '';
    my &skipped = { $r = $client.with-write-lock({ '跳过' }, :what('x'), :no-lock(True)) };
    lives-ok(&skipped, '--no-lock 时不会崩（LEAVE 里 $lock 还没赋值）');
    is $r, '跳过', '--no-lock 时 block 照常执行';
}

done-testing;
