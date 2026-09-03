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

# 从 META 文件解析出一个 Distribution
# 同时支持两种格式：
#   1. 我们的 META.json（provides=Array，depends=平铺 Hash）
#   2. Raku 标准的 META6.json（provides=Hash{name=>path}，depends={runtime:{requires:[...]}}）
method from-meta-file(IO::Path $path --> RakuPM::Distribution) {
    my %meta = from-json($path.slurp);
    RakuPM::Distribution.new:
        :name(%meta<name>),
        :version(%meta<version>),
        :auth(%meta<auth> // 'unknown'),
        :description(%meta<description> // ''),
        :provides(self!normalize-provides(%meta<provides>)),
        :depends(self!normalize-depends(%meta<depends>));
}

# Raku 标准的 META6.json 用同一解析逻辑（顶层字段名一致，只是子结构不同）
method from-meta6-file(IO::Path $path --> RakuPM::Distribution) {
    self.from-meta-file($path);
}

# provides 在两种格式里分别是 Array 与 Hash{name=>path}
method !normalize-provides($p --> List) {
    return () unless $p.defined;
    return $p.keys.List if $p ~~ Hash;
    return @$p.List    if $p ~~ Positional;
    ()
}

# depends 在两种格式里分别是平铺 Hash 与 {runtime:{requires:[...]}}
# 解析 "Module:ver<X.Y+>:auth<...>" 这种带后缀的 require 条目。
method !normalize-depends($d --> Hash) {
    return {} unless $d.defined;

    # META6 风格：runtime.requires 数组
    my @runtime-req;
    if $d ~~ Hash && $d<runtime> ~~ Hash {
        @runtime-req = @($d<runtime><requires> // []);
    }
    if @runtime-req.elems {
        my %h;
        for @runtime-req -> $req {
            my $name = $req;
            my $ver  = '';
            # 解析 "Foo::Bar:ver<1.0+>:auth<...>" 这类带修饰符的 require 条目。
            # 用 :ver<...> 作为锚点（最后一个）切一刀，避免 split(':',2) 把 :: 名字切坏。
            if $req.contains(':ver<') {
                my $i = $req.index(':ver<');
                $name = $req.substr(0, $i);
                $ver  = $req.substr($i + ':ver<'.chars);
                my $gt = $ver.index('>');
                $ver = $ver.substr(0, $gt) if $gt.defined;       # 去尾巴 :auth<...> 等
            }
            elsif $req ~~ /':' \w+ '<' / {
                # 单冒号后接修饰符（:auth<...> / :api<...>），分离
                ($name, $_) = $req.split(':', 2);
            }
            # 否则整体作为名字（可能含 ::，如 IO::Path）
            %h{$name} = $ver eq '' ?? '*' !! $ver;
        }
        return %h;
    }

    # 平铺 Hash 风格（我们的 META.json）
    return $d.Hash if $d ~~ Hash;
    {}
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
