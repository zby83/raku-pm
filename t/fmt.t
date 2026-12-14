use Test;
use lib 'lib';
use RakuPM::Fmt;
use RakuPM::Fmt::Source;
use RakuPM::Fmt::Rule;

# raku-pm fmt：三条保守规则的行为 + 幂等 + 字面量/heredoc/注释保真 +
# 指纹敏感性 + 保真守卫（注入会改语义的假规则）+ CLI 四种模式。

my $fmt = RakuPM::Fmt.new;

# ---- 规则行为（进程内，单文件）----
my $r1 = $fmt.format("my \$x=1;\n");
is $r1.formatted, "my \$x = 1;\n", 'infix-spacing：声明里的 = 两侧加空格';
ok $r1.changed, 'changed 标记为真';

my $r2 = $fmt.format("sub f(*\@) \{ \}\nf(1 ,2);\n");
is $r2.formatted, "sub f(*\@) \{ \}\nf(1, 2);\n", 'comma-spacing：逗号前无空格、后一空格';

my $r3 = $fmt.format("say 1;   \n");
is $r3.formatted, "say 1;\n", 'trailing-whitespace：行尾空白移除、文件以一个换行结尾';

my $r4 = $fmt.format("say 1;\n");
is $r4.formatted, "say 1;\n", '已合规文本原样（changed=False）';
ok !$r4.changed, 'changed 标记为假';

# ---- 幂等：格式化两次 == 一次 ----
my $again = $fmt.format($r2.formatted);
is $again.formatted, $r2.formatted, '幂等：format(format(x)) == format(x)';

# ---- 保真：字面量 / heredoc / 注释不许动 ----
my $lit = $fmt.format("my \$t = \"trailing   \";\nsay \$t;\n");
ok $lit.formatted.contains('"trailing   "'), '字符串内容的行尾空白不动';

my $hd = $fmt.format("my \$h = q:to/E/;\nbody   \nE\nsay \$h;\n");
ok $hd.formatted.contains("body   "), 'heredoc 正文行尾空白不动（字面量标记）';

my $cm = $fmt.format("say 1; # note\n");
ok $cm.formatted.contains("# note"), '注释文本保留';

my $range = $fmt.format("my \@a = 1..10;\nsay \@a;\n");
ok $range.formatted.contains('1..10'), '范围运算符保持紧凑（.. 不加空格）';

# ---- 1.9.0 扩容规则：indent / align-comments / signature-wrap / single-quotes ----
# 夹具声明变量（fmt 跑 raku -c 同语义，未声明会编译错）
my $ind = $fmt.format("my \$a = 1; my \$b = 2;\nif \$a \{\nsay \$b;\n\}\n");
ok $ind.formatted.contains("    say \$b;"), 'indent：嵌套深度缩进（默认 4）';

my $al = $fmt.format("say 1;   # one\nsay 22; # two\n");
# 实测（上游语义）：target = 注释起始列 max + 2；只有【未达标的行】被加宽，
# 已超过 target 的行不收窄（宁多勿删，注释前的空白不动代码）。
ok $al.formatted.contains("say 22;  # two"), 'align-comments：短注释行被对齐加宽';

my $sw = $fmt.format("sub f(\$aaaaa, \$bbbbb, \$ccccc, \$ddddd, \$eeeee, \$fffff, \$ggggg, \$hhhhh, \$iiiii, \$jjjjj) \{ 1 \}\nf(1,2,3,4,5,6,7,8,9,10);\n");
# 实测（上游语义）：每参数一行，pad = 所在行基础缩进 + indent 步长（顶层 = 4）
ok $sw.formatted.contains("\n    \$aaaaa,"), 'signature-wrap：超长签名每参数一行';

my $sq = RakuPM::Fmt.new(:rules([ RakuPM::Fmt::Rule::SingleQuotes.new() ]));
my $sqr = $sq.format("my \$s = \"plain\";\n");
ok $sqr.formatted.contains("'plain'"), 'single-quotes：无插值串单引号化（显式启用时）';
ok $fmt.format("my \$s = \"plain\";\n").formatted.contains('"plain"'),
    'single-quotes：默认集里关着（"..." 保留）';

my $wide = RakuPM::Fmt.new(:width(30));
ok $wide.format("sub f(\$a, \$b, \$c, \$d, \$e, \$f, \$g) \{ 1 \}\nf(1,2,3,4,5,6,7);\n")
       .formatted.contains("\n    \$a,"), 'width=30：更窄行宽触发换行';

# ---- 指纹敏感性（fingerprint 是保真双检的第二道）----
sub fp(Str:D $t --> Str:D) {
    $fmt.fingerprint(RakuPM::Fmt::Source.new(:text($t), :name('fp')))
}
ok fp("our sub f() \{ 1 \}\nf();\n") ne fp("sub f() \{ 1 \}\nf();\n"),
    '指纹：our sub vs sub 不同（真语义差异）';
ok fp("my sub f() \{ 1 \}\nf();\n") eq fp("sub f() \{ 1 \}\nf();\n"),
    '指纹：my sub ≡ sub（裸 sub 默认 lexical，同 AST —— 冗余词不是差异）';
ok fp("my \$x = 1;\n") ne fp("our \$x = 1;\n"),
    '指纹：my vs our 变量作用域不同';
ok fp("say 'abc';\n") ne fp("say 'abd';\n"),
    '指纹：字面量内容不同';
ok fp("my \$x = 1;\nsay \$x;\n") ne fp("my \$x = 2;\nsay \$x;\n"),
    '指纹：字面量值不同';

# ---- 保真守卫：注入一条会改语义的假规则，必须被拒 ----
my class Evil does RakuPM::Fmt::Rule {
    method name(--> Str:D) { 'evil' }
    method description(--> Str:D) { '删除 our —— 改变作用域语义' }
    method edits(RakuPM::Fmt::Source:D $src, % --> Iterable:D) {
        my $at = $src.text.index('our ');
        return () unless $at.defined;
        gather { take self.edit($at, $at + 4, '', 'drop our') }
    }
}
my $evil = RakuPM::Fmt.new(:rules([ Evil.new ]));
throws-like { $evil.format("our sub f() \{ 1 \}\nf();\n") },
    RakuPM::Fmt::MeaningChanged,
    '守卫：改变语义的格式化抛 MeaningChanged、拒绝输出';

# ---- CLI 四种模式（子进程，走真实入口）----
my $raku := $*EXECUTABLE.Str;
my $bin  := $*PROGRAM.parent.parent.add('bin/raku-pm.raku').absolute.Str;
sub run-cli(*@args) {
    my $p = run($raku, '-Ilib', $bin, |@args, :out, :err);
    my $out = $p.out.slurp(:close);
    my $err = $p.err.slurp(:close);
    ($p.exitcode, $out, $err)
}

my $dir = $*TMPDIR.add("rakupm-fmt-{$*PID}");
sub remove-tree(IO::Path $d) {
    return unless $d.e;
    for $d.dir -> $e { $e.d ?? remove-tree($e) !! $e.unlink }
    $d.rmdir;
}
LEAVE remove-tree($dir) if $dir ~~ IO::Path && $dir.e;
$dir.add('lib').mkdir;
$dir.add('lib/A.rakumod').spurt("unit module A;\nmy \$x=1;\n");
$dir.add('lib/B.rakumod').spurt("unit module B;\nsub f(*\@) \{ \}\nf(1 ,2);\n");

my ($ec, $out, $err);
($ec, $out, $err) = run-cli('fmt', $dir.absolute.Str);
isnt $ec, 0, '目录不带旗标 → 非零退出（防整库刷屏）';
like $err ~ $out, / '--check' /, '提示用 --check 或 --write';

($ec, $out, $err) = run-cli('fmt', '--check', $dir.absolute.Str);
isnt $ec, 0, '--check 有会改动 → 退出 1（CI 门禁语义）';
ok $out.contains('会改动 2'), '报告 2 个文件会改动';

($ec, $out, $err) = run-cli('fmt', '--write', $dir.absolute.Str);
is $ec, 0, '--write 成功 → 退出 0';
ok $dir.add('lib/A.rakumod').slurp.contains('my $x = 1'),
    'A 就地落盘为格式化稿';
ok $dir.add('lib/B.rakumod').slurp.contains('f(1, 2)'),
    'B 就地落盘为格式化稿';

($ec, $out, $err) = run-cli('fmt', '--check', $dir.absolute.Str);
is $ec, 0, '格式化后再 --check → 退出 0';
ok $out.contains('已是格式化状态'), '报告已是格式化状态';

($ec, $out, $err) = run-cli('fmt', $dir.add('lib/A.rakumod').absolute.Str);
is $ec, 0, '单文件 stdout 模式 → 退出 0';
ok $out.contains('my $x = 1'), 'stdout 输出的是成稿';

# ---- 解析失败的文件：报错、不崩、非零 ----
$dir.add('lib/Bad.rakumod').spurt("unit module Bad;\nsub \{");
($ec, $out, $err) = run-cli('fmt', '--check', $dir.absolute.Str);
isnt $ec, 0, '坏文件 → 非零退出';
ok $err.contains('fmt') && $err.contains('Bad.rakumod'),
    '坏文件被点名报错（防假绿）';

done-testing;
