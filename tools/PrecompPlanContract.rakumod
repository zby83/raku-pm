# RakuPM::PrecompPlanContract（开发工具模块，不进发布包，未登记 META6 provides）
#
# 契约 `raku-pm/precomp-plan` v1 的机器校验器：把 docs/precomp-plan-contract.md 里的
# 「字段冻结 / 类型 / 必填 / schema_version / writes 恒空 / 错误信封」写成可执行断言。
# 供 `tools/check-precomp-plan.raku`（消费方校验回执）与 `t/precomp-plan-contract.t` 共用。
#
# 校验只做结构性判断（不依赖 RakuPM::*，消费方独立运行也能用）。

unit module PrecompPlanContract;

use JSON::Fast;

constant @TOP-FIELDS = <
    schema schema_version command ok exit_code error tool source request plan
    suggestions writes started_at finished_at duration_s
>;
constant @SOURCE-FIELDS = <kind path name version auth>;
constant @REQUEST-FIELDS = <mode version from_suggest>;
constant @PLAN-FIELDS = <
    entry req_mode isolation modules preload provides bins profiles warmup
    warmup_code warnings
>;
constant @SUGGESTION-FIELDS = <
    consumed source schema confidence draft applied_fields warnings
>;
constant @DRAFT-FIELDS = <write_ready provides precache>;
constant @TOOL-FIELDS = <name version>;

sub is-str($v --> Bool) { $v ~~ Str }
sub is-bool($v --> Bool) { $v ~~ Bool }
sub is-int($v --> Bool) { $v ~~ Int }
sub is-num($v --> Bool) { ($v ~~ Numeric) && !($v ~~ Bool) }

sub check-exact-keys(%h, @want, Str $path, @errs) {
    my @got = %h.keys.map(*.Str).List;
    my @exp = @want.map(*.Str).List;
    return if @got.sort.join("\x1f") eq @exp.sort.join("\x1f");
    my @missing = @exp.grep({ !($_ (elem) @got) });
    my @extra = @got.grep({ !($_ (elem) @exp) });
    @errs.push("{$path} 字段冻结不符：缺 [{@missing.join(', ')}]，多 [{@extra.join(', ')}]");
}

sub check-str-fields(%h, @names, Str $path, @errs) {
    for @names -> $n {
        next unless %h{$n}:exists;
        @errs.push("{$path}.{$n} 必须是字符串（实际 " ~ (%h{$n}).WHAT.raku ~ "）")
            unless is-str(%h{$n});
    }
}

sub check-str-list($v, Str $path, @errs) {
    unless $v ~~ Positional {
        @errs.push("{$path} 必须是数组（实际 {$v.WHAT.raku}）");
        return;
    }
    my Int $i = 0;
    for @$v -> $x {
        @errs.push("{$path}[{$i}] 必须是字符串（实际 {$x.WHAT.raku}）") unless is-str($x);
        $i++;
    }
}

sub check-str-map($v, Str $path, @errs) {
    unless $v ~~ Hash {
        @errs.push("{$path} 必须是对象（实际 {$v.WHAT.raku}）");
        return;
    }
    for %$v.kv -> $k, $x {
        @errs.push("{$path}.{$k} 必须是字符串（实际 {$x.WHAT.raku}）") unless is-str($x);
    }
}

#| 校验一份 `raku-pm/precomp-plan` v1 回执。返回错误信息列表（空 = 合法）。
our sub validate-receipt(%r --> List) is export {
    my @errs;

    check-exact-keys(%r, @TOP-FIELDS, '回执', @errs);

    # ---- 固定字面量 ----
    @errs.push("schema 必须是 raku-pm/precomp-plan（实际 {(%r<schema> // '').raku}）")
        unless is-str(%r<schema>) && %r<schema> eq 'raku-pm/precomp-plan';
    if is-int(%r<schema_version>) {
        @errs.push("schema_version 必须是 1（v1 契约；实际 {%r<schema_version>}）")
            unless %r<schema_version> == 1;
    }
    else {
        @errs.push("schema_version 必须是整数 1（实际 {(%r<schema_version> // Nil).raku}）");
    }
    @errs.push("command 必须是 precomp plan")
        unless is-str(%r<command>) && %r<command> eq 'precomp plan';

    # ---- 状态与错误信封 ----
    my Bool $ok-val = False;
    if is-bool(%r<ok>) {
        $ok-val = %r<ok>;
    }
    else {
        @errs.push("ok 必须是布尔值（实际 {(%r<ok> // Nil).raku}）");
    }
    if is-int(%r<exit_code>) {
        @errs.push("exit_code 只能是 0 或 1（实际 {%r<exit_code>}）")
            unless %r<exit_code> (elem) (0, 1);
        if is-bool(%r<ok>) {
            @errs.push("ok=true 时 exit_code 必须为 0")
                if %r<ok> && %r<exit_code> != 0;
            @errs.push("ok=false 时 exit_code 必须为 1")
                if !%r<ok> && %r<exit_code> != 1;
        }
    }
    else {
        @errs.push("exit_code 必须是整数（实际 {(%r<exit_code> // Nil).raku}）");
    }
    if is-str(%r<error>) {
        @errs.push("ok=true 时 error 必须为空串") if $ok-val && %r<error>.chars;
        @errs.push("ok=false 时 error 必须给出原因（非空串）") if !$ok-val && !%r<error>.chars;
    }
    else {
        @errs.push("error 必须是字符串（实际 {(%r<error> // Nil).raku}）");
    }

    # ---- tool ----
    if %r<tool> ~~ Hash {
        my %t = %r<tool>;
        check-exact-keys(%t, @TOOL-FIELDS, 'tool', @errs);
        check-str-fields(%t, @TOOL-FIELDS, 'tool', @errs);
        @errs.push("tool.name 必须是 RakuPM") unless is-str(%t<name>) && %t<name> eq 'RakuPM';
        @errs.push("tool.version 必须非空") unless is-str(%t<version>) && %t<version>.chars;
    }
    else {
        @errs.push('tool 必须是对象');
    }

    # ---- source ----
    if %r<source> ~~ Hash {
        my %s = %r<source>;
        check-exact-keys(%s, @SOURCE-FIELDS, 'source', @errs);
        check-str-fields(%s, @SOURCE-FIELDS, 'source', @errs);
        @errs.push("source.kind 只能是 directory 或 installed（实际 {(%s<kind> // '').raku}）")
            unless is-str(%s<kind>) && (%s<kind> (elem) <directory installed>);
        @errs.push("source.path 必须非空") unless is-str(%s<path>) && %s<path>.chars;
    }
    else {
        @errs.push('source 必须是对象');
    }

    # ---- request ----
    if %r<request> ~~ Hash {
        my %q = %r<request>;
        check-exact-keys(%q, @REQUEST-FIELDS, 'request', @errs);
        check-str-fields(%q, @REQUEST-FIELDS, 'request', @errs);
        @errs.push("request.mode 只能是 auto/all/none（实际 {(%q<mode> // '').raku}）")
            unless is-str(%q<mode>) && (%q<mode> (elem) <auto all none>);
    }
    else {
        @errs.push('request 必须是对象');
    }

    # ---- plan ----
    if %r<plan> ~~ Hash {
        my %p = %r<plan>;
        check-exact-keys(%p, @PLAN-FIELDS, 'plan', @errs);
        check-str-fields(%p, <entry req_mode isolation warmup_code>, 'plan', @errs);
        check-str-list(%p<modules>, 'plan.modules', @errs) if %p<modules>:exists;
        check-str-list(%p<preload>, 'plan.preload', @errs) if %p<preload>:exists;
        check-str-list(%p<warmup>, 'plan.warmup', @errs) if %p<warmup>:exists;
        check-str-list(%p<warnings>, 'plan.warnings', @errs) if %p<warnings>:exists;
        check-str-map(%p<provides>, 'plan.provides', @errs) if %p<provides>:exists;
        @errs.push('plan.profiles 必须是对象') if %p<profiles>:exists && !(%p<profiles> ~~ Hash);
        if %p<bins>:exists {
            if %p<bins> ~~ Positional {
                my Int $i = 0;
                for @(%p<bins>) -> $b {
                    if $b ~~ Hash {
                        check-exact-keys(%$b, <name source>, "plan.bins[{$i}]", @errs);
                        check-str-fields(%$b, <name source>, "plan.bins[{$i}]", @errs);
                    }
                    else {
                        @errs.push("plan.bins[{$i}] 必须是 name/source 对象");
                    }
                    $i++;
                }
            }
            else {
                @errs.push('plan.bins 必须是数组');
            }
        }
        # 错误信封：ok=false 时 plan 必须是空壳
        if !$ok-val && is-bool(%r<ok>) {
            for <entry req_mode isolation warmup_code> -> $k {
                @errs.push("错误信封要求 plan.{$k} 为空串")
                    if is-str(%p{$k}) && %p{$k}.chars;
            }
            for <modules preload bins warnings> -> $k {
                @errs.push("错误信封要求 plan.{$k} 为空数组")
                    if %p{$k} ~~ Positional && @(%p{$k}).elems;
            }
            for <provides profiles> -> $k {
                @errs.push("错误信封要求 plan.{$k} 为空对象")
                    if %p{$k} ~~ Hash && %p{$k}.elems;
            }
            @errs.push('错误信封要求 plan.warmup 为空数组')
                if %p<warmup> ~~ Positional && @(%p<warmup>).elems;
        }
    }
    else {
        @errs.push('plan 必须是对象');
    }

    # ---- suggestions ----
    my Bool $consumed-val = False;
    if %r<suggestions> ~~ Hash {
        my %g = %r<suggestions>;
        check-exact-keys(%g, @SUGGESTION-FIELDS, 'suggestions', @errs);
        if %g<consumed> ~~ Bool {
            $consumed-val = %g<consumed>;
        }
        else {
            @errs.push("suggestions.consumed 必须是布尔值（实际 {(%g<consumed> // Nil).raku}）");
        }
        check-str-fields(%g, <source schema confidence>, 'suggestions', @errs);
        check-str-list(%g<applied_fields>, 'suggestions.applied_fields', @errs)
            if %g<applied_fields>:exists;
        check-str-list(%g<warnings>, 'suggestions.warnings', @errs)
            if %g<warnings>:exists;
        if %g<source>:exists && is-str(%g<source>) && %r<request> ~~ Hash
           && is-str(%r<request><from_suggest>) {
            @errs.push('suggestions.source 必须等于 request.from_suggest')
                unless %g<source> eq %r<request><from_suggest>;
        }
        if %g<draft> ~~ Hash {
            my %d = %g<draft>;
            check-exact-keys(%d, @DRAFT-FIELDS, 'suggestions.draft', @errs);
            @errs.push('suggestions.draft.write_ready 必须是布尔值')
                unless is-bool(%d<write_ready>);
            check-str-map(%d<provides>, 'suggestions.draft.provides', @errs)
                if %d<provides>:exists;
            @errs.push('suggestions.draft.precache 必须是对象')
                if %d<precache>:exists && !(%d<precache> ~~ Hash);
        }
        else {
            @errs.push('suggestions.draft 必须是对象');
        }
        if %g<applied_fields> ~~ Positional {
            my @af = @(%g<applied_fields>).map(*.Str).List;
            # Array 与 Seq/List 的 eqv 恒为 False，故按拼接串比较（路径不含 \x1f）。
            @errs.push('suggestions.applied_fields 必须按字典序排序')
                unless @af.elems == 0 || @af.join("\x1f") eq @af.sort.join("\x1f");
            @errs.push('suggestions.applied_fields 不得重复')
                unless @af.unique.elems == @af.elems;
            for @af -> $f {
                @errs.push("suggestions.applied_fields 非法路径：{$f}")
                    unless $f.starts-with('raku-pm.precache.') || $f.starts-with('provides.');
            }
        }
        # 未消费 suggest：相关字段必须是空壳
        if !$consumed-val {
            @errs.push('未消费 suggest 时 suggestions.schema 必须为空串')
                if is-str(%g<schema>) && %g<schema>.chars;
            @errs.push('未消费 suggest 时 suggestions.confidence 必须为空串')
                if is-str(%g<confidence>) && %g<confidence>.chars;
            if %g<draft> ~~ Hash {
                @errs.push('未消费 suggest 时 draft.write_ready 必须为 false')
                    if %g<draft><write_ready> ~~ Bool && %g<draft><write_ready>;
                @errs.push('未消费 suggest 时 draft.provides 必须为空对象')
                    if %g<draft><provides> ~~ Hash && %g<draft><provides>.elems;
                @errs.push('未消费 suggest 时 draft.precache 必须为空对象')
                    if %g<draft><precache> ~~ Hash && %g<draft><precache>.elems;
            }
            @errs.push('未消费 suggest 时 applied_fields 必须为空数组')
                if %g<applied_fields> ~~ Positional && @(%g<applied_fields>).elems;
        }
        # 成功消费：schema 必须回显 precache-suggest-1
        if $consumed-val && $ok-val {
            @errs.push("成功消费 suggest 时 suggestions.schema 必须是 precache-suggest-1（实际 {(%g<schema> // '').raku}）")
                unless is-str(%g<schema>) && %g<schema> eq 'precache-suggest-1';
        }
    }
    else {
        @errs.push('suggestions 必须是对象');
    }

    # ---- 只读证据：writes 恒为空数组 ----
    if %r<writes>:exists {
        if %r<writes> ~~ Positional {
            @errs.push("writes 必须恒为空数组（实际含 {@(%r<writes>).elems} 项）")
                if @(%r<writes>).elems;
        }
        else {
            @errs.push("writes 必须是数组（实际 {(%r<writes>).WHAT.raku}）");
        }
    }

    # ---- 时间戳与耗时 ----
    my regex iso8601 { ^ \d**4 '-' \d**2 '-' \d**2 'T' \d**2 ':' \d**2 ':' \d**2 [ '.' \d+ ]? [ 'Z' | <[+-]> \d**2 ':'? \d**2 ]? $ }
    for <started_at finished_at> -> $k {
        next unless %r{$k}:exists;
        if is-str(%r{$k}) {
            @errs.push("{$k} 必须是 ISO-8601 时间串（实际 {%r{$k}.raku}）")
                unless %r{$k} ~~ &iso8601;
        }
        else {
            @errs.push("{$k} 必须是字符串");
        }
    }
    if %r<duration_s>:exists {
        if is-num(%r<duration_s>) {
            @errs.push("duration_s 不得为负（实际 {%r<duration_s>}）")
                if %r<duration_s> < 0;
        }
        else {
            @errs.push("duration_s 必须是数值（实际 {(%r<duration_s> // Nil).raku}）");
        }
    }

    @errs.List;
}
