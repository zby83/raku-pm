# RakuPM::Lint —— 源码级静态检查（`raku-pm lint` 的实现）
#
# 【为什么现在能做】Rakudo 2026.09 起 RakuAST 是默认解析器。用 nqp 的
#   getcomp('Raku').compile(:target<ast>, :compunit_ok(1))
# 可以在【不 EVAL 顶层代码】的前提下拿到 RakuAST::CompUnit 对象树 —— 这是
# rakufmt（ugexe/Raku-rakufmt）同款解析入口，本项目在 6.d 运行时实测可用。
#
# 【与 raku -c 同语义】解析会执行 BEGIN/CHECK 期代码（Raku 语言特性，任何编译
# 路径都绕不开），且 `use` 语句会真实加载模块 —— 因此【不要对不可信代码跑
# lint】（和 raku -c 同一信任边界）。
#
# 【架构：每文件一个子进程（关键设计，别改回进程内循环）】
# 编译会把声明安装进 GLOBAL、`use` 会走仓库链加载 —— 同一进程连续编译多个
# 互相 `use` 的文件会撞「Merging GLOBAL symbols failed / Redeclaration」
# （Duckula 实测：进程内循环 109 个文件只成功 18 个；且重复编译把自检拖到
# 300s 超时）。移植 rakufmt 的 forget-packages 也救不了 —— `use` 加载路径与
# parse 安装状态互不相认。结论：**一个文件一个干净进程**（等价于逐个 `raku -c`，
# Phase 0 实测 Duckula 全库 109/109 解析通过），父进程按波次（每波 8 个）并行
# 调度，子进程只回传 JSON findings。
#
# 【三条规则（MVP）】
#   unused-use    未使用的 use —— 只查本发行版 lib/ 提供的本地模块（外部模块
#                 无法静态拿到导出表，一律跳过）。判定用子串匹配：注释/字符串
#                 里的同名文本会算成「用了」→ 只会漏报、不会误报。
#                 子进程里若候选模块已被本文件 `use` 加载，重复解析会撞声明 ——
#                 try 吞掉后返回空候选 → 跳过该模块；而「被 use 的模块」本来就
#                 不该报，失败方向恰好正确（宁漏勿误）。
#   missing-type  公开方法的参数缺类型约束。私有方法（.private 访问器）、隐式
#                 invocant、slurpy（*@args / *%opts）不查；按 RakuAST::Method
#                 精确匹配（Submethod 是独立类，天然排除）。sigil 形参（@ % &）
#                 也不查 —— sigil 本身即类型约束，且实测前置注解会变成元素类型
#                 （Positional @a 拒 Array/Callable &c 拒 Block），没有安全注解。
#   prefer-bind   `my $x = …` 声明后从未被改写 → 建议 `my $x := …`。改写包括：
#                 赋值/复合赋值、`.=`（ApplyDottyInfix/CallAssign）、++/--、
#                 方法调用接收者（沿 ApplyPostfix 链取基变量）。只查标量
#                 my；动态 $*、state/has、显式 is rw、已是 := 的不查。原生类型
#                 （my int/num/str）也不查 —— 它们禁止 :=（编译错）。初始化器
#                 直接读标量容器/元素的（$y / %h<k> / @a[0] / 列表）也不报 ——
#                 `=` 是快照、`:=` 是活别名，源稳定性证明不了（漏报安全）。
#                 hint 级，消息里要求人工确认无 rw 传参。
#   bind-then-write  `my $x := …` 之后又写 $x（值绑定）→ 必现
#                 “Cannot modify an immutable …”。容器别名（:= $y / $!attr）
#                 写穿合法不报。建议级（硬门禁由套件兜底）。
#
# 【防假绿纪律（NamedArgCheck 的教训：检查器假绿比没有检查更糟）】
# 每条规则在 t/lint.t 里都有阴性对照 —— 该沉默的必须沉默；检测不确定时一律
# 「不报」（漏报安全，误报伤信任）。
#
# 【已知局限】登记在这里，不假装完备：
#   · unused-use 只查本地模块；导出符号用子串匹配（宁漏勿误）；
#   · prefer-bind 按词法名匹配（同名遮蔽按最保守合并），且不分析 rw 传参；
#   · 不做类型推导、不做跨文件数据流（那是 strict-types 方向，不混进来）；
#   · 子进程模型 = 每文件一次 raku 启动，大库靠波次并行摊薄（实测量级：
#     Duckula 109 文件 / 8 并发 ≈ 十几秒）。
# （unit class 而非 unit module：对外入口是 method，与 Author/Distribution 同一
# 惯例 —— 模块里的裸 method 是 has 作用域，没法当类方法调。）
unit class RakuPM::Lint;

use nqp;
use JSON::Fast;
use experimental :rakuast;
use RakuPM::Distribution;

# 本模块源码所在 lib/ 目录（开发模式下给子进程 -I 用；安装模式子进程直接从
# 仓库链 use，不需要 -I —— 以 RakuPM/Lint.rakumod 是否在该目录存在为准）。
my $SOURCE-DIR = $?FILE.IO.parent.parent;

# 子进程驱动：编译单个文件 + 跑三规则 + 一行 JSON 回传。
# 编译期告警走 $*ERR（compile-quietly 里静音），stdout 只留 JSON。
# $*PROGRAM 必须绑成被查文件：很多文件用 `use lib $*PROGRAM.parent...` 找本地
# 模块，-e 模式下 $*PROGRAM 默认是 '-e'，不绑就全解析失败（raku-pm 自检实测
# 3 个 tools/ 文件因此报 Could not find NamedArgCheck）。
my constant CHILD-DRIVER = q:to/DRIVER/;
use RakuPM::Lint;
use JSON::Fast;
my $file = @*ARGS[0].IO;
my $*PROGRAM = $file;
my $findings = RakuPM::Lint.lint-one($file, :root(@*ARGS[1].IO));
say to-json($findings);
DRIVER

# ---------------------------------------------------------------------------
# 解析驱动：字符串 → RakuAST::CompUnit（rakufmt 同款入口）。
# 顶层代码不执行；BEGIN/CHECK 会执行（与 raku -c 同语义）。
# ---------------------------------------------------------------------------
sub compile-quietly(Str:D $text) {
    my $null = open($*SPEC.devnull, :w);
    LEAVE $null.close;
    my $*ERR = $null;
    temp $PROCESS::ERR = $null;
    nqp::getcomp('Raku').compile(
        $text,
        :target<ast>,
        :compunit_ok(1),
        :grammar(nqp::gethllsym('Raku', 'Grammar')),
        :actions(nqp::gethllsym('Raku', 'Actions')),
    )
}

# ---------------------------------------------------------------------------
# Src：一个文件的解析结果 + 规则需要的定位辅助（行号/列号/原文片段）。
# ---------------------------------------------------------------------------
my class Src {
    has Str:D $.text is required;
    has Str:D $.file is required;       # 相对发行版根的展示路径（正斜杠）
    has RakuAST::CompUnit $.ast is required;
    has Int @!line-starts;
    has List $!nodes;

    submethod TWEAK(--> Nil) {
        @!line-starts = 0, |$!text.indices("\n").map(* + 1);
        my @n;
        my sub walk($node) {
            @n.push: $node;
            $node.visit-children(&walk) if $node.^can('visit-children');
        }
        walk($!ast);
        $!nodes = @n.List;
    }

    # 前序（父先于子）的全部节点，每个一次。
    # 【Raku 坑（本项目实测，验证必须用计数器）】nodes() 声明 --> List 时方法返回
    # 会被 itemize：`for $src.nodes` 把整个 List 当一个元素迭代，而 .elems/.grep
    # 等方法链完全正常；`print $x` 又会把 List 展开，肉眼验证会得到「正常迭代」
    # 的假象。所以这里统一返回 .Seq（实测计数正确），消费侧也别把 Seq 存标量再
    # for（同样被 itemize）。grep 链（返回 Seq 直接进 for）实测正常。
    method nodes(--> Seq) { $!nodes.Seq }

    method line-of(Int:D $pos --> Int:D) {
        my ($lo, $hi) = 0, @!line-starts.end;
        while $lo < $hi {
            my $mid := ($lo + $hi + 1) div 2;
            if @!line-starts[$mid] <= $pos { $lo = $mid } else { $hi = $mid - 1 }
        }
        $lo
    }

    method col-of(Int:D $pos --> Int:D) {
        $pos - @!line-starts[self.line-of($pos)] + 1
    }

    # 节点原文（按 origin 切片）；无 origin 返回空串。
    method text-of(RakuAST::Node $node --> Str:D) {
        with $node.origin { $!text.substr(.from, .to - .from) } else { '' }
    }
}

my sub mk-finding(Str:D $rule, Src:D $src, $node, Str:D $msg --> Hash) {
    my $from := $node.defined && $node.origin ?? $node.origin.from !! 0;
    %(
        rule => $rule,
        file => $src.file,
        line => $src.line-of($from) + 1,     # line-of 是 0 基索引，展示要 1 基
        col  => $src.col-of($from),
        msg  => $msg,
    )
}

my sub flat-nodes($ast --> List) {
    my @n;
    my sub walk($node) {
        @n.push: $node;
        $node.visit-children(&walk) if $node.^can('visit-children');
    }
    walk($ast);
    @n.List
}

# ---------------------------------------------------------------------------
# 规则一：unused-use —— 未使用的本地 use。
#
# 候选引用名 = 模块全名 + 声明的包/类型名（全名与末段）+ `is export` 的
# 例程/our 变量名 + 运算符记号（infix:<∈> → ∈）。全部在「挖掉 use 原文」后
# 的全文里做子串匹配；一个都没出现才报。子串匹配天然宁漏勿误。
# 外部模块（不在 lib/ provides 里）与 pragma（v6 / lib / MONKEY-*）一律跳过。
# ---------------------------------------------------------------------------
my sub export-candidates(Str:D $mod, IO::Path:D $dir, %provides, %cache --> List) {
    return %cache{$mod}.List if %cache{$mod}:exists;
    my @cands = $mod;
    with %provides{$mod} -> $rel {
        my $file = $dir.add($rel);
        if $file.f {
            my $text = try { $file.slurp };
            my $ast;
            if $text.defined {
                $ast = try { compile-quietly($text) };
            }
            # 候选模块若已被本文件 `use` 加载，这里重复解析会撞声明 —— try 吞掉
            # 后 $ast 无定义 → 候选只剩模块名；被 use 的模块本来就该算「用了」，
            # 失败方向正确（宁漏勿误）。
            if $ast.defined {
                for flat-nodes($ast) -> $n {
                    if $n.^name eq any(<RakuAST::Module RakuAST::Class
                                        RakuAST::Role RakuAST::Grammar
                                        RakuAST::Package>) {
                        my $name = try { $n.name.canonicalize } // next;
                        @cands.push: $name, $name.split('::').tail;
                    }
                    elsif $n.^name eq any(<RakuAST::Sub RakuAST::Method>) {
                        my $exported := so $n.traits.first({
                            (try { $_.name.canonicalize }) eq 'export'
                        });
                        next unless $exported;
                        my $name = try { $n.name.canonicalize } // next;
                        # 运算符子名形如 infix:<∈>：记号本身才是使用处的写法
                        @cands.push: ~$0 if $name ~~ / '<' (.+) '>' /;
                        @cands.push: $name;
                    }
                    elsif $n.^name eq 'RakuAST::VarDeclaration::Simple'
                       && ($n.scope // '') eq 'our' {
                        my $exported := so $n.traits.first({
                            (try { $_.name.canonicalize }) eq 'export'
                        });
                        @cands.push: ($n.name // next) if $exported;
                    }
                }
            }
        }
    }
    %cache{$mod} = @cands.unique.List;
    %cache{$mod}.List
}

my sub rule-unused-use(Src:D $src, %provides, %cache, IO::Path:D $dir --> List) {
    my @uses = $src.nodes.grep({ $_ ~~ RakuAST::Statement::Use });
    return () unless @uses;

    # 使用侧文本：全文挖掉每条 use 语句的原文（use 行自带模块名，必须排除，
    # 否则永远「算用了」）。
    my $scan = $src.text;
    my @spans = @uses.map({ .origin }).grep(*.defined)
                     .map({ (.from, .to) }).sort({ $^a[0] <=> $^b[0] });
    for @spans.reverse -> ($from, $to) {
        $scan = $scan.substr(0, $from) ~ ' ' x ($to - $from) ~ $scan.substr($to);
    }

    my @f;
    for @uses -> $u {
        my $mod := try { $u.module-name.canonicalize } // next;
        next unless %provides{$mod};            # 外部模块/pragma：跳过（宁漏勿误）
        my @cands = export-candidates($mod, $dir, %provides, %cache);
        next unless @cands.elems;
        unless @cands.first({ $scan.contains($_) }) {
            @f.push: mk-finding('unused-use', $src, $u,
                "未使用的 use: {$mod}（本地模块；挖掉 use 行后的全文里未见其类型名或导出符号）");
        }
    }
    @f.List
}

# ---------------------------------------------------------------------------
# 规则二：missing-type —— 公开方法参数缺类型约束。
# ---------------------------------------------------------------------------
my sub rule-missing-type(Src:D $src --> List) {
    my @f;
    for $src.nodes.grep({ $_.^name eq 'RakuAST::Method' }) -> $m {
        next if $m.private;                        # 私有方法 !x 不查（只约束公开 API）
        my $name = try { $m.name.canonicalize } // '';
        my $sig = $m.signature;
        next unless $sig;
        for $sig.parameters.grep(*.origin) -> $p {   # 无 origin = 隐式 invocant
            my $target = $p.target;
            next unless $target.defined;
            next if $target.type.defined;            # 有类型约束
            next if $src.text-of($p) ~~ /^ \h* \*/;  # slurpy *@args / *%opts 不查
            # sigil 即类型约束（@=Positional 语义 / %=Associative / &=Callable）。
            # 实测前置类型注解会变成【元素类型】：`Positional @a` → 期望
            # Positional[Positional]，连 Array/List/Range 调用方都拒；`Callable &c`
            # 连 Block 都拒（bare `&c` 反而收）。= 没有不破坏调用方的注解可加，
            # 报了也只能写假类型 → 只查标量 $（真缺约束的）。
            next if $target.name.starts-with(any <@ % &>);
            @f.push: mk-finding('missing-type', $src, $p,
                "公开方法 {$name} 的参数 {$target.name} 缺类型约束");
        }
    }
    @f.List
}

# ---------------------------------------------------------------------------
# 初始化器是否「直接读标量容器/元素」：`=` 快照当前值、`:=` 是对源的活别名。
# prefer-bind 用它跳过（源稳定性证明不了）；bind-then-write 用它区分
# 「容器别名写穿合法」与「值绑定写入必炸」。
#   $y / $*dyn / $!attr      → 标量/动态/属性：快照 vs 别名 ✗
#   %h<k> / @a[0]（元素访问）→ 同上 ✗（ApplyPostfix + Postcircumfix）
#   my $x = $a, $b（列表）   → 绑定语义与赋值不同 ✗
# 例外：@/% 变量本体（=与 := 持同一对象，无快照差异）、字面量、调用与
# 运算结果（新值）—— 属于值绑定。
my sub init-aliases(RakuAST::Node:D $expr --> Bool) {
    if $expr.^name.starts-with('RakuAST::Var::') && $expr.can('name') &&
       $expr.name.starts-with('$') {
        True
    }
    elsif $expr.^name eq 'RakuAST::ApplyPostfix' {
        # 保守：postfix 查不出类型也按别名处理（漏报安全）
        my $post = try { $expr.postfix };
        !$post.defined || $post.^name.starts-with('RakuAST::Postcircumfix')
    }
    elsif $expr.^name eq 'RakuAST::ApplyListInfix' { True }
    else { False }
}

# 「改写」检测（prefer-bind / bind-then-write 共用）：赋值/复合赋值、
# `.=`（ApplyDottyInfix + DottyInfix::CallAssign —— 漏了它曾把 CliSpec 里
# 被 .= 改写的 $script 误建议成 :=，运行时 “Cannot modify an immutable
# Str” 实测）、++/--、方法调用接收者（沿 ApplyPostfix 链取基变量 ——
# 任何方法都可能改写容器）。
my sub write-set(Src:D $src --> Hash) {
    my %written;
    for $src.nodes -> $n {
        if $n.^name eq 'RakuAST::ApplyInfix' {
            my $i := $n.infix;
            if $i.^name eq any(<RakuAST::Assignment RakuAST::MetaInfix::Assign>) {
                my $l = $n.left;
                %written{$l.name} = True if $l.^name eq 'RakuAST::Var::Lexical';
            }
        }
        elsif $n.^name eq 'RakuAST::ApplyDottyInfix' {
            # $x .= method(...)：左值没有 .operand 访问器，取第一个子节点，
            # 再沿 ApplyPostfix 链下钻到基变量。
            if $n.infix.^name eq 'RakuAST::DottyInfix::CallAssign' {
                my $base;
                $n.visit-children(-> $c { $base //= $c });
                $base = $base.operand while $base.defined
                     && $base.^name eq 'RakuAST::ApplyPostfix' && $base.can('operand');
                %written{$base.name} = True
                    if $base.defined && $base.^name eq 'RakuAST::Var::Lexical';
            }
        }
        elsif $n.^name eq 'RakuAST::ApplyPostfix' {
            my $p = $n.postfix;
            if $p.^name eq 'RakuAST::Call::Method' {
                my $base = $n.operand;
                $base = $base.operand while $base.^name eq 'RakuAST::ApplyPostfix';
                %written{$base.name} = True if $base.^name eq 'RakuAST::Var::Lexical';
            }
            elsif $p.^name eq 'RakuAST::Postfix' {
                my $op = try { $p.operator };
                if $op.defined && $op eq '++' | '--' {
                    my $o = $n.operand;
                    %written{$o.name} = True if $o.^name eq 'RakuAST::Var::Lexical';
                }
            }
        }
        elsif $n.^name eq 'RakuAST::ApplyPrefix' {
            my $p = try { $n.prefix };
            my $op = $p.defined ?? (try { $p.operator }) !! Nil;
            if $op.defined && $op eq '++' | '--' {
                my $o = $n.operand;
                %written{$o.name} = True if $o.^name eq 'RakuAST::Var::Lexical';
            }
        }
    }
    %written
}

# 规则三：prefer-bind —— 声明后从不重绑定的 my 标量，建议 := 不可变绑定。
# 只查标量 my；动态 $*、state/has、显式 is rw、已是 :=、原生类型（禁止 :=）、
# 初始化器读容器（见 init-aliases）的都不报。hint 级，消息里要求人工确认
# 没有 rw 传参依赖。
# ---------------------------------------------------------------------------
my sub rule-prefer-bind(Src:D $src --> List) {
    my %written = write-set($src);

    my @f;
    for $src.nodes.grep({ $_.^name eq 'RakuAST::VarDeclaration::Simple' }) -> $d {
        next unless ($d.scope // '') eq 'my';
        my $name = $d.name // next;
        next unless $name.starts-with('$');       # 只查标量（@/% 的 := 语义差异大）
        next if $name.starts-with('$*');          # 动态变量不碰
        next if %written{$name};                  # 改写过 → 不建议
        my $init = $d.initializer // next;
        next unless $init.^name eq 'RakuAST::Initializer::Assign';   # 已是 := 的跳过
        next if $src.text-of($d).contains('is rw');  # 显式 rw 声明跳过（原文判定）
        # 原生类型（my int/num/str/…）禁止 := —— 「Cannot bind to natively
        # typed variable」是编译错（MD5.rakumod 实测踩过 3 处），只能 =。
        next if $src.text-of($d) ~~ /^ \h* 'my' \h+ (int|uint|num|str|long|ulong) \h/;
        next if init-aliases($init.expression);   # 快照 vs 别名，见上
        @f.push: mk-finding('prefer-bind', $src, $d,
            "`{$name}` 声明后从未重绑定，可考虑不可变绑定 `my {$name} := …`"
            ~ "（hint：请人工确认没有 rw 传参依赖它）");
    }
    @f.List
}

# ---------------------------------------------------------------------------
# 规则四：bind-then-write —— `my $x := …` 之后又写 $x：值绑定不可变，
# 运行时必现 “Cannot modify an immutable …”（建议级报出，硬门禁由套件兜底）。
# 只查值绑定（init-aliases 为假）；容器别名（my $x := $y / $!attr）写穿
# 合法，不报。这条规则同时是批量 := 降噪的「回执审计」：转换脚本若把被
# 改写的声明转成了 :=，这里会全部点名。
# ---------------------------------------------------------------------------
my sub rule-bind-then-write(Src:D $src --> List) {
    my %written = write-set($src);
    my @f;
    for $src.nodes.grep({ $_.^name eq 'RakuAST::VarDeclaration::Simple' }) -> $d {
        my $init = $d.initializer // next;
        next unless $init.^name eq 'RakuAST::Initializer::Bind';
        my $name = $d.name // next;
        next unless $name.starts-with('$');
        next if init-aliases($init.expression);       # 容器别名：写穿合法
        next unless %written{$name};
        @f.push: mk-finding('bind-then-write', $src, $d,
            "`{$name}` 用 := 不可变绑定后又被改写 —— 运行时必现 "
            ~ "“Cannot modify an immutable …”（改回 = 或去掉改写）");
    }
    @f.List
}

# ---------------------------------------------------------------------------
# 文件发现：委托 RakuPM::SourceFiles（lint / fmt 共用唯一口径，行为与
# 原内联版完全一致；ghost-provides.t 的静态守卫盯着扩展名同源）。
# ---------------------------------------------------------------------------

use RakuPM::SourceFiles;

my sub discover(IO::Path:D $dir --> List) {
    RakuPM::SourceFiles.discover($dir)
}

# ---------------------------------------------------------------------------
# git 暂存区（--staged 模式，预提交钩子用）。需要 git 在 PATH；
# core.quotepath=false：否则中文文件名会被 git 转义成 "\346..." 引号路径，
# 按路径找文件会扑空（静默漏查 = 假绿，必须关掉）。
# ---------------------------------------------------------------------------
my sub git-toplevel(IO::Path:D $dir --> IO::Path) {
    my $p = try { run('git', '-C', $dir.Str, 'rev-parse', '--show-toplevel',
                      :out, :err) };
    die "git 不可用或 {$dir} 不在 git 仓库里（--staged 需要 git）"
      unless $p.defined && $p ~~ Proc;
    my $top = $p.out.slurp(:close).trim;
    die "git rev-parse --show-toplevel 失败：{$p.err.slurp(:close).lines.head // '未知错误'}"
      unless $p.exitcode == 0 && $top.chars;
    $top.IO
}

my sub staged-files(IO::Path:D $dir --> List) {
    my $p = try { run('git', '-C', $dir.Str, '-c', 'core.quotepath=false',
                      'diff', '--cached', '--name-only', :out, :err) };
    die "git 不可用（--staged 需要 git）" unless $p.defined && $p ~~ Proc;
    die "git diff --cached 失败：{$p.err.slurp(:close).lines.head // '未知错误'}"
      unless $p.exitcode == 0;
    my @out;
    for $p.out.slurp(:close).lines -> $rel {
        next unless $rel.chars;
        my $f = $dir.add($rel);
        @out.push: $f if $f.f && RakuPM::SourceFiles.source-file($f);   # 已删除的暂存项 .f=False 自动跳过
    }
    @out.sort(*.absolute.Str).List
}

my sub rel-path(IO::Path:D $io, IO::Path:D $dir --> Str) {
    my $r = try { $io.relative($dir.absolute) };
    ($r.defined ?? $r !! $io.basename).subst('\\', '/', :g)
}

my sub local-provides(IO::Path:D $dir --> Hash) {
    my $lib = $dir.add('lib');
    $lib.d
        ?? RakuPM::Distribution.provides-with-paths(
               $dir, RakuPM::Distribution.scan-provides($dir))
        !! %()          # 无 lib/ 也要返回 Hash（返回 () 会撞 --> Hash 类型约束）
}

# ---------------------------------------------------------------------------
# 单文件入口（子进程里跑）：注册目标项目 lib/ → 编译这一个文件 → 跑三规则。
# 返回 findings 数组（不打印 —— stdout 留给 JSON）。
# ---------------------------------------------------------------------------
method lint-one(IO::Path $file, IO::Path :$root! --> List) {
    my $lib = $root.add('lib');
    if $lib.d {
        CompUnit::RepositoryRegistry.use-repository(
            CompUnit::Repository::FileSystem.new(:prefix($lib.absolute.Str)));
    }
    my %provides = local-provides($root);

    my $text = try { $file.slurp };
    unless $text.defined {
        # 【Raku 坑】`[ %(a => 1, …) ]` 里的 %() 处于列表上下文，会摊开成 Pair
        # 列表（elems=5 的 Pair，不是 1 个 Hash）—— 必须用 push（item 上下文）
        # 或 item() 显式装箱。实测踩过：to-json 后变成 5 个单键对象。
        my @f;
        @f.push: %( rule => 'parse-error', file => rel-path($file, $root),
                   line => 1, col => 1,
                   msg => "读取失败：{($! // 'unknown').message.lines[0]}" );
        return @f.List;
    }
    my $ast = try { compile-quietly($text) };
    my $err = $!;
    unless $ast.defined {
        my $msg := $err.defined ?? $err.message.lines[0] !! '未知解析错误';
        my @f;
        @f.push: %( rule => 'parse-error', file => rel-path($file, $root),
                   line => 1, col => 1, msg => "无法解析：{$msg}" );
        return @f.List;
    }
    my $src = Src.new(:$text, :$ast, :file(rel-path($file, $root)));
    my %cache;
    my @f;
    @f.push: |rule-unused-use($src, %provides, %cache, $root);
    @f.push: |rule-missing-type($src);
    @f.push: |rule-prefer-bind($src);
    @f.push: |rule-bind-then-write($src);
    @f.List
}

# ---------------------------------------------------------------------------
# baseline（ratchet 门禁）：把「存量问题」记进 lint-baseline.json，之后只报/只拦
# 新增。收紧路径：修债务 → 重录基线（越来越小）→ 基线清零后即全量阻断；
# 【删掉基线文件反而回到只拦 parse-error】（无基线 = 1.4.0 行为），别删。
# ---------------------------------------------------------------------------
my constant BASELINE-FILE = 'lint-baseline.json';

# 匹配键 = 规则 + 文件 + 消息 —— 刻意不含行号/列号：代码上方增删行会让全部行号
# 漂移，带行号的基线会把存量全部误判成「新增」（t/lint.t 有行号漂移阴性对照）。
# 三个参数分开传：`finding-key(%($e))` 这种 %() 实参在参数列表里是列表上下文，
# 会摊成 Pair 再炸开（本项目实证过的坑）。
my sub finding-key(Str:D $rule, Str:D $file, Str:D $msg --> Str:D) {
    "\x1E{$rule}\x1E{$file}\x1E{$msg}"
}

my sub load-baseline(IO::Path:D $path --> Hash) {
    my $data := try { from-json($path.slurp) };
    die "基线文件读不出或不是合法 JSON：{$path}\n"
      ~ "  （重新生成：raku-pm lint --write-baseline）"
      unless $data ~~ Associative;
    my %counts;
    for @($data<findings> // Empty) -> $e {
        next unless $e ~~ Associative && $e<rule>.defined;
        %counts{finding-key($e<rule>.Str, $e<file>.Str, $e<msg>.Str)}
            += ($e<count> // 1);
    }
    %counts
}

# 聚合当前发现 → 基线条目（同键计数）。parse-error 硬错误永不入基线。
my sub aggregate-baseline(@findings --> List) {
    my @entries; my %idx;
    for @findings -> $f {
        next if $f<rule> eq 'parse-error';
        my $k := finding-key($f<rule>.Str, $f<file>.Str, $f<msg>.Str);
        if %idx{$k}:exists {
            @entries[%idx{$k}]<count>++;
        }
        else {
            %idx{$k} = @entries.elems;
            @entries.push: %( rule => $f<rule>, file => $f<file>,
                             msg => $f<msg>, count => 1 );
        }
    }
    @entries.List
}

# 按基线过滤：基线内的消耗计数并豁免；parse-error 永不豁免。
my sub split-baseline(@findings, %counts --> Hash) {
    my %left = %counts;
    my @new; my Int $exempt = 0;
    for @findings -> $f {
        if $f<rule> ne 'parse-error' {
            my $k := finding-key($f<rule>.Str, $f<file>.Str, $f<msg>.Str);
            if (%left{$k} // 0) > 0 { %left{$k}--; $exempt++; next }
        }
        @new.push: $f;
    }
    %( new => @new.List, exempt => $exempt )
}

# ---------------------------------------------------------------------------
# 主入口。返回 %(ok, findings, files, baselined, baseline-written)；$:quiet 供测试静默。
#   :baseline        对照基线只报新增（文件不存在会 die 并提示怎么生成）
#   :write-baseline  把当前建议写入基线文件；ok 只看有无 parse-error
#   :staged          只查 git 暂存区源文件（预提交钩子用）：范围收敛到仓库根 +
#                    暂存文件，自动识别基线；门禁 ok 与 preflight --lint 同款
#                    （有基线拦新增，无基线只拦 parse-error）。不可与
#                    :write-baseline 同用（会把非暂存存量挤出基线）。
# ---------------------------------------------------------------------------
method lint(IO::Path $root, Bool :$quiet = False, Int :$jobs = 8,
            Bool :$baseline = False, Bool :$write-baseline = False,
            Bool :$staged = False --> Hash) {
    my $dir = ($root // '.').IO.absolute.IO;
    die "目录不存在：{$dir}" unless $dir.e && $dir.d;
    die "--staged 与 --write-baseline 不能同用：只按暂存文件写基线，\n"
      ~ "  会把其余存量从基线里丢掉（重录基线请去掉 --staged）。"
      if $staged && $write-baseline;
    $jobs = 8 unless $jobs > 0;          # 防御：batch(0) 会崩（调用方传错时兜底）

    # 局部副本：命名参数不可变（可选参数也不许 is rw），staged 模式要按仓库根
    # 的基线文件存在性把它打开。
    my Bool $use-baseline = $baseline;
    my @files;
    if $staged {
        # 仓库根决定基线与相对路径（在子目录里跑也一致）
        $dir = git-toplevel($dir);
        @files = staged-files($dir);
        $use-baseline = True if $dir.add(BASELINE-FILE).f;   # 自动识别基线
    }
    else {
        @files = discover($dir);
    }
    my @pre = $SOURCE-DIR.add('RakuPM/Lint.rakumod').e ?? ('-I' ~ $SOURCE-DIR.Str) !! ();
    my $exec := $*EXECUTABLE.Str;

    my @findings;
    my $parsed = 0;
    # 波次并行：一波 $jobs 个子进程，await 完再起下一波（避免一次性拉起几百个）
    for @files.batch($jobs) -> @wave {
        my @jobs = @wave.map(-> IO::Path $f {
            my $proc = Proc::Async.new($exec, |@pre, '-e', CHILD-DRIVER,
                                       $f.absolute.Str, $dir.absolute.Str);
            # 【坑】缓冲区必须用 Array 对象进 Pair：`%(:$str-scalar)` 存的是创建
            # 那一刻的字符串【值快照】，tap 闭包里 `$str ~= $c` 重新绑定变量后
            # 哈希里那份永远是空串 —— 实测表现「子进程明明 exitcode=0 却
            # out/err 全空」。Array 是对象，Pair 存引用，后续 push 可见。
            # 同理 $proc 必须一起存住，否则 map 闭包结束后被 GC 回收断管道。
            my @out; my @err;
            $proc.stdout.tap(-> $c { @out.push: $c });
            $proc.stderr.tap(-> $c { @err.push: $c });
            %( promise => $proc.start, out => @out, err => @err, :$f, :$proc )
        });
        for @jobs -> $j {
            await $j<promise>;
            my $rel = rel-path($j<f>, $dir);
            my $out = $j<out>.join;
            my $err = $j<err>.join;
            # 整段解析：to-json 默认输出多行美化 JSON，取「最后一行」会拿到 ']' 必挂
            my $got = $out.chars ?? (try { from-json($out) }) !! Nil;
            if $got ~~ Array {
                @findings.push: |$got;
                $parsed++ unless $got.first({ .<rule> eq 'parse-error' });
            }
            else {
                # 子进程崩溃 / 无输出 / JSON 非法：报出来，别静默吞（防假绿）
                my $detail := $err.lines.first(*.chars)
                          // ($out.chars ?? "子进程输出不是合法 JSON：{$out.substr(0, 120)}"
                                        !! '无输出');
                @findings.push: %( rule => 'parse-error', file => $rel,
                                   line => 1, col => 1,
                                   msg => "lint 子进程失败：{$detail}" );
            }
        }
    }

    @findings = @findings.sort({ $^a<file> cmp $^b<file> || $^a<line> <=> $^b<line>
                                 || $^a<col> <=> $^b<col> });

    # ---- baseline 三态：写入 / 对照 / 不管 ----
    my $bl-path = $dir.add(BASELINE-FILE);
    my Int $exempt = 0;
    my Int $written = 0;
    if $write-baseline {
        my @entries = aggregate-baseline(@findings);
        $bl-path.spurt(
            to-json(%( version => 1, generated-at => now.DateTime.Str,
                       findings => @entries ), :sorted-keys),
            :enc('utf8'));
        $written = @entries.elems;
    }
    elsif $use-baseline {
        die "基线文件不存在：{$bl-path}\n"
          ~ "  先跑 `raku-pm lint --write-baseline` 记录现状。"
          unless $bl-path.f;
        my %counts = load-baseline($bl-path);
        my %split = split-baseline(@findings, %counts);
        @findings = %split<new>.List;
        $exempt = %split<exempt>;
    }

    unless $quiet {
        # 命名参数不可变 → 全程读局部副本 $use-baseline；插值变量名必须与声明
        # 完全一致（当时把 $bl-note 写成 $bl_note 报「未声明」，与连字符无关）。
        my $bl_note := $use-baseline ?? "；基线豁免 {$exempt} 条" !! '';
        my $staged_note := $staged ?? '；范围=git 暂存区' !! '';
        say "==> 源码 lint：{$dir}（扫描 {@files.elems} 个文件、成功解析 {$parsed} 个{$staged_note}{$bl_note}）";
        for @findings -> $f {
            say "  [{$f<rule>}] {$f<file>}:{$f<line>}:{$f<col>} {$f<msg>}";
        }
        if $write-baseline {
            say "  已写入基线：{$bl-path.basename}（{$written} 条建议；"
              ~ "parse-error 硬错误不入基线）";
        }
        if @findings == 0 {
            say $write-baseline ?? "  ✓ 全部建议已入基线，无硬错误"
                                !! "  ✓ 未发现问题";
        }
        else {
            my %by = @findings.classify(*<rule>);
            my $summary := %by.keys.sort.map({ "{$_}={%by{$_}.elems}" }).join(' ');
            my $label := $use-baseline ?? "发现 {@findings.elems} 个新问题"
                                      !! "发现 {@findings.elems} 个问题";
            say "  {$label}（{$summary}）。";
            say $use-baseline
                ?? "  （基线内已豁免；parse-error 永不豁免，新增建议需处理）"
                !! "  （parse-error 是硬错误；其余为建议，按需处理）";
            # 暂存模式且无基线：门禁只拦硬 —— 必须说清楚，否则「报了却 exit 0」
            # 会让人以为门禁坏了（防误判的说明，不是装饰）。
            say "  （门禁：仅 parse-error 硬错误阻断；建议不阻断 —— "
              ~ "raku-pm lint --write-baseline 记基线后可拦新增）"
              if $staged && !$use-baseline;
        }
    }

    # ok 语义：
    #   write-baseline → 建议已入基线，只看硬错误；
    #   staged 无基线  → 门禁同款（preflight --lint）：只拦硬错误；
    #   其余           → 过滤后无剩余（plain lint 严格口径 / baseline 口径）。
    my Int $hard := @findings.grep({ .<rule> eq 'parse-error' }).elems;
    my Bool $ok := do {
        if $write-baseline          { $hard == 0 }
        elsif $staged && !$use-baseline { $hard == 0 }
        else                        { @findings == 0 }
    };
    %( :$ok, findings => @findings, files => @files.elems,
       baselined => $exempt, baseline-written => $written )
}
