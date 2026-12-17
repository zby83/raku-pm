use Test;

# 回归：拿不到非阻塞锁时，lock 返回的是 Failure（不是抛异常）。
# 老代码 `try { $fh.lock(:non-blocking); True } // False` 把它当异常吞，
# Failure 一直没人认领，轮询一阵后 GC 触发 DESTROY 就在 stderr 刷：
#   WARNING: unhandled Failure detected in DESTROY ...
#   Could not obtain non-blocking, exclusive lock: Failed to lock filehandle: 33
# 这里用真子进程持锁 + 真子进程探测，钉死 try-lock / held-by-other 两条路径
# 都不再产生该警告，且锁语义（被占 → False）不变。

%*ENV<RAKUPM_NO_LOCK>:delete;
%*ENV<RAKUPM_LOCK_TOKEN>:delete;
%*ENV<RAKUPM_LOCK_FILE>:delete;

my $dir = $*TMPDIR.add("rakupm-lockwarn-{$*PID}-{now.floor}").mkdir;
my $lf := $dir.add('.raku-pm.run.lock');
my $flag = $dir.add('release.flag');

sub rm-tree(IO::Path $p) {
    return unless $p.e;
    if $p.d {
        my @e = $p.dir;
        rm-tree($_) for @e;
        try { $p.rmdir }
    }
    else { try { $p.unlink } }
}
LEAVE { rm-tree($dir) if $dir.e }

my $lib-str := $*PROGRAM.parent.parent.add('lib').Str;
my $helper  := $*PROGRAM.parent.parent.add('t').add('file-lock-helper.raku').Str;

my $holder = Proc::Async.new($*EXECUTABLE, '-I', $lib-str, $helper,
                             $lf.Str, '0', 'hold-flag', $flag.Str);
my $ready = Promise.new;
$holder.stdout.lines.tap({ $ready.keep if $_.starts-with('HELD') });
$holder.stderr.lines.tap(-> $line { });
my $holder-done := $holder.start;
await $ready;

sub run-waiter(Str $mode, Str $extra = '') {
    my @args = $*EXECUTABLE, '-I', $lib-str, $helper, $lf.Str, '0', $mode;
    @args.push($extra) if $extra.chars;
    my $p = Proc::Async.new(|@args, :out, :err);
    my $out = '';
    my $err = '';
    $p.stdout.tap: { $out ~= $_ };
    $p.stderr.tap: { $err ~= $_ };
    await $p.start;
    %( out => $out, err => $err );
}

# 连续探测 3000 次（足以逼出 GC）：锁被占 → 每次都返回 True，且无 DESTROY 警告。
my %probe = run-waiter('probe-many', '3000');
is %probe<out>.trim, 'PROBED 3000', 'held-by-other 3000 次探测：锁被占且返回值不变';
nok %probe<err>.contains('unhandled Failure detected'),
    'held-by-other 被占路径不产生 unhandled Failure 警告';
nok %probe<err>.contains('Failed to lock filehandle'),
    'held-by-other 被占路径不再泄漏底层锁错误文本';

# 单次 acquire 失败路径（timeout=0）：拿不到锁照常失败退出，且同样无警告。
my %try = run-waiter('try');
is %try<out>.trim, 'FAIL', 'acquire 拿不到锁时照常失败（语义不变）';
nok %try<err>.contains('unhandled Failure detected'),
    'try-lock 被占路径不产生 unhandled Failure 警告';

$flag.spurt('');
await $holder-done;

done-testing;
