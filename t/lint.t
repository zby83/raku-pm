use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Lint;

# t/lint.t —— RakuPM::Lint 三条规则的阳性 + 阴性对照。
#
# 【防假绿纪律（NamedArgCheck 的教训：检查器假绿比没有检查更糟）】
# 每条规则都必须有「该沉默必须沉默」的阴性对照：
#   unused-use   → 用到的本地 use、外部模块 use 都不许报
#   missing-type → 有类型的、私有 ! 方法、slurpy 参数、隐式 invocant 都不许报
#   prefer-bind  → 改写过的、方法调用接收者、已 := 绑定的都不许报
# 断言里同时钉死行号（1 基）与列号 —— line-of 是 0 基索引，展示曾差过 1。
#
# 纯本地：不碰网络、不碰真实账本；临时目录用 PID+时间戳并在 END 里递归清理
# （TMPDIR 残骸是登记在案的坑，别再添）。

my $base = $*TMPDIR.add("rakupm-lint-{$*PID}-" ~ now.floor);
END {
    try {
        sub rm(IO::Path $d) {
            for $d.dir -> $e { $e.d ?? rm($e) !! (try $e.unlink) }
            try $d.rmdir;
        }
        rm($base) if $base.d;
    }
}

sub mk(IO::Path $p, Str $content = '') {
    $p.parent.mkdir(:parents);
    $p.spurt($content);
}

# ---------- 夹具：一个「三条规则各命中一次 + 各有阴性对照」的发行版 ----------
my $root = $base.add('Demo-Dist');
$root.mkdir;

mk($root.add('lib/Demo/Util.rakumod'), q:to/RAKU/);
unit module Demo::Util;
sub helper() is export { 1 }
RAKU

mk($root.add('lib/Demo/Types.rakumod'), q:to/RAKU/);
unit module Demo::Types;
RAKU

mk($root.add('lib/Bad.rakumod'), q:to/RAKU/);
unit module Bad;
use Demo::Util;
use Demo::Types;
use JSON::Fast;

class C {
    method ok(Int $x --> Int) { $x }
    method bad($x) { $x }
    method !hidden($y) { $y }
    method slurpy(*@args) { @args }
}

sub use-helper() { helper() }

my $once = 1;
my $twice = 1;
$twice = 2;
my $arr = [];
$arr.push(1);
RAKU

mk($root.add('lib/Broken.rakumod'), q:to/RAKU/);
unit module Broken;
sub {
RAKU

# ---------- 模块级：全量跑一遍 ----------
my $r = RakuPM::Lint.lint($root, :quiet);

ok !$r<ok>, '有发现时 ok=False（退出码语义）';
is $r<files>, 4, '扫描 4 个文件（lib/ 下 4 个源码）';

my %by = $r<findings>.classify(*<rule>);

# ---- 阳性：每条规则恰好命中一次 ----
is %by<unused-use>.elems, 1, 'unused-use 恰好 1 条';
is %by<missing-type>.elems, 1, 'missing-type 恰好 1 条';
is %by<prefer-bind>.elems, 1, 'prefer-bind 恰好 1 条';
is %by<parse-error>.elems, 1, 'parse-error 恰好 1 条（Broken.rakumod）';
is $r<findings>.elems, 4, '总共 4 条发现';

# ---- 行号/列号钉死（1 基；line-of 0 基的坑曾让全部差 1）----
my $uu = %by<unused-use>[0];
is $uu<file>, 'lib/Bad.rakumod', 'unused-use 指向 Bad.rakumod';
is $uu<line>, 3, 'unused-use 行号 = use Demo::Types 所在第 3 行（1 基）';

my $mt = %by<missing-type>[0];
is $mt<line>, 8, 'missing-type 行号 = method bad 所在第 8 行（1 基）';
is $mt<col>, 16, 'missing-type 列号 = $x 所在列（1 元）';
ok $mt<msg>.contains('bad'), 'missing-type 指认的是 bad 方法';

my $pb = %by<prefer-bind>[0];
is $pb<line>, 15, 'prefer-bind 行号 = my $once 所在第 15 行（1 基）';
ok $pb<msg>.contains('$once'), 'prefer-bind 指认的是 $once';

# ---- 阴性对照（该沉默必须沉默；Hash 取值用 subscript，别用 .msg 方法）----
nok %by<unused-use>.grep({ .<msg>.contains('Demo::Util') }),
    '阴性：用到的本地 use（Demo::Util 有 helper() 引用）不报';
nok %by<unused-use>.grep({ .<msg>.contains('JSON::Fast') }),
    '阴性：外部模块 use 无法静态解析导出，跳过不报';
nok %by<missing-type>.grep({ .<msg>.contains('method ok') || .<msg>.contains('的参数 $x') && .<msg>.contains('ok') }),
    '阴性：有类型约束的参数不报';
nok %by<missing-type>.grep({ .<msg>.contains('hidden') }),
    '阴性：私有方法 !hidden 不报（.private 访问器过滤）';
nok %by<missing-type>.grep({ .<msg>.contains('@args') || .<msg>.contains('slurpy') }),
    '阴性：slurpy *@args 不报';
nok %by<prefer-bind>.grep({ .<msg>.contains('$twice') }),
    '阴性：赋值改写过的 $twice 不报';
nok %by<prefer-bind>.grep({ .<msg>.contains('$arr') }),
    '阴性：方法调用接收者 $arr.push 不报';
nok %by<prefer-bind>.grep({ .<msg>.contains('$x') || .<msg>.contains('$y') }),
    '阴性：方法形参（无 initializer）不进 prefer-bind';

# ---------- 非法路径：目录不存在直接 die（与 Author.check 同惯例）----------
dies-ok { RakuPM::Lint.lint($base.add('NoSuch-Dir'), :quiet) }, '目录不存在时 die';

# ---------- CLI 接线：退出码与输出 ----------
my $bin = $*PROGRAM.parent(2).add('bin').add('raku-pm.raku');
ok $bin.e, 'bin/raku-pm.raku 存在';

my $proc = run('raku', $bin.absolute.Str, 'lint', $root.absolute.Str, :out, :err);
is $proc.exitcode, 1, 'CLI：有发现时退出码 1';
my $out = $proc.out.slurp(:close);
like $out, /'unused-use'/, 'CLI 输出带规则标签';
like $out, /'发现 4 个问题'/, 'CLI 输出汇总行';

# 干净发行版 → 0
my $clean = $base.add('Clean-Dist');
mk($clean.add('lib/Clean.rakumod'), q:to/RAKU/);
unit module Clean;
class K {
    method m(Int $x --> Int) { $x }
    method !h(Str $s) { $s }
}
my $v := 1;
say $v;
RAKU
$proc = run('raku', $bin.absolute.Str, 'lint', $clean.absolute.Str, :out, :err);
is $proc.exitcode, 0, 'CLI：无发现时退出码 0';
like $proc.out.slurp(:close), /'✓ 未发现问题'/, 'CLI：干净时报 ✓';

done-testing;
