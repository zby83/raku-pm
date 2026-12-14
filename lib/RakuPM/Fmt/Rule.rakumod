# 改造自 rakufmt（ugexe/Raku-rakufmt, Artistic-2.0）的 RakuFmt::Rules 前半：
# Edit 值对象 + Rule 角色（formatter 在规则之间重新解析，规则互不见编辑）。
use experimental :rakuast;
use RakuPM::Fmt::Source;

# RakuPM::Fmt::Edit and RakuPM::Fmt::Rule depend on each other, so predeclare one.
role RakuPM::Fmt::Rule { ... }

#| A replacement of the text in from..^to, and the rule that asked for it.
class RakuPM::Fmt::Edit {
    #| Where the replaced text starts, as an offset into the source text.
    has Int:D $.from is required;
    #| Where the replaced text ends. An edit whose `to` is its `from` inserts
    #| text.
    has Int:D $.to is required;
    #| The text that takes the place of from..^to.
    has Str:D $.text is required;
    #| The rule that made the edit.
    has RakuPM::Fmt::Rule:D $.rule is required;
    #| Why the rule made the edit, as `--explain` shows it.
    has Str:D $.why is required;
}

#| A formatting rule. It looks at a parsed source and returns edits. Rules
#| never see each other's edits. The formatter reparses between rules.
role RakuPM::Fmt::Rule {
    #| The name the rule is chosen by, as in `--enable-rule=indent`.
    method name(--> Str:D) { ... }
    #| A short summary for `--list-rules`.
    method description(--> Str:D) { ... }
    #| True if the rule runs without being asked for by name.
    method default(--> Bool:D) { True }
    #| The edits the rule makes to `$src`. Positions are offsets into
    #| `$src.text`. `%options` holds options such as `indent` and `width`.
    #| An edit that overlaps an earlier one is dropped.
    method edits(RakuPM::Fmt::Source:D $src, %options --> Iterable:D) { ... }

    #| An edit that replaces the text in from..^to with `$text`. `$why` is
    #| what `--explain` shows for it.
    method edit(Int:D $from, Int:D $to, Str:D $text, Str:D $why --> RakuPM::Fmt::Edit:D) {
        RakuPM::Fmt::Edit.new(:$from, :$to, :$text, :rule(self), :$why)
    }
}
