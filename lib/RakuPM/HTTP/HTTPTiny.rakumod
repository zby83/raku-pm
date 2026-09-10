use RakuPM::HTTP::Backend;
use HTTP::Tiny;

# RakuPM::HTTP::HTTPTiny — 用纯 Raku 的 HTTP::Tiny 发请求（无外部进程依赖）。
#
# 这是 raku-pm 的【兜底】内置 HTTP 后端：默认顺序里排第二（tinyish 优先）。
# 机器上没装 curl 时，tinyish 不可用，本后端仍能发请求。失败（success=False）
# 一律 die，由门面统一重试 / 回退。本地索引文件（非 http(s)）不走这里，由
# Ecosystem 直接用 IO::Path 读取，不进本网络层。
unit class RakuPM::HTTP::HTTPTiny does RakuPM::HTTP::Backend;

has Str      $.proxy    = '';     # 代理 URL，空串=不代理
has Numeric  $.max-time = 120;    # 单次请求超时（秒）

method get-text(Str $url --> Str) {
    my $res = HTTP::Tiny.new(|self!attrs).get($url);
    $res<success> or die "HTTP::Tiny 获取 $url 失败：status={$res<status>}";
    $res<content> ~~ Blob ?? $res<content>.decode('utf-8') !! $res<content>.Str
}

method download(Str $url, IO::Path $dest --> Nil) {
    my $res = HTTP::Tiny.new(|self!attrs).get($url);
    $res<success> or die "HTTP::Tiny 下载 $url 失败：status={$res<status>}";
    if $res<content> ~~ Blob {
        $dest.spurt($res<content>, :bin);
    }
    else {
        $dest.spurt($res<content>.Str);
    }
}

# 条件 GET：带 If-None-Match 请求。HTTP::Tiny 对 304 的 success=False，
# 所以这里直接按 status 判断（200=新内容 / 304=未修改），其它状态抛错触发重试。
method get-text-conditional(Str $url, Str :$if-none-match = ''
                            --> RakuPM::HTTP::ConditionalResponse) {
    my %opt = timeout => $!max-time;
    %opt<proxy> = $!proxy if $!proxy.chars;
    %opt<headers> = { 'If-None-Match' => $if-none-match } if $if-none-match.chars;
    my $res = HTTP::Tiny.new(|%opt).get($url);
    my $status = ($res<status> // 0).Int;
    unless $status == 200 || $status == 304 {
        die "HTTP::Tiny 条件获取 $url 失败：status=$status";
    }
    my $body = $res<content> // '';
    $body = $body ~~ Blob ?? $body.decode('utf-8') !! $body.Str;
    my Str $etag = '';
    if $res<headers> ~~ Associative {
        for $res<headers>.kv -> $k, $v {
            $etag = $v.Str.trim if $k.lc eq 'etag';
        }
    }
    RakuPM::HTTP::ConditionalResponse.new(:$status, :$body, :$etag)
}

method !attrs(--> Hash) {
    my %a = timeout => $!max-time;
    %a<proxy> = $!proxy if $!proxy.chars;     # 代理
    %a
}
