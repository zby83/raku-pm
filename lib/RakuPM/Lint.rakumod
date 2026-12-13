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
#                 精确匹配（Submethod 是独立类，天然排除）。
#   prefer-bind   `my $x = …` 声明后从未被改写 → 建议 `my $x := …`。改写包括：
#                 赋值/复合赋值、++/--、方法调用接收者（沿链取基变量）。只查标量
#                 my；动态 $*、state/has、显式 is rw、已是 := 的不查。hint 级，
#                 消息里要求人工确认无 rw 传参。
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
            my $mid = ($lo + $hi + 1) div 2;
            if @!line-starts[$mid] <= $pos { $lo = $mid } else { $hi = $mid - 1 }
        }
        $lo
    }

    method col-of(Int:D $pos --> Int:D) {
        $pos - @!line-starts[self.line-of($pos)] + 1
    }

    # 节点原文（按 origin 切片）；无 origin 返回空串。
    method text-of($node --> Str:D) {
        with $node.origin { $!text.substr(.from, .to - .from) } else { '' }
    }
}

my sub mk-finding(Str:D $rule, Src:D $src, $node, Str:D $msg --> Hash) {
    my $from = $node.defined && $node.origin ?? $node.origin.from !! 0;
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
                        my $exported = so $n.traits.first({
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
                        my $exported = so $n.traits.first({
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
        my $mod = try { $u.module-name.canonicalize } // next;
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
            @f.push: mk-finding('missing-type', $src, $p,
                "公开方法 {$name} 的参数 {$target.name} 缺类型约束");
        }
    }
    @f.List
}

# ---------------------------------------------------------------------------
# 规则三：prefer-bind —— 声明后从不重绑定的 my 标量，建议 := 不可变绑定。
# 「改写」的判定按词法名（同名遮蔽按最保守合并）：赋值/复合赋值、++/--、
# 方法调用接收者（沿 ApplyPostfix 链取基变量 —— 任何方法都可能改写容器）。
# ---------------------------------------------------------------------------
my sub rule-prefer-bind(Src:D $src --> List) {
    my %written;
    for $src.nodes -> $n {
        if $n.^name eq 'RakuAST::ApplyInfix' {
            my $i = $n.infix;
            if $i.^name eq any(<RakuAST::Assignment RakuAST::MetaInfix::Assign>) {
                my $l = $n.left;
                %written{$l.name} = True if $l.^name eq 'RakuAST::Var::Lexical';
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
        @f.push: mk-finding('prefer-bind', $src, $d,
            "`{$name}` 声明后从未重绑定，可考虑不可变绑定 `my {$name} := …`"
            ~ "（hint：请人工确认没有 rw 传参依赖它）");
    }
    @f.List
}

# ---------------------------------------------------------------------------
# 文件发现：lib/ bin/ t/ tools/ xt/ 递归 + 根目录散落源码。
# 模块扩展名一律取 RakuPM::Distribution.module-extensions（唯一口径，
# 别再内联一份 —— ghost-provides.t 的静态守卫盯着呢）；测试/脚本扩展名是
# 另一回事，单独列。
# ---------------------------------------------------------------------------
my sub discover(IO::Path:D $dir --> List) {
    my @exts = (|RakuPM::Distribution.module-extensions, |<.raku .rakutest .t>);
    my @out;
    my sub want(IO::Path:D $e --> Bool) {
        so @exts.first({ $e.basename.ends-with($_) })
    }
    my sub walk(IO::Path:D $d) {
        for $d.dir -> $e {
            next if $e.basename.starts-with('.');    # .git / .precomp / 隐藏项
            if $e.d { walk($e) }
            elsif $e.f && want($e) { @out.push: $e }
        }
    }
    for <lib bin t tools xt> -> $name {
        my $d = $dir.add($name);
        walk($d) if $d.d;
    }
    for $dir.dir -> $e {                            # 根目录散落的源码
        next unless $e.f && !$e.basename.starts-with('.');
        @out.push: $e if want($e);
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
        my $msg = $err.defined ?? $err.message.lines[0] !! '未知解析错误';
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
    my $data = try { from-json($path.slurp) };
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
        my $k = finding-key($f<rule>.Str, $f<file>.Str, $f<msg>.Str);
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
            my $k = finding-key($f<rule>.Str, $f<file>.Str, $f<msg>.Str);
            if (%left{$k} // 0) > 0 { %left{$k}--; $exempt++; next }
        }
        @new.push: $f;
    }
    %( new => @new.List, exempt => $exempt )
}

# ---------------------------------------------------------------------------
# 主入口：发现文件 → 波次并行起子进程（每文件一个干净进程）→ 汇总报告。
# 返回 %(ok, findings, files, baselined, baseline-written)；$:quiet 供测试静默。
#   :baseline        对照基线只报新增（文件不存在会 die 并提示怎么生成）
#   :write-baseline  把当前建议写入基线文件；ok 只看有无 parse-error
# ---------------------------------------------------------------------------
method lint(IO::Path $root, Bool :$quiet = False, Int :$jobs = 8,
            Bool :$baseline = False, Bool :$write-baseline = False --> Hash) {
    my $dir = ($root // '.').IO.absolute.IO;
    die "目录不存在：{$dir}" unless $dir.e && $dir.d;
    $jobs = 8 unless $jobs > 0;          # 防御：batch(0) 会崩（调用方传错时兜底）

    my @files = discover($dir);
    my @pre = $SOURCE-DIR.add('RakuPM/Lint.rakumod').e ?? ('-I' ~ $SOURCE-DIR.Str) !! ();
    my $exec = $*EXECUTABLE.Str;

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
                my $detail = $err.lines.first(*.chars)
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
    elsif $baseline {
        die "基线文件不存在：{$bl-path}\n"
          ~ "  先跑 `raku-pm lint --write-baseline` 记录现状。"
          unless $bl-path.f;
        my %counts = load-baseline($bl-path);
        my %split = split-baseline(@findings, %counts);
        @findings = %split<new>.List;
        $exempt = %split<exempt>;
    }

    unless $quiet {
        # 注意：插值里别用连字符变量名（{$bl-note} 会被解析成 $bl - note）
        my $bl_note = $baseline ?? "；基线豁免 {$exempt} 条" !! '';
        say "==> 源码 lint：{$dir}（扫描 {@files.elems} 个文件、成功解析 {$parsed} 个{$bl_note}）";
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
            my $summary = %by.keys.sort.map({ "{$_}={%by{$_}.elems}" }).join(' ');
            my $label = $baseline ?? "发现 {@findings.elems} 个新问题"
                                  !! "发现 {@findings.elems} 个问题";
            say "  {$label}（{$summary}）。";
            say $baseline
                ?? "  （基线内已豁免；parse-error 永不豁免，新增建议需处理）"
                !! "  （parse-error 是硬错误；其余为建议，按需处理）";
        }
    }

    # ok 语义：写入模式只看硬错误（建议已入基线）；其余模式 = 过滤后无剩余
    my Bool $ok = $write-baseline
        ?? !@findings.first({ .<rule> eq 'parse-error' })
        !! @findings == 0;
    %( :$ok, findings => @findings, files => @files.elems,
       baselined => $exempt, baseline-written => $written )
}
