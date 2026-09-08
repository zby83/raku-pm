# 测试辅助：操作一把 FileLock，供 t/file-lock.t 起子进程验证跨进程互斥。
#
# 用法：raku -Ilib t/file-lock-helper.raku <锁文件路径> <秒数> [mode]
#   mode=hold（默认）：拿锁 → 打印 "HELD <pid>" → 持 N 秒 → 释放 → 打印 RELEASED
#   mode=try        ：只试一次（:timeout(0)），打印 GOT 或 FAIL 后退出
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::FileLock;

my ($path, $secs, $mode) = @*ARGS;

if ($mode // '') eq 'try' {
    my $lock = RakuPM::FileLock.new(:path($path.IO));
    my $ok   = (try { $lock.acquire(:what('helper 试锁'), :timeout(0), :wait(False)); True }) // False;
    say $ok ?? 'GOT' !! 'FAIL';
    exit 0;
}

my $lock = RakuPM::FileLock.new(:path($path.IO));
$lock.acquire(:what('helper 持锁'), :timeout(30));
say "HELD {$*PID}";
$*OUT.flush;
sleep ($secs // 3).Int;
$lock.release;
say "RELEASED {$*PID}";
