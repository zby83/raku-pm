#!/usr/bin/env raku
# raku-pm —— 薄壳入口。
#
# 【为什么是薄壳】bin 脚本【不享受 precomp】：raku 每次运行都要把它整体编译一遍。
# 逻辑全放在这里时，光编译 bin 就要 ~0.75s（实测：bin 编译 1.267s − 空脚本 0.516s）。
# 真正的 CLI 逻辑已移入 RakuPM::CLI（普通模块，享受 precomp 缓存），这里只转交参数 ——
# 每次调用的编译成本因此从「整个 CLI」降到「这几行 + 一次 precomp 模块加载」。
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::CLI;

sub MAIN(*@args, *%early) {
    RakuPM::CLI::run-cli(|@args, |%early);
}
