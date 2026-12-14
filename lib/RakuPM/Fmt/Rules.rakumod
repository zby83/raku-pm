use experimental :rakuast;
use RakuPM::Fmt::Source;
use RakuPM::Fmt::Rule;

# 三条保守规则（纯空白级）改造自 rakufmt（ugexe/Raku-rakufmt, Artistic-2.0）；
# 未收编 SingleQuotes/SignatureWrap/Indent/AlignComments —— 行为改动面大，
# 待 round-trip 保真套件扩容后再逐个引入。

#| Strip spaces at the end of lines, and end the file with one newline.
class RakuPM::Fmt::Rule::TrailingWhitespace does RakuPM::Fmt::Rule {
    method name(--> Str:D) { 'trailing-whitespace' }
    method description(--> Str:D) { 'strip spaces at the end of lines, except inside strings and heredocs' }

    method edits(RakuPM::Fmt::Source:D $src, % --> Iterable:D) {
        my $text = $src.text;
        gather {
            for ^$src.line-count -> $line {
                my $end := $src.line-end($line);
                my $start = $end;
                $start-- while $start > $src.line-start($line)
                  && $text.substr($start - 1, 1) eq ' ' | "\t";
                # Trailing spaces in a heredoc body or a multi-line string
                # are part of the string.
                take self.edit($start, $end, '', 'trailing spaces')
                  if $start < $end && !$src.has-literal($start, $end);
            }
            with $text.match(/ \s* $ /) -> $m {
                take self.edit($m.from, $m.to, "\n", 'end with one newline')
                  if $m.Str ne "\n" && !$src.has-literal($m.from, $m.to);
            }
        }
    }
}

#| One space on each side of an infix operator.
class RakuPM::Fmt::Rule::InfixSpacing does RakuPM::Fmt::Rule {
    method name(--> Str:D) { 'infix-spacing' }
    method description(--> Str:D) { 'one space around infix operators, `=` in declarations and defaults, and `=>` (ranges stay tight)' }

    my constant @tight = '..', '^..', '..^', '^..^';

    method edits(RakuPM::Fmt::Source:D $src, % --> Iterable:D) {
        my $text = $src.text;
        # One space between from and the operator at op-from, and between
        # the end of the operator and to, when only horizontal space is
        # there now. A line break next to an operator is the author's layout.
        sub around(Int:D $from, Int:D $op-from, Str:D $op, Int:D $to --> Seq:D) {
            gather for ($from, $op-from), ($op-from + $op.chars, $to) -> ($a, $b) {
                next unless $a <= $b;
                my $gap = $text.substr($a, $b - $a);
                next unless $gap ~~ / ^ \h* $ /;
                # Padding that lines the operator up with the one on the
                # line above or below is kept.
                next if $b == $op-from && $gap.chars > 1 && aligned($src, $op-from, $op);
                take self.edit($a, $b, ' ', "around `$op`") if $gap ne ' ';
            }
        }

        gather {
            for $src.nodes-of(RakuAST::ApplyInfix) -> $apply {
                my $infix = $apply.infix;
                my $left  = $apply.left;
                my $right = $apply.right;
                next unless $infix.origin && $left.origin && $right.origin;
                my $op = $src.text-of($infix);
                next if $op eq any @tight;
                take $_ for around($left.origin.to, $infix.origin.from, $op, $right.origin.from);
            }

            # `my $x=1` and `has $.x=1`. The initializer's span starts at
            # its operator.
            for $src.nodes-of(RakuAST::Initializer::Assign, RakuAST::Initializer::Bind) -> $init {
                my $expression = $init.expression;
                next unless $expression && $expression.origin;
                my $op-from := $init.origin.from;
                my $op = $text.substr($op-from, 2) eq ':=' ?? ':=' !! '=';
                my $from = $op-from;
                $from-- while $from > 0 && $text.substr($from - 1, 1) eq ' ' | "\t";
                take $_ for around($from, $op-from, $op, $expression.origin.from);
            }

            # `:$precision=2` in a signature.
            for $src.nodes-of(RakuAST::Parameter) -> $param {
                my $default = $param.default;
                my $target  = $param.target;
                next unless $default && $default.origin && $target && $target.origin;
                my $gap = $text.substr($target.origin.to, $default.origin.from - $target.origin.to);
                next unless $gap ~~ / ^ \h* '=' \h* $ /;
                my $op-from := $target.origin.to + $gap.index('=');
                take $_ for around($target.origin.to, $op-from, '=', $default.origin.from);
            }

            # `name=>'square'`. The key of a pair is a Str, not a node, so
            # the arrow is found after the key at the start of the span.
            for $src.nodes-of(RakuAST::FatArrow) -> $pair {
                my $value = $pair.value;
                next unless $value && $value.origin;
                my $key-end := $pair.origin.from + $pair.key.chars;
                next unless $text.substr($pair.origin.from, $pair.key.chars) eq $pair.key;
                my $gap = $text.substr($key-end, $value.origin.from - $key-end);
                next unless $gap ~~ / ^ \h* '=>' \h* $ /;
                take $_ for around($key-end, $key-end + $gap.index('=>'), '=>', $value.origin.from);
            }
        }
    }
}

# True if the same operator, after a space, is at the same column on a
# nearby line of the same paragraph.
sub aligned($src, Int:D $op-from, Str:D $op --> Bool:D) {
    my $text   = $src.text;
    my $line   := $src.line-of($op-from);
    my $column := $src.column-of($op-from);
    for -1, 1 -> $direction {
        for 1..3 -> $distance {
            my $l := $line + $direction * $distance;
            last unless 0 <= $l < $src.line-count;
            last unless $text.substr($src.line-start($l), $src.line-end($l) - $src.line-start($l)).trim;
            my $at := $src.line-start($l) + $column;
            return True if $at < $src.line-end($l) && $text.substr($at - 1, $op.chars + 2) eq " $op ";
        }
    }
    False
}

#| No space before a comma, one space after it.
class RakuPM::Fmt::Rule::CommaSpacing does RakuPM::Fmt::Rule {
    method name(--> Str:D) { 'comma-spacing' }
    method description(--> Str:D) { 'no space before a comma and one after it, in lists, arguments and signatures' }

    method edits(RakuPM::Fmt::Source:D $src, % --> Iterable:D) {
        my $text = $src.text;
        gather {
            my @lists;
            @lists.push: $(.operands) for $src.nodes-of(RakuAST::ApplyListInfix)
              .grep({ .infix.origin && $src.text-of(.infix) eq ',' });
            @lists.push: $(.args) for $src.nodes-of(RakuAST::ArgList);
            @lists.push: $(.parameters) for $src.nodes-of(RakuAST::Signature);
            my %seen;
            for @lists -> @items {
                # Implicit parameters such as the invocant have no origin.
                my @real = @items.grep(*.origin);
                for @real.rotor(2 => -1) -> ($a, $b) {
                    my ($from, $to) = $a.origin.to, $b.origin.from;
                    next unless $from < $to && !%seen{$from}++;
                    my $gap = $text.substr($from, $to - $from);
                    if $gap ~~ / ^ \h* ',' \h* $ / {
                        take self.edit($from, $to, ', ', 'comma') if $gap ne ', ';
                    }
                    elsif $gap ~~ / ^ (\h+) ',' / {
                        take self.edit($from, $from + $0.chars, '', 'space before comma');
                    }
                }
            }
        }
    }
}

package RakuPM::Fmt::Rules {
    my @builtin-rules = (
        RakuPM::Fmt::Rule::TrailingWhitespace,
        RakuPM::Fmt::Rule::InfixSpacing,
        RakuPM::Fmt::Rule::CommaSpacing,
    ).map(*.new);

    #| 按运行顺序返回内置规则。
    our sub builtin-rules(--> List:D) { @builtin-rules.List }
}
