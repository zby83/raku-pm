# RakuPM::Repository::Ecosystem — 远程 JSON 生态仓库
#
# 仿 zef 的 Ecosystem：一个 JSON 索引文件列出了所有发行版的元数据和下载地址。
# 我们这里设计一个简化的索引格式：
#   {
#     "distributions": [
#       { "name":"...", "version":"...", "auth":"...", "provides":[...],
#         "depends":{...}, "url":"https://.../name-version.tar.gz" }
#     ]
#   }
# 实际上我们不需要真的联网下载，这里演示「如何把远端索引解析成可查询的仓库」。

use RakuPM::Distribution;
use RakuPM::Repository;
use JSON::Fast;

unit class RakuPM::Repository::Ecosystem does RakuPM::Repository;

has Str $.index-url is required;
has Str $.index-json = '';      # 缓存下来的索引内容

# 拉取并缓存索引（演示用：如果 index-url 指向本地文件就直接读，否则用 HTTP）
method refresh(--> Nil) {
    if $!index-url.starts-with('http') {
        # 简化：不真正实现 HTTP，留给读者扩展（zef 用 curl/wget 插件）
        die "本教程版暂不联网，请用本地文件作为 index-url";
    }
    $!index-json = $!index-url.IO.slurp;
}

method !rows(--> List) {
    self.refresh unless $!index-json;
    my $data = from-json($!index-json);
    $data<distributions> // []
}

method id(--> Str) { "ecosystem:{$!index-url}" }

method find-providers(Str $module --> List) {
    my @names;
    for self!rows -> $row {
        @names.push($row<name>) if $module (elem) ($row<provides> // []);
    }
    @names.unique.List
}

method all-distributions(--> List) {
    self!rows.map(*<name>).unique.List
}

method available-versions(Str $name --> List) {
    self!rows.grep({ $^r<name> eq $name }).map(*<version>).List
}

# 远程仓库的包不在本地磁盘上，需先下载（本教程版未实现联网）
method source-dir-for(Str $name, Str $version --> IO::Path) {
    IO::Path
}

method fetch-distribution(Str $name, Str $version --> RakuPM::Distribution) {
    for self!rows -> $row {
        if $row<name> eq $name && $row<version> eq $version {
            return RakuPM::Distribution.new:
                :name($row<name>),
                :version($row<version>),
                :auth($row<auth> // 'unknown'),
                :description($row<description> // ''),
                :provides($row<provides> // []),
                :depends($row<depends> // {});
        }
    }
    die "生态 {self.id} 中找不到 $name 版本 $version";
}
