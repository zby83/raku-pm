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
has      @.native-libs;          # 非 Raku 的本地库依赖（zef 用 :from<native> 标记）
has      @.resources;            # 随包分发的资源文件（%?RESOURCES 取的那批）
                                 # 常见用途：native 库放在 resources/libraries/ 下
has Str  $.builder = '';         # META6 "builder" 字段（Distribution::Builder::* 类名）
                                 # 空串 = 没声明（可能走 Legacy Build.pm 路径）
has      %!build-depends;        # build-depends：构建阶段才需要的包（如 MakeFromJSON）

# 用构造器把 %depends / @native-libs / @resources 接收进来
submethod BUILD(:$!name!, :$!version!, :$!auth = 'unknown',
                :$!description = '', :@provides = [$!name],
                :%depends = {}, :@!native-libs = (), :@!resources = (),
                :$!builder = '', :%build-depends = {}) {
    @!provides    = @provides;
    %!depends     = %depends;
    %!build-depends = %build-depends;
    # 注意：@!native-libs 与 @!resources 用 :@!xxx 直接绑到属性上，
    # 所以这里不能再写一遍 `@!resources = @resources` —— 没有 @resources 这个变量。
}

# 暴露只读的依赖视图
method depends(--> Hash) { %!depends.clone }

# 构建依赖的只读视图（shape 与 depends 相同：模块名 => 约束串）
method build-depends(--> Hash) { %!build-depends.clone }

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
    # 注意：用普通 scalar 中转再赋值给 Hash/Array，不要直接写
    #   my (%dep, @native) = ...
    # Raku 在「同一声明里混合 Hash 和 Array 解构」时遇到 Array 字面量会把它
    # 当作 hash initializer 的特殊元素，触发 "Odd number of elements"。
    my ($dep-hash, $native-list) = self!normalize-depends(%meta<depends> // {});
    RakuPM::Distribution.new:
        :name(%meta<name>),
        :version(%meta<version>),
        :auth(self!normalize-auth(%meta<auth>)),
        :description(%meta<description> // ''),
        :provides(self!normalize-provides(%meta<provides>)),
        :depends($dep-hash),
        :native-libs($native-list),
        :resources(self!normalize-resources(%meta<resources>)),
        :builder(%meta<builder> // ''),
        :build-depends(self!normalize-build-depends(%meta<build-depends> // {}));
}

# auth 在 META6 规范里是字符串，但生态里确实有包把它写成了数组 ——
# 大多是照抄 authors 的格式（"auth": ["zef:someone"]）。
# 直接把字段塞给 Str 类型的 $.auth 会在构造时炸：
#   Type check failed in assignment to $!auth; expected Str but got Array
# 一个字段的写法偏差不该让整个包解析不出来，所以这里归一成字符串：
#   Str        → 原样（trim）
#   Positional → 取第一个非空元素（数组形态）
#   Hash       → 取第一个非空键
#   缺失/空    → 'unknown'
method !normalize-auth($a --> Str) {
    my $s = do given $a {
        when !.defined  { '' }
        when Str        { $_ }
        when Positional { (.map(*.Str).first({ .chars }) // '') }
        when Hash       { (.keys.first({ .chars }) // '') }
        default         { .Str }
    };
    ($s.defined && $s.trim.chars) ?? $s.trim !! 'unknown'
}

# resources 在 META6.json 里多数是数组（["data.txt", "libraries/libfoo.so"]），
# 也有写成 Hash 的（{"libraries/libfoo.so": "..."}）。两种都要认：
# 数组直接取元素，Hash 取键 —— 我们要的只是「有哪些资源」这个清单。
method !normalize-resources($r --> List) {
    return () unless $r.defined;
    return $r.keys.sort.List       if $r ~~ Hash;
    return $r.map(*.Str).sort.List if $r ~~ Positional;
    ()                              # 其他形态（字符串、数字）当没有，别让整个解析挂掉
}

# Raku 标准的 META6.json 用同一解析逻辑（顶层字段名一致，只是子结构不同）
method from-meta6-file(IO::Path $path --> RakuPM::Distribution) {
    self.from-meta-file($path);
}

# build-depends（构建阶段依赖）归一化。真实生态的写法：
#   - 数组（主流）：["Distribution::Builder::MakeFromJSON:ver<...>"]
#   - 平铺 Hash：  { "LibraryMake" => "0.1+" }
#   - 分阶段 Hash：{ build => { requires => [...] } }（与 depends 的 phases 同构，
#     但这里取的是 build 相而不是 runtime 相）
# 复用 !normalize-depends 做元素级解析（含 :from<native> 剔除），只是先展开外层。
method !normalize-build-depends($d --> Hash) {
    return {} unless $d.defined;
    my $v = $d;
    if $d ~~ Hash && ($d<build> ~~ Hash || $d<runtime> ~~ Hash) {
        # 分阶段结构：build 相优先，没有就退回 runtime 相
        my $phase = $d<build> ~~ Hash ?? $d<build> !! $d<runtime>;
        $v = $phase<requires> // [];
    }
    self!normalize-depends($v)[0]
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
# 返回 (raku-deps-hash, native-libs-list)：
#   · :from<native> 这类 phaser 表示「需要本地库，不是 Raku 包」，
#     我们不替用户装（也无能为力），只收集到 native-libs 列表里在安装时提示；
#   · 其他 phaser（:build<cake>、:api<>、:test<> 等）属于配置信息，
#     直接忽略（不影响名字与版本解析）。
method !normalize-depends($d --> List) {
    return ({}, []) unless $d.defined;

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
            return (%h, []) if %h.elems;
        }
    }
    elsif $d ~~ Positional {
        @reqs = @$d;
    }
    else {
        @reqs = [$d.Str];
    }

    my %h;
    my @native;
    for @reqs -> $req {
        if $req ~~ Hash {
            my $n = $req<name> // $req<module> // next;
            if self!is-native-phaser($req<from> // '') {
                @native.push: $n;
            }
            else {
                %h{$n} = self!constraint-from($req<ver> // $req<version> // '*');
            }
        }
        else {
            my ($n, $c, $kind) = self!parse-req-str($req.Str);
            if $kind eq 'native' {
                @native.push: $n;
            }
            else {
                %h{$n} = $c;
            }
        }
    }
    (%h, @native)
}

# :from<native> 是 zef 用来标记「本地库依赖」的 phaser。
# 一般出现在 require 串里（Module:from<native>）或独立 from 字段里。
method !is-native-phaser($from --> Bool) {
    return False unless $from.defined;
    # 容许多种写法：'native'、'<native>'、':from<native>'（前面可能带冒号）。
    # `?` 把 Match 强制成 Bool。
    return ?($from ~~ /^ ':?from<'? 'native' '>'? $/);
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

# 解析 zef 风格的**安装规格串**，是 identity() 的逆操作：
#
#   Foo::Bar                                   → 不指定版本
#   Foo::Bar:ver<1.2.3>                        → 精确 1.2.3
#   Foo::Bar:ver<1.2.3+>                       → 至少 1.2.3（zef 的 + 后缀）
#   Foo::Bar:ver<1.2.3>:auth<zef:someone>      → 版本 + 作者
#   Foo::Bar:ver<1.2.3>:auth<zef:x>:api<1>     → 再加 api
#   Foo::Bar@1.2.3                             → @ 简写，等价于 :ver<1.2.3>
#
# 返回 %( module, ver, auth, api )，没写的字段是空串。
#
# 与 !parse-req-str 的区别：那个是给【依赖串】用的（要判 :from<native>），
# 这个是给【命令行】用的（用户明确指定装哪个），所以不认 :from<>。
# 同样用逐字符扫描，避开 Raku 正则在多个冒号上的回溯怪癖。
method parse-spec(Str $spec --> Hash) {
    my $s = $spec.trim;

    # @ 简写先归一成 :ver<>，后面走同一条路
    if $s ~~ /^ ( <-[@]>+ ) '@' ( <-[@]>+ ) $ / {
        $s = $0.Str ~ ':ver<' ~ $1.Str ~ '>';
    }

    my %out = module => $s, ver => '', auth => '', api => '';
    my $i = 0;
    while $i < $s.chars {
        if $s.substr($i, 1) eq ':' {
            my $p    = $i + 1;
            my $word = '';
            while $p < $s.chars && $s.substr($p, 1) ~~ /<alnum>/ {
                $word ~= $s.substr($p, 1);
                $p++;
            }
            # 必须是 :word<...> 才算 phaser；模块名里的 :: 不带 < 所以不会被误伤
            if $word.chars && $p < $s.chars && $s.substr($p, 1) eq '<' {
                %out<module> = $s.substr(0, $i) if %out<ver>.chars == 0
                                                && %out<auth>.chars == 0
                                                && %out<api>.chars == 0;
                my $e = $s.index('>', $p + 1);
                my $val = $e.defined ?? $s.substr($p + 1, $e - $p - 1) !! '';
                %out{$word} = $val if $word eq 'ver' | 'auth' | 'api';
                $i = $e.defined ?? $e + 1 !! $s.chars;
                next;
            }
        }
        $i++;
    }
    %out<module> .= trim;
    %out
}

# 从 "Foo::Bar:ver<1.0+>:auth<zef:x>" 这类 require 字符串里
# 解析出 (name, ver, kind)。kind 是 'raku'（默认）或 'native'。
# 用逐字符扫描而非正则回溯，避免 Raku 正则对「较早冒号失败后再回溯到更后的冒号」
# 的已知怪异行为。
# 识别这些 phaser：
#   :ver<x>     版本约束
#   :auth<x>    作者标识
#   :from<...>  「提供方式」，from<native> 表示「非 Raku，是本地系统库」（最关键）
#   :api<x>     API 版本（配置）
#   :build<...> 构建器（配置）
#   :test<...>  测试器（配置）
#   :repo<...>  仓库源（配置）
# 出现 :from<native> 时把这条依赖标记为 native，名字仍然取。
method !parse-req-str(Str $s --> List) {
    my $ver  = '*';
    my $name = $s;
    my $kind = 'raku';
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
                elsif $word eq 'from' {
                    # 读取 from<...> 里的内容；native 是关键值
                    my $open  = $s.substr($p, 1);
                    my $close = $open eq '<' ?? '>' !! ')';
                    my $e = $s.index($close, $p + 1);
                    if $e.defined {
                        my $val = $s.substr($p + 1, $e - $p - 1);
                        $kind = 'native' if $val.lc eq 'native';
                    }
                }
                # 其他 phaser（auth/api/build/test/repo）只用于信息展示，忽略
                last;
            }
        }
        $i++;
    }
    ($name.trim, $ver, $kind)
}

# 公开封装：供 RakuPM::Repository::Ecosystem 等外部在「不落地 META 文件」
# 的情况下，直接把生态索引里的 depends 字段归一化成标准 Hash。
# 只返回 raku 依赖（隐藏 native-libs 的存在）；如果调用方需要原生库列表，
# 用 normalize-dependencies-and-native-libs。
method normalize-dependencies($d --> Hash) {
    return self!normalize-depends($d)[0]
}

# 同时返回 raku 依赖与本地库列表。Ecosystem 等生产代码应使用此方法。
method normalize-dependencies-and-native-libs($d --> List) {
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
