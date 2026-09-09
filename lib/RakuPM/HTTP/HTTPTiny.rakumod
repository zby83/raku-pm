use RakuPM::HTTP::Backend;
use HTTP::Tiny;

# RakuPM::HTTP::HTTPTiny — 用纯 Raku 的 HTTP::Tiny 发请求（无外部进程依赖）。
#
# 作为 curl 失败时的兜底后端；也适合无法拿到 curl 的受限环境。注意 HTTP::Tiny
# 对 file:// 支持有限，本地索引测试仍以 curl 为主。失败（success=False）一律 die，
# 由门面统一重试 / 回退。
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

method !attrs(--> Hash) {
    my %a = timeout => $!max-time;
    %a<proxy> = $!proxy if $!proxy.chars;     # 代理
    %a
}
