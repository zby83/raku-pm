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

# depends 在真实生态里形态多样，统一归一化成 {模块名 => 约束字符串}：
#   - 平铺 Hash：        { "Foo::Bar" => "1.0" }
#   - META6 结构：       { runtime => { requires => [...] }, build => {...}, test => {...} }
#   - 纯数组：           [ "MIME::Base64", "Foo::Bar:ver<1.0+>:auth<zef:x>" ]
#   - 数组内 Hash 元素：  [ { :name<X>, :ver<1.0>, :auth<...> } ]
# 约束字符串支持 "1.0" / ">=1.0" / "0.2+"（at-least）等写法。
method !normalize-depends($d --> Hash) {
    return {} unless $d.defined;

    my @reqs;
    if $d ~~ Hash {
        # META6 分阶段依赖：安装时只关心 runtime.requires（构建/测试依赖留给测试阶段）。
        if $d<runtime> ~~ Hash {
            @reqs.append: |@($d<runtime><requires> // []);
        }
        # 若不是分阶段结构，则当作「平铺 Hash：模块 => 约束」
        if @reqs.elems == 0 {
            my %h;
            for $d.kv -> $k, $v {
                next if $k eq 'runtime' | 'build' | 'test';
                %h{$k} = self!constraint-from($v);
            }
            return %h if %h.elems;
        }
    }
    elsif $d ~~ Positional {
        @reqs = @$d;
    }
    else {
        @reqs = [$d.Str];
    }

    my %h;
    for @reqs -> $req {
        if $req ~~ Hash {
            my $n = $req<name> // $req<module> // next;
            %h{$n} = self!constraint-from($req<ver> // $req<version> // '*');
        }
        else {
            my ($n, $c) = self!parse-req-str($req.Str);
            %h{$n} = $c;
        }
    }
    %h
}

# 把约束值归一成字符串（处理 * / Str / {ver,auth} Hash 三种形态）
method !constraint-from($v --> Str) {
    return '*' unless $v.defined;
    return '*' if $v eq '*' || $v eq '';
    return $v.Str if $v ~~ Str;
    if $v ~~ Hash {
        return ($v<ver> // '*').Str;
    }
    $v.Str
}

# 从 "Foo::Bar:ver<1.0+>:auth<zef:x>" 这类 require 字符串里
# 解析出 (模块名, 版本约束)。
# 做法：扫描第一个「修饰符」——冒号后跟一个单词（ver/auth/api…），
# 单词后紧跟 < 或 (。名字取修饰符之前的部分，ver 取 :ver<...> 里的内容。
# 用逐字符扫描而非正则回溯，避免 Raku 正则对「较早冒号失败后再回溯到更后的冒号」
# 的已知怪异行为。
method !parse-req-str(Str $s --> List) {
    my $ver  = '*';
    my $name = $s;
    my $i = 0;
    while $i < $s.chars {
        if $s.substr($i, 1) eq ':' {
            my $p = $i + 1;
            my $word = '';
            while $p < $s.chars && $s.substr($p, 1) ~~ /<alnum>/ {
                $word ~= $s.substr($p, 1);
                $p++;
            }
            if $word.chars && $p < $s.chars
               && ($s.substr($p, 1) eq '<' || $s.substr($p, 1) eq '(') {
                $name = $s.substr(0, $i);
                if $word eq 'ver' {
                    my $open  = $s.substr($p, 1);
                    my $close = $open eq '<' ?? '>' !! ')';
                    my $e = $s.index($close, $p + 1);
                    $ver = $s.substr($p + 1, $e - $p - 1) if $e.defined;
                }
                last;
            }
        }
        $i++;
    }
    ($name.trim, $ver)
}

# 公开封装：供 RakuPM::Repository::Ecosystem 等外部在「不落地 META 文件」
# 的情况下，直接把生态索引里的 depends 字段归一化成标准 Hash。
method normalize-dependencies($d --> Hash) {
    self!normalize-depends($d)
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
