# RakuPM::HTTP::Backend — HTTP 客户端插件接口。
#
# 任何想接入 raku-pm 网络层的实现都 `does` 这个 role：
#   · get-text($url, *%opts --> Str)        拉取文本（如生态索引 JSON）
#   · download($url, $dest, *%opts --> Nil) 下载二进制到本地文件
#
# %opts 约定键：:proxy(Str)、:max-time(Numeric 秒)。
# 约定：失败一律 die，由 RakuPM::HTTP 门面统一做重试/退避与多后端回退。
#
# 内置实现见同目录的 Curl.rakumod / HTTPTiny.rakumod；用户也可在代码里
# `RakuPM::HTTP.register-backend('myclient', MyClient)` 注册自己的实现。
unit role RakuPM::HTTP::Backend;
    method get-text(Str $url, *%opts --> Str) { ... }
    method download(Str $url, IO::Path $dest, *%opts --> Nil) { ... }
