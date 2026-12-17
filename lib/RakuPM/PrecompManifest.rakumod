# RakuPM::PrecompManifest —— 平台预编译包 manifest（T2.3 / §4.2）
#
# 职责：
#   - source_digest / deps_digest / bundle_id 的可复算计算；
#   - 读取、校验（schema / 平台五键 / digest / bundle_id / 文件存在性）；
#   - 原子写（临时目录写完 + manifest 最后落盘 + rename）。
#   Precache 侧有独立读取/校验实现（不依赖 RakuPM 模块），两边共享同一 JSON 契约。

use JSON::Fast;
use nqp;
use RakuPM::Platform;
use RakuPM::Fs;

unit module RakuPM::PrecompManifest;

constant SCHEMA is export = 1;

my sub sha1(Str:D $s --> Str:D) { nqp::sha1($s).lc }

#| 规范化写入 JSON（排序键 + 末尾换行）。
our sub manifest-to-json(%m --> Str:D) is export {
    to-json(%m, :sorted-keys) ~ "\n";
}

#| 递归列出目录下文件（相对路径 / 正斜杠），跳过派生产物与 VCS。
our sub list-source-files(IO::Path $root --> List) is export {
    my @out;
    return @out.List unless $root.defined && $root.d;
    my @skip-dirs = < .precomp .git .hg .svn blib >;
    my @skip-files = < .digest .files.json build.json META.json >;
    my sub walk(IO::Path $dir) {
        for ($dir.dir.sort(*.basename)) -> $e {
            if $e.d {
                next if $e.basename (elem) @skip-dirs;
                walk($e);
            }
            elsif $e.f {
                next if $e.basename (elem) @skip-files;
                @out.push: $e.relative($root).Str.subst('\\', '/', :g);
            }
        }
    }
    walk($root);
    @out.sort.List;
}

#| 源摘要：对 (相对路径, 文件内容 sha1) 排序清单再 sha1；返回 "sha1:<hex>"。
our sub source-digest(IO::Path $root --> Str:D) is export {
    my $acc = '';
    for list-source-files($root) -> $rel {
        my $txt = '';
        try { $txt = $root.add($rel).slurp(:enc('utf8')) };
        $acc ~= $rel ~ "\0" ~ sha1($txt) ~ "\n";
    }
    'sha1:' ~ sha1($acc);
}

#| 依赖摘要：基于安装 resolve 后的依赖列表；元素可为 Hash(name/version/digest) 或 Str。
our sub deps-digest(@deps --> Str:D) is export {
    my @norm = @deps.map(-> $d {
        if $d ~~ Associative {
            %( name => ($d<name> // '').Str, version => ($d<version> // '').Str,
               digest => ($d<digest> // '').Str )
        }
        else {
            %( name => $d.Str, version => '', digest => '' )
        }
    }).sort({ $^a<name> cmp $^b<name> || $^a<version> cmp $^b<version> || $^a<digest> cmp $^b<digest> });
    'sha1:' ~ sha1(to-json(@norm, :sorted-keys));
}

#| bundle_id：manifest 事实字段的稳定摘要（可复算，变更任一关键字段即变化）。
our sub bundle-id(%m --> Str:D) is export {
    my %plat = %m<platform> // %();
    my %facts = %(
        schema         => (%m<schema> // 0).Int,
        package        => (%m<package> // '').Str,
        version        => (%m<version> // '').Str,
        auth           => (%m<auth> // '').Str,
        platform       => %( raku => (%plat<raku> // '').Str, moar => (%plat<moar> // '').Str,
                             backend => (%plat<backend> // '').Str, os => (%plat<os> // '').Str,
                             arch => (%plat<arch> // '').Str, tag => (%plat<tag> // '').Str ),
        source_digest  => (%m<source_digest> // '').Str,
        deps_digest    => (%m<deps_digest> // '').Str,
        entry          => (%m<entry> // '').Str,
        mode           => (%m<mode> // 'eval').Str,
        preload        => @(%m<preload> // ()).map(*.Str).List,
        isolation      => (%m<isolation> // 'auto').Str,
        provides       => (%m<provides> // %()).Hash,
        bins           => @(%m<bins> // ()).List,
    );
    # profiles 仅在非空时纳入摘要：无 profiles 的旧 manifest bundle_id 保持不变。
    my $prof = %m<profiles>;
    %facts<profiles> = $prof.Hash if $prof ~~ Hash && $prof.elems;
    'sha1:' ~ sha1(to-json(%facts, :sorted-keys));
}

#| 构造标准 manifest（自动补 bundle_id / schema / created_at / platform.tag）。
our sub build-manifest(
    Str :$package!, Str :$version!, Str :$auth = 'unknown',
    Hash :$platform!, Str :$install-root!, Str :$source-digest!, Str :$deps-digest!,
    Str :$entry = '', Str :$mode = 'eval', :@preload = (), Str :$isolation = 'auto',
    Hash :$provides = {}, :@bins = (), Hash :$profiles = {}, Str :$precomp-include = '',
    Str :$created-at = '', Bool :$precomp-ok = True, Str :$precomp-error = ''
    --> Hash
) is export {
    my %plat = $platform;
    %plat<tag> = precomp-platform-tag(%plat) unless (%plat<tag> // '').chars;
    my %m = %(
        schema       => SCHEMA,
        package      => $package,
        version      => $version,
        auth         => $auth,
        platform     => %plat,
        install_root => $install-root,
        source_digest => $source-digest,
        deps_digest   => $deps-digest,
        entry        => $entry,
        mode         => $mode,
        preload      => @preload.map(*.Str).List,
        isolation    => $isolation,
        provides     => $provides,
        bins         => @bins,
        created_at   => $created-at.chars ?? $created-at !! DateTime.now.Str,
    );
    %m<precomp_include> = $precomp-include if $precomp-include.chars;
    %m<profiles> = $profiles if $profiles.elems;
    %m<precomp_ok> = $precomp-ok ?? True !! False;
    %m<precomp_error> = $precomp-error if $precomp-error.chars;
    %m<bundle_id> = bundle-id(%m);
    %m;
}

#| 校验 manifest。返回 %(ok, reason, mismatches)。可只做结构/平台校验，
#| 也可给 :$source-digest/:%platform/:$deps-digest 做环境比对，或 :$bundle-dir 查文件。
our sub validate-manifest(
    %m,
    Hash :$platform,
    Str :$source-digest,
    Str :$deps-digest,
    IO::Path :$bundle-dir,
    Bool :$check-files = True
    --> Hash
) is export {
    my @mis;
    my sub bad(Str $reason) { return %( ok => False, reason => $reason, mismatches => @mis.List ) };

    unless %m ~~ Hash && %m.elems {
        return bad('manifest 为空或不是对象');
    }
    return bad('schema 不是 1') unless (%m<schema> // 0) ~~ Int && %m<schema> == SCHEMA;
    for <package version auth bundle_id source_digest deps_digest> -> $k {
        unless (%m{$k} // '') ~~ Str && (%m{$k} // '').chars {
            @mis.push("缺少字段 {$k}");
        }
    }
    my %p = %m<platform> // %();
    unless %p ~~ Hash {
        @mis.push('platform 不是对象');
        return bad(@mis.join('；'));
    }
    for <raku moar backend os arch tag> -> $k {
        @mis.push("platform.{$k} 缺失") unless (%p{$k} // '').Str.chars;
    }
    if @mis.elems { return bad(@mis.join('；')) }

    # bundle_id 可复算
    my $calc = bundle-id(%m);
    @mis.push("bundle_id 不匹配（manifest={%m<bundle_id>}，复算={$calc}）")
        unless $calc eq %m<bundle_id>.Str;

    # 平台五键 + tag
    if $platform.defined {
        my %cur = $platform;
        for <raku moar backend os arch> -> $k {
            my $mv = (%p{$k} // '').Str;
            my $cv = (%cur{$k} // '').Str;
            @mis.push("平台 {$k} 不匹配（manifest={$mv}，当前={$cv}）") unless $mv eq $cv;
        }
        my $mtag = (%p<tag> // '').Str;
        my $ctag = precomp-platform-tag(%cur);
        @mis.push("平台 tag 不匹配（manifest={$mtag}，当前={$ctag}）") unless $mtag eq $ctag;
    }
    if $source-digest.defined && $source-digest.chars {
        @mis.push('source_digest 不匹配')
            unless %m<source_digest>.Str eq $source-digest;
    }
    if $deps-digest.defined && $deps-digest.chars {
        @mis.push('deps_digest 不匹配')
            unless %m<deps_digest>.Str eq $deps-digest;
    }
    if @mis.elems { return bad(@mis.join('；')) }

    # 可选 semantic profiles（Rakuish/P0）：adapter 必须在 provides 中，match 为声明式 argv 模式
    if (%m<profiles> // Nil).defined {
        my $profs = %m<profiles>;
        if !($profs ~~ Hash) {
            @mis.push('profiles 不是对象');
        }
        else {
            my %prov-keys = (%m<provides> // %()).Hash;
            for $profs.kv -> $pn, $p {
                unless $p ~~ Hash {
                    @mis.push("profile {$pn} 不是对象");
                    next;
                }
                my $ad = $p<adapter>;
                if !($ad ~~ Hash && ($ad<module> // '') ~~ Str && ($ad<module> // '').chars
                   && ($ad<handler> // '') ~~ Str && ($ad<handler> // '').match(/^ <[A..Z a..z _]> <[A..Z a..z 0..9 _ -]>* $/)) {
                    @mis.push("profile {$pn} adapter 非法");
                }
                elsif !(%prov-keys{$ad<module>}:exists) {
                    @mis.push("profile {$pn} adapter 模块 {$ad<module>} 不在 provides 中");
                }
                @mis.push("profile {$pn} protocol 必须为 1")
                    unless ($p<protocol> // 1) ~~ Int && ($p<protocol> // 1) == 1;
                my $iso = ($p<isolation> // 'auto').Str;
                @mis.push("profile {$pn} isolation 非法：{$iso}")
                    unless $iso (elem) <auto shared recycled isolated>;
                my $match = $p<match>;
                if !($match ~~ Hash && ($match<argv> // Nil) ~~ Positional && ($match<argv> // ()).elems) {
                    @mis.push("profile {$pn} 缺 match.argv 模式");
                }
                else {
                    for @($match<argv>) -> $pat {
                        unless $pat ~~ Str || ($pat ~~ Hash && ($pat<bind> // '') ~~ Str && ($pat<bind> // '').chars) {
                            @mis.push("profile {$pn} match.argv 元素须为字符串或 bind 描述符");
                        }
                    }
                }
            }
        }
    }
    if @mis.elems { return bad(@mis.join('；')) }

    # 预编译成功标记 / 文件存在性
    if (%m<precomp_ok> // True) == False {
        return bad('bundle 无预编译产物（precomp_ok=false）：' ~ (%m<precomp_error> // '编译失败'));
    }
    if $check-files && $bundle-dir.defined {
        unless $bundle-dir.d && $bundle-dir.add('manifest.json').f {
            @mis.push('bundle 目录或 manifest.json 缺失');
        }
        my %prov = (%m<provides> // %());
        for %prov.kv -> $mod, $info {
            my $pc = (($info ~~ Hash ?? ($info<precomp> // '') !! '')).Str;
            if !$pc.chars || !$bundle-dir.add($pc).f {
                @mis.push("提供模块 {$mod} 的 precomp 文件缺失：{$pc}");
            }
        }
    }
    return bad(@mis.join('；')) if @mis.elems;
    %( ok => True, reason => '', mismatches => () );
}

#| 原子写 manifest（tmp 文件 + rename）。
our sub write-manifest-atomic(IO::Path $path, %m --> Nil) is export {
    mkdir-p($path.parent);
    my $tmp = $path.parent.add($path.basename ~ ".tmp-{$*PID}-" ~ (now * 1000000).Int);
    $tmp.spurt(manifest-to-json(%m), :enc('utf8'));
    try $path.unlink if $path.e;
    $tmp.rename($path) or die "manifest 原子落盘失败：{$path}";
}

#| 读取 manifest（失败返回 Nil）。
our sub read-manifest(IO::Path $path --> Hash) is export {
    return Nil unless $path.defined && $path.f;
    my $j = try from-json($path.slurp(:enc('utf8')));
    return $j if $j.defined && $j ~~ Hash;
    Nil;
}

#| 由 manifest 关键字段得出稳定 bundle 目录名：<pkg>-<ver>-<src-digest8>。
our sub bundle-dir-name(%m --> Str:D) is export {
    my $pkg = (%m<package> // 'pkg').Str.subst(/<-[\w.-]>/, '-', :g);
    my $ver = (%m<version> // '0').Str.subst(/<-[\w.+-]>/, '-', :g);
    my $sd = (%m<source_digest> // '').Str;
    $sd = $sd.subst(/^ 'sha1:'/, '');
    my $d8 = $sd.substr(0, 8);
    $d8 = '00000000' unless $d8.chars;
    "{$pkg}-{$ver}-{$d8}";
}

#| bundle 根：<prefix>/precomp/<platform.tag>/<pkg>-<ver>-<src8>/。
our sub bundle-dir(IO::Path $prefix, %m --> IO::Path) is export {
    my $tag = precomp-platform-tag(%m<platform> // %());
    $prefix.add('precomp').add($tag).add(bundle-dir-name(%m));
}
