#!/usr/bin/env raku
# =============================================================================
# tools/install-hooks.raku — 把 tools/git-hooks/* 安装到本仓库的 .git/hooks/
#
# 一次性本地操作，不改任何被跟踪的文件（.git/ 不入库）。在仓库根目录运行：
#     raku tools/install-hooks.raku           # 只装基础钩子（秒级门禁）
#     raku tools/install-hooks.raku --lint    # 额外启用 lint 门禁
#                                             #  （只查 git 暂存区，写入标记
#                                             #   .git/hooks/.lint；再跑一次
#                                             #   不带 --lint 即关闭）
# 临时跳过钩子：git commit --no-verify
# 临时开关 lint：RAKUPM_HOOK_LINT=0/1 git commit ...
# =============================================================================

my IO::Path $root = $*PROGRAM.parent.parent.absolute.IO;
my IO::Path $src  = $root.add('tools/git-hooks');
my IO::Path $dst  = $root.add('.git/hooks');

die "找不到 {$src}（这个脚本要在仓库里运行）" unless $src.d;
die "找不到 {$dst} —— 这不是一个 git 工作树？" unless $dst.d;

# 参数：只认 --lint，其余一律报错（拼错的参数静默忽略是坑）
my Bool $with-lint = False;
for @*ARGS -> $a {
    if $a eq '--lint' { $with-lint = True }
    else { die "未知参数：{$a}（只支持 --lint；见文件头注释）" }
}

my @hooks = $src.dir.grep({ .f }).sort({ .basename });
die "{$src} 下没有钩子文件" unless @hooks.elems;

for @hooks -> $h {
    my IO::Path $target = $dst.add($h.basename);
    if $target.e {
        my IO::Path $bak = $dst.add($h.basename ~ '.bak');
        $target.copy($bak);
        say "已备份原有钩子：{$bak.basename}";
    }
    $h.copy($target);
    # Unix 上必须可执行；Windows 的 Git 忽略该位，但设了无害。
    try $target.chmod(0o755);
    say "已安装钩子：.git/hooks/{$h.basename}";
}

# lint 门禁标记：pre-commit 钩子按 .git/hooks/.lint 是否存在决定跑不跑
# `raku-pm lint --staged`（标记是本地状态，不入库；删除文件等价于关闭）。
my IO::Path $marker = $dst.add('.lint');
if $with-lint {
    $marker.spurt(
        "# raku-pm 预提交 lint 门禁标记（本地状态，不入库）\n"
        ~ "# 由 raku tools/install-hooks.raku --lint 创建；删除本文件即关闭。\n"
        ~ "# 只查 git 暂存区源文件；阻断策略与 preflight --lint 同款。\n");
    say "已启用 lint 门禁：.git/hooks/.lint（仅查暂存区文件）";
}
elsif $marker.e {
    $marker.unlink;
    say "已关闭 lint 门禁：移除 .git/hooks/.lint";
}

say "";
say "完成。钩子会在每次 git commit 前跑「文档纪律 + 编译暂存文件」（秒级）"
  ~ ($with-lint ?? "，再跑「lint 暂存区」（秒级~十几秒）。" !! "。");
say "临时跳过钩子：git commit --no-verify"
  ~ ($with-lint ?? "；单独关一次 lint：RAKUPM_HOOK_LINT=0 git commit ..." !! "");
