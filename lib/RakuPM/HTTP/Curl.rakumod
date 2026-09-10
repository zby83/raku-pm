use RakuPM::HTTP::Backend;

# RakuPM::HTTP::Curl — 用系统 curl 外部进程发请求。
#
# 选它的理由：TLS 兼容性最好（zef 的 curl/wget 插件也是这个思路），且原生支持
# file:// 协议（本地索引测试直接复用，不依赖网络）。失败（非零退出码）一律 die，
# 由门面统一重试 / 回退到下一个后端。
unit class RakuPM::HTTP::Curl does RakuPM::HTTP::Backend;

has Str      $.proxy    = '';     # 代理 URL，空串=不代理
has Numeric  $.max-time = 120;    # 单次请求超时（秒）

method get-text(Str $url --> Str) {
    my $proc = run(self!curl-exe, |self!curl-base-args, $url, :out, :err);
    $proc.exitcode == 0
        or die "curl 获取 $url 失败（exit={$proc.exitcode}）：{$proc.err.slurp(:close)}";
    $proc.out.slurp(:close)
}

method download(Str $url, IO::Path $dest --> Nil) {
    my $proc = run(self!curl-exe, |self!curl-base-args, '-o', $dest.Str, $url,
                   :out, :err);
    $proc.exitcode == 0
        or die "curl 下载 $url 失败（exit={$proc.exitcode}）：{$proc.err.slurp(:close)}";
}

# 条件 GET：带 If-None-Match 请求，远端未变回 304（body 空），变了回 200 + 正文。
# 用 -D 把响应头落临时文件解析 status / ETag；-f 让 4xx/5xx 以非零退出触发重试。
method get-text-conditional(Str $url, Str :$if-none-match = ''
                            --> RakuPM::HTTP::ConditionalResponse) {
    my $hdr = ($*TMPDIR // '.'.IO).add("rakupm-hdr-{$*PID}-{now.Int}");
    my @a = '-sSL', '-f', '--max-time', ~$!max-time, '-D', $hdr.Str;
    @a.push: '-H', "If-None-Match: $if-none-match" if $if-none-match.chars;
    @a.push: '-x', $!proxy if $!proxy.chars;
    my $proc = run(self!curl-exe, |@a, $url, :out, :err);
    my $err = $proc.err.slurp(:close);
    unless $proc.exitcode == 0 {
        $hdr.unlink if $hdr.e;
        die "curl 条件获取 $url 失败（exit={$proc.exitcode}）：{$err}";
    }
    my $body = ($proc.out.slurp(:close) // '').Str;
    my Int $status = 200;
    my Str $etag   = '';
    if $hdr.e {
        my $h = $hdr.slurp(:close);
        $status = +$0 if $h ~~ / 'HTTP/' \S+ \s+ (\d+) \s+ /;
        $etag   = ~$0.trim if $h ~~ / :i 'etag:' \s* (<-[\r\n]>+) /;
        $hdr.unlink;
    }
    RakuPM::HTTP::ConditionalResponse.new(:$status, :$body, :$etag)
}

method !curl-base-args(--> List) {
    my @a = '-sSL', '--max-time', ~$!max-time;
    @a.push: '-x', $!proxy if $!proxy.chars;     # 代理
    @a
}

# 找一个可用的 curl（Windows 上优先用 Git 自带的 curl，TLS 证书最全）
method !curl-exe(--> Str) {
    return %*ENV<RAKUPM_CURL> if %*ENV<RAKUPM_CURL>.defined;   # 允许用户显式指定（非标准路径/别名）
    for 'curl',
        'C:/Program Files/Git/usr/bin/curl.exe',
        'C:/Program Files (x86)/Git/usr/bin/curl.exe' -> $c {
        return $c if $c eq 'curl' || $c.IO.e;
    }
    'curl'
}
