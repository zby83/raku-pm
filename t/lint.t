use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use JSON::Fast;
use RakuPM::Lint;

# t/lint.t —— RakuPM::Lint 三条规则的阳性 + 阴性对照。
#
# 【防假绿纪律（NamedArgCheck 的教训：检查器假绿比没有检查更糟）】
# 每条规则都必须有「该沉默必须沉默」的阴性对照：
#   unused-use   → 用到的本地 use、外部模块 use 都不许报
#   missing-type → 有类型的、私有 ! 方法、slurpy 参数、sigil 形参（@ % &）、
#                  隐式 invocant 都不许报
#   prefer-bind  → 改写过的、方法调用接收者、已 := 绑定的、初始化器读标量
#                  容器/元素的（:= 会变活别名）都不许报
#   bind-then-write → 值绑定后被改写的报（阳性）；容器别名写穿的不许报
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
    method bad($x, @dirs, %opts, &fn) { $x }
    method !hidden($y) { $y }
    method slurpy(*@args) { @args }
}

sub use-helper() { helper() }

my $once = 1;
my $twice = 1;
$twice = 2;
my $arr = [];
$arr.push(1);
my $linked = $once;
my int $native = 3;
my $bound := 1;
$bound = 2;
my $boxed := $once;
$boxed = 5;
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
is %by<bind-then-write>.elems, 1, 'bind-then-write 恰好 1 条（$bound := 后又写）';
is %by<parse-error>.elems, 1, 'parse-error 恰好 1 条（Broken.rakumod）';
is $r<findings>.elems, 5, '总共 5 条发现';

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
nok %by<missing-type>.grep({ .<msg>.contains('@dirs') || .<msg>.contains('%opts')
                          || .<msg>.contains('&fn') }),
    '阴性：sigil 形参（@ % &）不报 —— sigil 即类型约束，前置注解实测变元素类型';
nok %by<prefer-bind>.grep({ .<msg>.contains('$twice') }),
    '阴性：赋值改写过的 $twice 不报';
nok %by<prefer-bind>.grep({ .<msg>.contains('$arr') }),
    '阴性：方法调用接收者 $arr.push 不报';
nok %by<prefer-bind>.grep({ .<msg>.contains('$linked') }),
    '阴性：初始化器读标量容器（my $linked = $once）不报 —— := 会变活别名';
nok %by<prefer-bind>.grep({ .<msg>.contains('$native') }),
    '阴性：原生类型 my int 不报 —— 禁止 :=（编译错）';
ok %by<bind-then-write>.grep({ .<msg>.contains('$bound') }).elems == 1,
    '阳性：值绑定后被改写（$bound := … 然后 $bound = 2）点名';
nok %by<bind-then-write>.grep({ .<msg>.contains('$boxed') }),
    '阴性：容器别名写穿（$boxed := $once 然后 $boxed = 5）合法不报';
nok %by<prefer-bind>.grep({ .<msg>.contains('$x') || .<msg>.contains('$y') }),
    '阴性：方法形参（无 initializer）不进 prefer-bind';

# ---------- 非法路径：目录不存在直接 die（与 Author.check 同惯例）----------
dies-ok { RakuPM::Lint.lint($base.add('NoSuch-Dir'), :quiet) }, '目录不存在时 die';

# ---------- CLI 接线：退出码与输出 ----------
my $bin = $*PROGRAM.parent(2).add('bin').add('raku-pm.raku');
ok $bin.e, 'bin/raku-pm.raku 存在';

my $proc = run('raku', $bin.absolute.Str, 'lint', $root.absolute.Str, :out, :err);
is $proc.exitcode, 1, 'CLI：有发现时退出码 1';
my $out := $proc.out.slurp(:close);
like $out, /'unused-use'/, 'CLI 输出带规则标签';
like $out, /'发现 5 个问题'/, 'CLI 输出汇总行';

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

# ---------- baseline（ratchet）：写入 / 豁免 / 行号漂移免疫 / 新增检测 ----------
# 夹具此刻有 4 条发现：3 条建议 + Broken 的 1 条 parse-error。

my $wr := RakuPM::Lint.lint($root, :quiet, :write-baseline);
my $bl-file = $root.add('lint-baseline.json');
ok $bl-file.e, 'write-baseline：写出 lint-baseline.json';
my $bl-data = from-json($bl-file.slurp);
is $bl-data<findings>.elems, 4, '基线收录 4 条建议（parse-error 不入基线）';
nok $bl-data<findings>.grep({ .<rule> eq 'parse-error' }),
    '阴性：parse-error 永不写进基线';
is $wr<baseline-written>, 4, '返回值 baseline-written = 4';
ok !$wr<ok>, 'write-baseline：夹具有 parse-error → ok 仍 False（硬错误不被写基线掩盖）';

my $br = RakuPM::Lint.lint($root, :quiet, :baseline);
is $br<baselined>, 4, 'baseline 模式：4 条建议全部豁免';
is $br<findings>.elems, 1, 'baseline 模式：只剩 parse-error（硬错误永不豁免）';
ok $br<findings>[0]<rule> eq 'parse-error', '剩余的就是那条 parse-error';
ok !$br<ok>, 'baseline 模式：有 parse-error → ok=False';

# 行号漂移免疫：Bad.rakumod 顶部插一行注释，全部行号 +1 —— 基线匹配不看行号，
# 存量豁免必须原样成立（若匹配键含行号，这里会把 3 条全误判成新增）。
my $bad-file = $root.add('lib/Bad.rakumod');
$bad-file.spurt("# 顶部注释（行号漂移对照）\n" ~ $bad-file.slurp);
my $br2 = RakuPM::Lint.lint($root, :quiet, :baseline);
is $br2<baselined>, 4, '行号整体 +1 后存量仍全部豁免（匹配键不含行号）';
is $br2<findings>.elems, 1, '行号漂移不产生假新增（仍只有 parse-error）';

# 真新增：追加一个从不重绑定的 my 标量
$bad-file.spurt($bad-file.slurp ~ "\nmy \$fresh-var = 1;\n");
my $br3 = RakuPM::Lint.lint($root, :quiet, :baseline);
is $br3<baselined>, 4, '新增不影响存量豁免';
is $br3<findings>.elems, 2, '真新增被报出（parse-error + 1 条新建议）';
ok $br3<findings>.grep({ .<msg>.contains('$fresh-var') }).elems == 1,
    '新增的正是 $fresh-var 的 prefer-bind';
ok !$br3<ok>, '有新增 → ok=False（门禁语义）';

# 基线文件缺失时 --baseline 要报错（提示先写入）
dies-ok { RakuPM::Lint.lint($clean, :quiet, :baseline) },
    '基线文件不存在时 :baseline die（提示先 --write-baseline）';

# CLI 旗标接线（--baseline 注册与传递）
$proc = run('raku', $bin.absolute.Str, 'lint', '--baseline', $root.absolute.Str,
            :out, :err);
is $proc.exitcode, 1, 'CLI --baseline：有新增/硬错误 → 退出码 1';
my $bl-out := $proc.out.slurp(:close);
like $bl-out, /'基线豁免'/, 'CLI --baseline 输出带基线豁免信息';
like $bl-out, /'新问题'/, 'CLI --baseline 按「新问题」口径汇总';

# ---------- --staged（预提交钩子语义）：范围收敛 + 两档门禁 ----------
# $root 此刻已有基线（4 条），Bad.rakumod 含行号漂移 + 新增 $fresh-var。
# git init 后只暂存 Bad.rakumod → 只应查这 1 个文件、存量照常豁免。
run('git', 'init', $root.absolute.Str, :out, :err);
run('git', '-C', $root.absolute.Str, 'add', 'lib/Bad.rakumod', :out, :err);

my $sg1 = RakuPM::Lint.lint($root, :quiet, :staged);
is $sg1<files>, 1, '--staged：只查暂存的 1 个文件（不扫全库）';
is $sg1<baselined>, 4, '--staged：自动识别基线，存量照常豁免';
ok $sg1<findings>.grep({ .<msg>.contains('$fresh-var') }).elems == 1,
    '--staged：暂存文件里的真新增被报出';
ok !$sg1<ok>, '--staged + 基线：有新增 → ok=False';

dies-ok { RakuPM::Lint.lint($root, :quiet, :staged, :write-baseline) },
    '--staged 与 --write-baseline 互斥（防把非暂存存量挤出基线）';

# 无基线仓库的两档门禁（与 preflight --lint 同款）：
#   只有建议 → 不阻断；出现 parse-error → 阻断。
my $sg-dir = $base.add('Staged-Dist');
$sg-dir.mkdir;
mk($sg-dir.add('lib/Only.rakumod'), q:to/RAKU/);
unit module Only;
my $lonely = 1;
RAKU
run('git', 'init', $sg-dir.absolute.Str, :out, :err);
run('git', '-C', $sg-dir.absolute.Str, 'add', 'lib/Only.rakumod', :out, :err);

my $sg2 = RakuPM::Lint.lint($sg-dir, :quiet, :staged);
is $sg2<files>, 1, '无基线 --staged：查到暂存文件';
is $sg2<findings>.elems, 1, '建议照报（恰好 1 条 prefer-bind）';
ok $sg2<ok>, '无基线门禁：只有建议 → ok=True 不阻断（preflight 同款）';

mk($sg-dir.add('lib/Broken2.rakumod'), q:to/RAKU/);
unit module Broken2;
sub {
RAKU
run('git', '-C', $sg-dir.absolute.Str, 'add', 'lib/Broken2.rakumod', :out, :err);
my $sg3 = RakuPM::Lint.lint($sg-dir, :quiet, :staged);
is $sg3<files>, 2, '两个源文件都暂存 → 都查';
ok $sg3<findings>.grep({ .<rule> eq 'parse-error' }).elems == 1, '硬错误报出';
ok !$sg3<ok>, '无基线门禁：有 parse-error → ok=False 阻断';

done-testing;
