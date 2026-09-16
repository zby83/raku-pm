use RakuPM::HTTP::Backend;
use RakuPM::Net;

# RakuPM::HTTP — 网络层门面（双后端：HTTP::Tinyish 优先 + HTTP::Tiny 兜底 + 重试 + 代理 + TTL）。
#
# 设计目标（来自对比文档「索引 TTL + 网络重试/代理」与「把 HTTP 客户端抽象成一层」）：
#
#   1) 双后端（顺序可配）：
#      · tinyish  —— 首选。HTTP::Tinyish 底层走系统 curl，TLS / 代理（含 HTTPS 走
#        代理的 CONNECT 隧道）最稳，能拉通纯 Raku 的 HTTP::Tiny 在「代理拦截 TLS」
#        环境下会报 status=599 / sslv3 alert handshake failure 的源。
#      · httptiny —— 兜底。纯 Raku 的 HTTP::Tiny，无外部进程依赖；tinyish 不可用时
#        （比如机器上没装 curl）仍能发请求。
#      两者都实现 RakuPM::HTTP::Backend 接口，默认顺序 ('tinyish','httptiny')；
#      RAKUPM_HTTP_BACKEND 可覆盖（逗号串，如 "tinyish" 或 "httptiny"），
#      也可在代码里 RakuPM::HTTP.register-backend('myclient', MyClient) 注册自定义实现。
#      注意：与已删除的自管 curl 子进程（旧 Curl.rakumod，曾因 run() 管道句柄泄漏
#      挂死）不同，本方案整个网络由成熟依赖 HTTP::Tinyish 自己管子进程，不会重蹈覆辙。
#   2) 韧性：每一次调用都被 !with-retry 包裹（指数退避 + 抖动），
#      全部后端失败才抛错；单次请求超时透传 :max-time。
#   3) 代理：从环境 HTTPS_PROXY/HTTP_PROXY（及小写变体）读取，或构造时 :proxy
#      传入，透传给后端（HTTP::Tinyish 还会自己读环境代理）。
#   4) 门面只管网络：HTTP/HTTPS 之外的地址（本地索引文件）不进本门面，
#      由调用方（Ecosystem）直接用 IO::Path 读取，零外部进程依赖。
#
# 注：后端类名以 Str 形式登记时是【懒加载】——首次用到才 require，避免无谓拉起依赖。
unit class RakuPM::HTTP;

# 默认注册表：名字 → 模块名（Str，懒加载）或类型（测试里直接注册）
my %REGISTRY =
    tinyish  => 'RakuPM::HTTP::Tinyish',
    httptiny => 'RakuPM::HTTP::HTTPTiny';

has Str      @.order;                             # 后端尝试顺序（BUILD 里归一化）
has Str      $.proxy;                             # 代理 URL（空串=不代理）
has Int      $.attempts   = 3;                     # 每个后端最多重试几次
has Numeric  $.base-delay = 1;                     # 退避基数（秒），第 i 次失败后等 base*2**i
has Numeric  $.max-time   = 120;                   # 单次请求超时（秒）

# 注册/覆盖一个后端。两种形态都支持：
#   · $backend 是 Str  → 视作模块名，首次用到时才 require（懒加载）
#   · $backend 是类型 → 直接使用（测试里注册假后端最方便）
method register-backend(Str $name, $backend) { %REGISTRY{$name} = $backend }
method backend-names(--> List) { %REGISTRY.keys.List }

submethod BUILD(:$order, :$proxy, :$attempts, :$base-delay, :$max-time) {
    # 注意：默认值不放签名里（签名默认值在编译期求值，不能前向引用私有方法），
    # 统一在方法体里按「未传则取默认」处理。
    @!order      = self!coerce-order($order.defined ?? $order !! self!default-order);
    $!proxy      = ($proxy.defined && $proxy.chars) ?? $proxy !! self!proxy-from-env;
    $!attempts   = $attempts   // 3;
    $!base-delay = $base-delay // 1;
    $!max-time   = $max-time   // 120;
}

# 后端顺序可传 List（['httptiny']）或逗号串（'httptiny'）
method !coerce-order($o --> List) {
    return self!default-order unless $o.defined;
    return $o.split(',').map(*.trim).grep(*.chars).List if $o ~~ Str;
    return $o.List if $o ~~ Positional;
    ($o.Str,).List
}

method !default-order(--> List) {
    my $e = %*ENV<RAKUPM_HTTP_BACKEND>;
    return $e.defined && $e.chars
        ?? $e.split(',').map(*.trim).grep(*.chars).List
        !! ('tinyish', 'httptiny');
}

method !proxy-from-env(--> Str) {
    for <HTTPS_PROXY https_proxy HTTP_PROXY http_proxy> {
        return %*ENV{$_} if %*ENV{$_}:exists && %*ENV{$_}.chars;
    }
    ''
}

# 按名字取出一个后端实例（带 proxy/max-time 配置）。未注册或加载失败返回 Nil。
method !instance(Str $name) {
    # 注意：注册的值可能是类型对象（测试直接注册），类型对象在 // 里算「未定义」，
    # 所以必须用 :exists 判断键是否存在，不能写 %REGISTRY{$name} // ....
    return Nil unless %REGISTRY{$name}:exists;
    my $v = %REGISTRY{$name};
    # $v 三种形态：Str(模块名,懒加载) / 类型(生产里注册,new 一个带配置实例) /
    # 实例(测试里直接注册,复用)。类型对象在 Raku 里是「未定义」的，用 ~~ Mu:D 区分。
    my $class = $v ~~ Str ?? do {
        # 【关键陷阱（0.36.20 修复）】本 Rakudo 里 `try { … }` 失败时返回的是
        # 【Nil】而不是 Failure（实测：`my $r = try { die "x" }` → $r 是未定义的
        # Any，`$r ~~ Failure` 为 False）。所以下面那条 `~~ Failure` 守卫根本不
        # 命中，加载失败时会走到 `Nil.new(...)` 直接抛错 —— 表现是「首选后端
        # 加载不了时不回落到下一个后端，而是整个请求崩」。例如机器上没装
        # HTTP::Tinyish 时（源码直跑场景很常见），默认顺序 tinyish,httptiny
        # 本该回落到 HTTP::Tiny，实际却直接失败。
        # 让 try 块显式返回 True，用「有没有定义」来区分加载成功 / 失败。
        my $ok = try { require ::($v); True };
        return Nil unless $ok.defined;
        ::($v);
    } !! $v;
    return Nil if $class ~~ Failure;       # 兜底：某些 Rakudo 上确实会返回 Failure
    return Nil unless $class.defined || $class ~~ Mu:U;   # 既不是实例也不是类型对象
    return $class if $class ~~ Mu:D;       # 已注册的是实例 → 直接复用
    # 注册的是类型对象 → new 一个带配置的实例。new 失败也当「该后端不可用」，
    # 让门面回落到下一个，而不是把异常抛给调用方。
    my $inst = try { $class.new(:proxy($!proxy), :max-time($!max-time)) };
    return Nil unless $inst.defined;
    $inst
}

# 【离线硬闸门】三个请求出口的第一行都是 assert-online：离线时直接报错。
#
# 为什么放在门面这一层，而不是各调用点自己判断：
#   · 后端有三个（tinyish / httptiny / 代码注册的自定义后端），调用点也有几处
#     （拉索引、下 tarball、将来还会有别的）；
#   · 任何一处忘了判断，行为就变成「离线时偷偷联网」——最难查的一类问题
#     （用户以为断网了，实际在慢慢超时；CI 以为确定性，实际打到了公网）。
# 放在这里，漏判会立刻炸出来：吵，但方向明确。
method get-text(Str $url --> Str) {
    assert-online("HTTP GET {$url}");
    for @!order -> $name {
        my $be = self!instance($name) // next;
        return self!with-retry({ $be.get-text($url) });
    }
    die "所有 HTTP 后端都失败，无法获取：$url";
}

method download(Str $url, IO::Path $dest --> Nil) {
    assert-online("下载 {$url}");
    for @!order -> $name {
        my $be = self!instance($name) // next;
        self!with-retry({ $be.download($url, $dest); True });
        return;
    }
    die "所有 HTTP 后端都失败，无法下载：$url";
}

# 条件 GET：带 If-None-Match 去拉索引，远端未变回 304（调用方复用缓存、跳过下载）。
# 后端若未实现 get-text-conditional（自定义/测试桩），退化为普通 GET（200 + 正文）。
method get-text-conditional(Str $url, Str :$if-none-match = ''
                            --> RakuPM::HTTP::ConditionalResponse) {
    assert-online("条件获取 {$url}");
    for @!order -> $name {
        my $be = self!instance($name) // next;
        my $resp = self!with-retry({
            $be.can('get-text-conditional')
                ?? $be.get-text-conditional($url, :if-none-match($if-none-match))
                !! RakuPM::HTTP::ConditionalResponse.new(:status(200), :body($be.get-text($url)))
        });
        return $resp;
    }
    die "所有 HTTP 后端都失败，无法条件获取：$url";
}

# 指数退避重试：第 i 次失败后等 base*2**i 秒（带 ±25% 抖动，避免多进程同步重试），
# 最多 attempts 次；最后一次失败把原异常抛出。
method !with-retry(&op) {
    my $last;
    for ^$!attempts -> $i {
        try {
            my $v := &op();
            return $v;
        }
        $last = $!;
        if $i < $!attempts - 1 {
            my $wait = self!backoff($i);
            my $msg  = $last.message.lines.head;
            note "  · HTTP 请求失败（第 {$i+1}/{$!attempts} 次）：{$msg} —— {$wait}s 后重试";
            sleep $wait;
        }
    }
    $last.throw;
}

method !backoff(Int $i --> Numeric) {
    my $base = $!base-delay * 2 ** $i;
    $base * (0.75 + rand * 0.5)        # ±25% 抖动
}
