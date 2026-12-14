unit class RakuPM::Fmt;

# =============================================================================
# raku-pm fmt —— Raku 源码格式化（保守三条规则，纯空白级）。
#
# 引擎改造自 rakufmt（ugexe/Raku-rakufmt, Artistic-2.0）的 RakuFmt：
#   - 规则互不见编辑：每条规则在上一条产出的文本上重新解析（Source 自带
#     forget-packages，同进程反复解析不会撞包声明）
#   - 编辑去重叠（non-overlapping）+ 从后往前应用（apply）
#   - **保真双检**：每步格式化后重新解析，(1) DEPARSE 等值（rakufmt 原有）
#     (2) 语义指纹相等（本项目新增）。任一失败 → MeaningChanged，拒绝输出。
#     为什么加指纹：Deparse 会把 `my sub` 归一化成 `sub`（本项目 Phase 0
#     实测），恰好漏掉「作用域词丢失」；指纹带 scope/name/运算符文本/字面量
#     值/注释文本，专补这个盲区。
#   - 多文件与 lint 同构：每文件一个子进程、波次并行（lint 首版实测单进程
#     109 文件只有 18 个过 —— 跨文件包声明污染必须靠进程隔离）。
#
# 规则只收编了三条保守的（trailing-whitespace / infix-spacing /
# comma-spacing）；SingleQuotes/SignatureWrap/Indent/AlignComments 行为改动面
# 大，待 t/fmt-fidelity.t 扩容后再逐个引入（见 Fmt/Rules.rakumod 头注）。
# =============================================================================

use RakuPM::Fmt::Source;
use RakuPM::Fmt::Rules;
use RakuPM::SourceFiles;

# fmt 的入参形状：单个路径（文件/目录）或路径列表。Raku 签名不支持联合类型
# （实测 `Int|Str $x` / `(Int|Str) $x` 全部 Malformed parameter），用 subset 表达。
subset FmtTarget of Mu where { $_ ~~ IO::Path || $_ ~~ Positional }

# 一条规则对某个 Source 做出的编辑（Step 记录原始文本，供 --explain 类需求）。
class Step {
    has RakuPM::Fmt::Source:D $.source is required;
    has RakuPM::Fmt::Edit:D @.edits;
}

# 格式化结果：原文、成稿、按运行顺序的步骤。
class Result {
    has Str:D $.original is required;
    has Str:D $.formatted is required;
    has Step:D @.steps;
    method changed(--> Bool:D) { $!original ne $!formatted }
}

# 保真失败：规则会改变程序含义 —— 什么都不会写。
class MeaningChanged is Exception {
    has Str:D $.name is required;
    has RakuPM::Fmt::Rule:D $.rule is required;
    has Str:D $.why is required;
    method message(--> Str:D) {
        "fmt: 规则 '{$!rule.name}' 会让 {$!name} 的语义变化（{$!why}），拒绝输出"
    }
}

# 要跑的规则，按运行顺序；默认 = 内置里 default 的那些（6 条；single-quotes
# 默认关）。:indent/:width 供 signature-wrap/indent/align-comments 消费。
has RakuPM::Fmt::Rule:D @.rules
    = RakuPM::Fmt::Rules::builtin-rules().grep(*.default);
has Int $.indent = 4;
has Int $.width  = 80;

# ---------------------------------------------------------------------------
# 格式化一段文本。解析失败 die；保真失败 throw MeaningChanged。
# ---------------------------------------------------------------------------
method format(Str:D $text, Str:D :$name = '<input>' --> Result:D) {
    my $src = RakuPM::Fmt::Source.new(:$text, :$name);
    my $meaning := $src.ast.DEPARSE;
    my $fingerprint := self.fingerprint($src);
    my @steps;
    # 规则集跑到不动点（上限 3 轮）：上下文相关守卫（aligned 列对齐保护）
    # 会让首轮漏改 —— 首轮的编辑移动了列号 → 守卫条件变化 → 后续轮才收敛
    # （NativeLib 实测：pkgs 行首轮修、同行 win32 行二轮修）。多数文件首轮
    # 无编辑直接退出（无编辑不重解析，代价≈0）；每步照跑保真双检。
    # 列没动的对齐行（如 files 块）守卫每轮都拦，不会被不动点瓦解。
    for ^3 {
        my $applied = False;
        for @!rules -> $rule {
            my @edits = non-overlapping($rule.edits($src,
                %( :indent($!indent), :width($!width) )));
            next unless @edits;
            my $next = RakuPM::Fmt::Source.new(:text(apply($src.text, @edits)), :$name);

            # 保真双检：deparse 等值 + 语义指纹，任一失败都拒绝这一步。
            unless $next.ast.DEPARSE eq $meaning {
                MeaningChanged.new(:$name, :$rule, :why('DEPARSE 等值失败')).throw;
            }
            unless self.fingerprint($next) eq $fingerprint {
                MeaningChanged.new(:$name, :$rule, :why('语义指纹不等')).throw;
            }

            @steps.push: Step.new(:source($src), :@edits);
            $src = $next;
            $applied = True;
        }
        last unless $applied;
    }
    Result.new(:original($text), :formatted($src.text), :@steps)
}

# ---------------------------------------------------------------------------
# 语义指纹：与位置无关，格式化只许改空白 —— 原文与成稿必须逐字相等。
# 注释文本做 rstrip（行尾空白本来就会被 trailing-whitespace 规则合法移除），
# 位置会随格式化移动所以只比内容与顺序。
# ---------------------------------------------------------------------------
method fingerprint(RakuPM::Fmt::Source:D $src --> Str:D) {
    my @out;
    my sub walk($n) {
        my $class := $n.^name;
        my $line = $class;
        given $class {
            when 'RakuAST::VarDeclaration::Simple' {
                $line ~= '|name=' ~ ($n.name // '') ~ '|scope=' ~ ($n.scope // '');
            }
            when 'RakuAST::Var::Lexical' | 'RakuAST::Var::Dynamic' {
                $line ~= '|name=' ~ ($n.name // '');
            }
            when 'RakuAST::ParameterTarget::Var' {
                $line ~= '|name=' ~ ($n.name // '');
            }
            when 'RakuAST::Name' {
                $line ~= '|' ~ ($n.canonicalize // '');
            }
            # 例程作用域：my/our/state 是真差异（裸 sub 默认即 my，
            # `my sub`≡`sub` 同 AST —— Deparse 归一化冗余词不是缺陷）。
            # RakuAST::Macro 本运行时不存在（实测），别加回去。
            when 'RakuAST::Sub' | 'RakuAST::Method' | 'RakuAST::Submethod' {
                $line ~= '|scope=' ~ ($n.can('scope') ?? ($n.scope // '') !! '');
            }
            when 'RakuAST::FatArrow' {
                $line ~= '|key=' ~ ($n.key // '');
            }
            # 运算符 token：文本必须逐字保留（空格只许加在它两边）
            when 'RakuAST::Infix' | 'RakuAST::Prefix' | 'RakuAST::Postfix'
               | 'RakuAST::Assignment' | 'RakuAST::MetaInfix::Assign' {
                $line ~= '|text=' ~ ($n.origin ?? $src.text-of($n) !! '');
            }
            # 字面量：比解码后的值（引号风格可变、内容不可变）；
            # 没有 .value 的退回原文切片。
            when /Literal$/ {
                $line ~= '|value=' ~ literal-fingerprint($n, $src);
            }
        }
        @out.push: $line;
        $n.visit-children(&walk) if $n.^can('visit-children');
    }
    walk($src.ast);
    for $src.comments -> $c {
        @out.push: 'COMMENT|'
                 ~ $src.text.substr($c.from, $c.to - $c.from).trim-trailing;
    }
    @out.join("\n")
}

my sub literal-fingerprint($n, RakuPM::Fmt::Source:D $src --> Str:D) {
    my $v = try { $n.value };          # StrLiteral/IntLiteral 实测有 .value
    $v.defined ?? $v.raku !! ($n.origin ?? $src.text-of($n) !! '');
}

# 编辑重叠丢弃（上游原样）。
my sub non-overlapping(@edits --> Seq:D) {
    my $end = -1;
    gather for @edits.sort({ .from, .to }) {
        next if .from < $end || (.from == .to && .from == $end);
        take $_;
        $end = .to;
    }
}

# 从后往前应用编辑，避免位移（上游原样）。
my sub apply(Str:D $text, @edits --> Str:D) {
    my $out = $text;
    for @edits.sort(-*.from) {
        $out = $out.substr(0, .from) ~ .text ~ $out.substr(.to);
    }
    $out
}

# ---------------------------------------------------------------------------
# 子进程驱动：读一个文件 → 格式化 → stdout 输出成稿；失败走 stderr + 非零
# 退出码。与 lint 的 CHILD-DRIVER 同构（含 $*PROGRAM 无关，fmt 不依赖它）。
# ---------------------------------------------------------------------------
my $SOURCE-DIR = $?FILE.IO.parent.parent;
my constant CHILD-DRIVER = q:to/DRIVER/;
use RakuPM::Fmt;
my $file = @*ARGS[0].IO;
my $indent = @*ARGS[1] ?? (+@*ARGS[1] // 4) !! 4;
my $width  = @*ARGS[2] ?? (+@*ARGS[2] // 80) !! 80;
# 【坑（实测）】-e 模式下 $*PROGRAM 是 '-e'：目标脚本靠它定位 use lib
# （run-suite.raku / check-named-args.raku 都这么干），必须换成被查文件。
my $*PROGRAM = $file;
# 目标恰好声明了驱动链已加载的【例程】（Rules.rakumod 的 &builtin-rules）时，
# 先摘掉再编译，否则二次声明撞 Redeclaration。只摘例程、不摘包/类：包被摘
# 后目标自己的 `use` 不会重载（已加载标记还在）→ typename 反而失效（实测）。
# 顺序有讲究：必须【先 new 再摘】—— @.rules 的默认值要调 builtin-rules()，
# 摘完再 new 会 "Could not find symbol '&builtin-rules'"（实测）。
my $fmt = RakuPM::Fmt.new(:indent($indent), :width($width));
RakuPM::Fmt::Source.forget-names(('RakuPM::Fmt::Rules::&builtin-rules',));
my $result = $fmt.format($file.slurp, :name($file.basename));
print $result.formatted;
DRIVER

# ---------------------------------------------------------------------------
# 多文件入口（CLI 用）。$path 是文件 → 只处理它；是目录 → SourceFiles 发现
# （发行版根语义，与 lint 同）；是 List/Array of path → 直接处理这些文件
# （保真测试按子集跑语料用）。
# 返回 %(ok, files, changed, results)；results 每项
# %(path, formatted, changed, error)。error 定义（保真失败/解析失败/子进程
# 崩溃）→ ok=False，绝不静默吞（防假绿）。
# ---------------------------------------------------------------------------
method fmt(FmtTarget $path, Bool :$quiet = False, Int :$jobs = 8,
           Int :$indent = 4, Int :$width = 80 --> Hash) {
    my @files;
    if $path ~~ Positional {
        @files = $path.map(*.absolute.IO).list;
    }
    else {
        my $root = $path.absolute.IO;
        die "路径不存在：{$root}" unless $root.e;
        @files = $root.d ?? RakuPM::SourceFiles.discover($root) !! ($root,);
    }
    $jobs = 8 unless $jobs > 0;          # 防御：batch(0) 会崩
    my @pre = $SOURCE-DIR.add('RakuPM/Fmt.rakumod').e
            ?? ('-I' ~ $SOURCE-DIR.Str) !! ();
    my $exec := $*EXECUTABLE.Str;

    my @results;
    # 波次并行：一波 $jobs 个，await 完再起下一波（lint 同款）。
    # 【坑（lint 实测）】缓冲区用 Array 进 Pair（标量是值快照，tap 里
    # 重新绑定后永远空）；$proc 必须一起存住，否则闭包结束被 GC 断管道。
    for @files.batch($jobs) -> @wave {
        my @jobs = @wave.map(-> IO::Path $f {
            my $proc = Proc::Async.new($exec, |@pre, '-e', CHILD-DRIVER,
                                       $f.absolute.Str,
                                       $indent.Str, $width.Str);
            my @out; my @err;
            $proc.stdout.tap(-> $c { @out.push: $c });
            $proc.stderr.tap(-> $c { @err.push: $c });
            %( promise => $proc.start, out => @out, err => @err, :$f, :$proc )
        });
        for @jobs -> $j {
            # 【坑（fmt 实测）】子进程非零退出时 await $promise 会抛
            # X::Proc::Unsuccessful —— lint 没踩到：它的子进程永远 exit 0，
            # 错误以 JSON 数据回传。这里 try 包住，成败用 Proc/Nil 判定，
            # 真实原因取子进程 stderr（die 消息在那里）。
            my $proc = try { await $j<promise> };
            my $out = $j<out>.join;
            my $err = $j<err>.join;
            if $proc ~~ Proc && $proc.exitcode == 0 {
                my $orig := $j<f>.slurp;
                @results.push: %( path => $j<f>, formatted => $out,
                                  changed => $out ne $orig, error => Nil );
            }
            else {
                # 保真失败 / 解析失败 / 子进程崩溃：报出来，别静默吞。
                # 保留 stderr 前几行（"Could not parse X:" 后面那行才是真原因）。
                my $detail = $err.lines.grep(*.chars).head(4).join("\n")
                          // ($out.chars ?? "意外输出：{$out.substr(0, 120)}"
                                        !! '子进程无输出');
                $detail = '子进程无输出' unless $detail.chars;
                @results.push: %( path => $j<f>, formatted => Str,
                                  changed => False, error => $detail );
            }
        }
    }
    @results = @results.sort({ .<path>.absolute.Str });
    my @errors = @results.grep({ .<error>.defined });
    %( ok => !@errors, files => +@files,
       changed => @results.grep({ ?.<changed> }).elems, :@results )
}
