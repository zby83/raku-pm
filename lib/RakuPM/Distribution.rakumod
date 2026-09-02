# RakuPM::Distribution — 一个「发行版」的数据模型
#
# 对应 zef 里的 META6.json 概念：一个发行版 = 名字 + 版本 + 作者 + 提供的模块 + 依赖。
# 我们用一个 JSON 文件 (META.json) 来描述它，任何包都要带这个文件。

use JSON::Fast;

unit class RakuPM::Distribution;

has Str  $.name;                 # 发行版名字，如 "RakuPM::JSON"
has Str  $.version;              # 语义化版本，如 "1.2.3"
has Str  $.auth;                 # 作者标识，如 "github:someone"
has Str  $.description = '';     # 一句话描述
has      @.provides;             # 这个发行版「提供」哪些模块（模块名列表）
has      %!depends;              # 依赖：模块名 => 版本约束字符串

# 用构造器把 %depends 接收进来
submethod BUILD(:$!name!, :$!version!, :$!auth = 'unknown',
                :$!description = '', :@provides = [$!name],
                :%depends = {}) {
    @!provides = @provides;
    %!depends   = %depends;
}

# 暴露只读的依赖视图
method depends(--> Hash) { %!depends.clone }

# 完整身份标识，仿 zef 的 Identity：name:ver:auth
method identity(--> Str) {
    "{$!name}:ver<{$!version}>:auth<{$!auth}>"
}

# 检查这个发行版是否「提供」某个模块
method provides-module(Str $mod --> Bool) {
    $mod (elem) @!provides
}

# 从 META.json 文件解析出一个 Distribution
method from-meta-file(IO::Path $path --> RakuPM::Distribution) {
    my %meta = from-json($path.slurp);
    RakuPM::Distribution.new:
        :name(%meta<name>),
        :version(%meta<version>),
        :auth(%meta<auth> // 'unknown'),
        :description(%meta<description> // ''),
        :provides(%meta<provides> // []),
        :depends(%meta<depends> // {});
}

# 序列化成 META.json 内容
method to-meta-json(--> Str) {
    to-json({
        name        => $!name,
        version     => $!version,
        auth        => $!auth,
        description => $!description,
        provides    => @!provides,
        depends     => %!depends,
    }, :sorted-keys);
}
