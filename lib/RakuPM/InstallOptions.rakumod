# RakuPM::InstallOptions — 安装链的选项载体（替代 7+ 个布尔开关逐层抄写）
#
# 【为什么要有这个类】
# 安装链是 install → install-from-git / install-from-dir → !install-local-dist
# → !install-chain → !install-chain-inner → !ensure-phase-deps / !ensure-git-deps，
# 共 6 层。原先每个方法签名里都把同一批布尔开关（no-test / no-build /
# no-test-deps / no-native-check / force / allow-test-failure / mark-explicit）
# 重新抄一遍，于是：
#   · 加一个新开关要改 6 处（`--no-test-deps` 那次就改了 6 处才真正生效）；
#   · 漏抄一处就出现「开关传了但不起作用」——这是本项目实际发生过的 bug：
#       !ensure-git-deps 漏传 :no-native-check
#       !ensure-phase-deps 漏传 :no-native-check 与 :allow-test-failure
#     后果是「git 依赖 / 构建依赖 / 测试依赖」这几条子链不认用户的开关，
#     仍会跑本机库检查并可因此 die、把整条链回滚。
# 收成一个对象后，链上只需传一个参数，**结构性消灭**了这类漏传。
#
# 【不可变】with() 返回副本而不原地改：同一条链上不同阶段需要不同组合
# （例如依赖子链要 mark-explicit=False，测试子链要 no-test-deps 生效），
# 原地改会污染外层、造成难查的串味。
#
# 零依赖：只用 Raku 内置 Bool 属性，任何模块都能安全 use。

unit class RakuPM::InstallOptions;

# ---- 用户可见的开关（对应 CLI 同名旗标）----
has Bool $.no-test            = False;   # 跳过测试阶段
has Bool $.no-build           = False;   # 跳过构建阶段（Build.pm / META6 builder）
has Bool $.no-test-deps       = False;   # 跳过「测试依赖」的安装（仅测试期生效）
has Bool $.no-native-check    = False;   # 跳过本地库（:from<native> 与运行时 is native）探测
has Bool $.force              = False;   # 已装的照常重走构建/测试/安装，不跳过
has Bool $.allow-test-failure = False;   # 测试失败只警告不中止（软通过）
has Bool $.locked             = False;   # --locked：锁文件缺失或与解析结果不符即报错
has Bool $.dry                = False;   # 只解析不落盘
has Bool $.no-lock            = False;   # 跳过跨进程写锁（逃生舱）

# ---- 内部开关（不对应 CLI 旗标，由链内部决定）----
# mark-explicit：本次链的目标包是否标成「用户点名要的」（explicit）。
#   依赖子链（构建/测试依赖、git 依赖）必须传 False —— 它们是「为了别人才装的」，
#   标成 explicit 会导致卸掉目标包之后它们永远回收不掉（autoremove 的判据）。
has Bool $.mark-explicit      = True;

# 派生一份改了若干项的副本。用法：$opts.with(:mark-explicit(False))
# 参数用 *%over（任意命名参数），键名与属性名一致（连字符写法如 :no-test-deps）。
method with(*%over --> RakuPM::InstallOptions) {
    my %h =
        'no-test'            => $!no-test,
        'no-build'           => $!no-build,
        'no-test-deps'       => $!no-test-deps,
        'no-native-check'    => $!no-native-check,
        'force'              => $!force,
        'allow-test-failure' => $!allow-test-failure,
        'locked'             => $!locked,
        'dry'                => $!dry,
        'no-lock'            => $!no-lock,
        'mark-explicit'      => $!mark-explicit,
    ;
    for %over.kv -> $k, $v { %h{$k} = $v }
    RakuPM::InstallOptions.new(|%h)
}

# 便于日志/调试：一行列出所有为真的开关（全默认时返回 '(默认)'）。
method describe(--> Str) {
    my @on;
    for <no-test no-build no-test-deps no-native-check force allow-test-failure
         locked dry no-lock> -> $name {
        @on.push('--' ~ $name) if self."$name"();
    }
    @on.push('mark-explicit=False') unless $!mark-explicit;
    @on.elems ?? @on.join(' ') !! '(默认)'
}
