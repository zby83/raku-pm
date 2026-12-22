#!/usr/bin/env raku
# ==============================================================================
# tools/check-precomp-plan.raku — 校验 `raku-pm/precomp-plan` v1 回执
#
# 给消费方（Precache P4 / Datum 等）与测试用的独立校验器：读一份 `precomp plan --json`
# 输出（或样例夹具），按 docs/precomp-plan-contract.md 检查字段冻结、类型、必填字段、
# schema_version、writes 恒空、错误信封与 applied_fields 排序。
#
# 用法：
#   raku tools/check-precomp-plan.raku <receipt.json>
#   raku tools/check-precomp-plan.raku <receipt.json> --json
#   raku -Ilib bin/raku-pm.raku precomp plan --json | raku tools/check-precomp-plan.raku -
#
# 退出码：0 合法 / 1 不合规（或参数/读文件错误）/ 2 用法错误。
# --json 输出 {"file","ok","errors","schema","schema_version"}（按 key 排序）。
# ==============================================================================

use JSON::Fast;
use lib $*PROGRAM.parent.Str;
use PrecompPlanContract;

sub usage(--> Str) {
    q:to/USAGE/;
    用法: raku tools/check-precomp-plan.raku [<receipt.json>|-] [--json]
      <receipt.json>  校验指定文件；`-` 或省略表示从 stdin 读
      --json          以 JSON 输出校验结果（默认人读）
      -h, --help      本帮助
    退出码：0 合法 / 1 不合规 / 2 用法错误
    USAGE
}

my Bool $json = False;
my @files;
for @*ARGS -> $a {
    if $a eq '--json' { $json = True }
    elsif $a eq '-h' || $a eq '--help' { print usage(); exit 0 }
    elsif $a.starts-with('-') && $a ne '-' {
        note "未知选项：{$a}";
        note usage();
        exit 2;
    }
    else { @files.push($a) }
}
@files.push('-') unless @files.elems;

my Bool $any-bad = False;
for @files -> $f {
    my Str $text;
    my Str $read-err = '';
    if $f eq '-' {
        $text = try { $*IN.slurp } // '';
    }
    elsif $f.IO.f {
        $text = try { $f.IO.slurp(:enc('utf8')) } // '';
    }
    else {
        $read-err = "文件不存在：{$f}";
    }

    my $parsed;
    my @errs;
    if $read-err.chars {
        @errs.push($read-err);
    }
    else {
        $parsed = try { from-json($text) };
        if !$parsed.defined {
            @errs.push("不是合法 JSON：{$f}");
        }
        elsif !($parsed ~~ Hash) {
            @errs.push("顶层必须是 JSON 对象（实际 {$parsed.WHAT.raku}）");
        }
        else {
            @errs = validate-receipt(%$parsed);
        }
    }

    my Bool $ok := @errs.elems == 0;
    $any-bad = True unless $ok;
    if $json {
        my %out = %(
            file           => $f,
            ok             => $ok,
            errors         => @errs.List,
            schema         => ($parsed ~~ Hash ?? ($parsed<schema> // '').Str !! ''),
            schema_version => ($parsed ~~ Hash && ($parsed<schema_version> // Nil) ~~ Int
                               ?? $parsed<schema_version> !! -1),
        );
        say to-json(%out, :sorted-keys);
    }
    elsif $ok {
        say "ok  {$f}：符合 raku-pm/precomp-plan v1（schema_version=1）";
    }
    else {
        say "FAIL  {$f}：{@errs.elems} 项不符合 raku-pm/precomp-plan v1";
        for @errs -> $e { say "  - {$e}" }
    }
}
exit($any-bad ?? 1 !! 0);
