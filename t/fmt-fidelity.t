use Test;
use lib 'lib';
use RakuPM::Fmt;
use RakuPM::Fmt::Source;

# round-trip 保真套件（fmt 的核心安全网）：
#   1. 真实语料（本项目 lib/ + tools/）逐文件过 fmt —— 子进程内执行保真双检
#      （DEPARSE 等值 + 语义指纹），任何文件被改出语义差异 → error → ok=False。
#   2. 合成夹具覆盖作用域词 / heredoc / 嵌入注释 / 范围紧凑等关键面。
# 语料选择本项目自己的源码：随仓库演进自动加压，不依赖外部仓库。

my $root = $*PROGRAM.parent.parent;      # 发行版根
my $fmt  = RakuPM::Fmt.new;

# ---- 1) 真实语料：lib/ + tools/ ----
my @corpus;
for <lib tools> -> $d {
    my $base = $root.add($d);
    next unless $base.d;
    my sub walk($x) {
        for $x.dir -> $e {
            if $e.d && !$e.basename.starts-with('.') { walk($e) }
            elsif $e.f && $e.basename.ends-with(any <.rakumod .raku .rakutest .t>) {
                @corpus.push: $e;
            }
        }
    }
    walk($base);
}
@corpus .= sort(*.absolute.Str);
ok @corpus.elems >= 40, "语料规模合理（{@corpus.elems} 个文件）";

my $r = $fmt.fmt(@corpus, :jobs(8));
ok $r<ok>, '语料全部通过保真双检（0 个 error）'
    or do {
        for $r<results>.grep({ .<error>.defined }) -> $e {
            diag($e<path>.basename ~ ":\n"
                 ~ $e<error>.lines.head(5).map({ '  ' ~ $_ }).join("\n"));
        }
    };
is $r<files>, @corpus.elems, '文件数对账';
ok $r<changed> >= 0, "会改动 {$r<changed>} 个（语料未预先格式化，非零属正常）";

# ---- 2) 合成夹具：关键语义面 ----
my $fix = $*TMPDIR.add("rakupm-fidelity-{$*PID}");
sub remove-tree(IO::Path $d) {
    return unless $d.e;
    for $d.dir -> $e { $e.d ?? remove-tree($e) !! $e.unlink }
    $d.rmdir;
}
LEAVE remove-tree($fix) if $fix ~~ IO::Path && $fix.e;
$fix.mkdir;

$fix.add('scope.rakumod').spurt(q:to/RAKU/);
unit module Scope;
our sub shared() { 1 }
my sub private() { 2 }
my $counter = 0;
state $once = 0;
RAKU

$fix.add('heredoc.rakumod').spurt(q:to/RAKU/);
unit module Heredoc;
my $body = q:to/E/;
line one
line two
E
say $body;
RAKU

$fix.add('comments.rakumod').spurt(q:to/RAKU/);
unit module Comments;
# own line comment
say 1; # trailing comment
my $x = (1); # `#`(...) embedded style is scanned too
RAKU

$fix.add('shapes.rakumod').spurt(q:to/RAKU/);
unit module Shapes;
my @a = 1..10;
my %h = a => 1, b => 2;
sub add($x, $y) { $x + $y }
say add(1 ,2);
RAKU

my @fix-files = $fix.dir.sort(*.absolute.Str);
my $rf = $fmt.fmt(@fix-files, :jobs(4));
ok $rf<ok>, '合成夹具全部通过保真双检'
    or do {
        for $rf<results>.grep({ .<error>.defined }) -> $e {
            diag "{$e<path>.basename}: {$e<error>.lines[0]}";
        }
    };

sub formatted(Str:D $name --> Str:D) {
    $rf<results>.first({ .<path>.basename eq $name }).<formatted>
}
ok formatted('scope.rakumod').contains('our sub shared'),
    'our sub 作用域词保留（指纹盯 scope）';
ok formatted('scope.rakumod').contains('my sub private'),
    'my sub 保留原文（规则不动声明）';
ok formatted('heredoc.rakumod').contains('line one'),
    'heredoc 正文逐字保留';
ok formatted('comments.rakumod').contains('# own line comment'),
    '行首注释保留';
ok formatted('comments.rakumod').contains('# trailing comment'),
    '行尾注释保留';
ok formatted('shapes.rakumod').contains('1..10'),
    '范围保持紧凑';
ok formatted('shapes.rakumod').contains('a => 1, b => 2'),
    'fat arrow 列表逗号间距合规';

done-testing;
