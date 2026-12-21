# RakuPM::Precomp —— 安装期平台预编译 runner + bundle 生命周期（T2.2–T2.4）
#
# 流程（§5.1）：
#   plan-precomp  → 自动/全量/不预编译确定模块清单（auto 可用 Reku reach 圈定启动闭包）
#   generate-bundle → 临时目录复制源码并预编译 → manifest 最后落盘 → 原子 rename 到
#                     <prefix>/precomp/<platform.tag>/<pkg>-<ver>-<src8>/
#   失败只记 warning 并写 precomp_ok=false 的 manifest，绝不阻断安装。

use JSON::Fast;
use RakuPM::Fs;
use RakuPM::Platform;
use RakuPM::PrecompManifest;
use RakuPM::Reku;

unit module RakuPM::Precomp;

#| 从 META6.json 取 raku-pm.precache 扩展（缺失返回空 Hash）。
our sub precache-extension(%meta --> Hash) is export {
    my $ext = %meta<raku-pm>;
    return %() unless $ext ~~ Hash;
    my $pc = $ext<precache>;
    return %() unless $pc ~~ Hash;
    $pc;
}

#| 规范化 provides：返回 module => source 路径（相对包根、正斜杠）。
our sub normalize-provides(%meta --> Hash) is export {
    my %out;
    my $p = %meta<provides>;
    if $p ~~ Hash {
        for $p.kv -> $mod, $path {
            my $s = ($path ~~ Hash ?? ($path<file> // $path<source> // '') !! $path).Str;
            $s = $s.subst('\\', '/', :g);
            %out{$mod.Str} = $s if $s.chars;
        }
    }
    elsif $p ~~ Positional {
        for @$p -> $mod {
            %out{$mod.Str} = '';
        }
    }
    %out;
}

#| 规范化 bins：[{name, source}]。
our sub normalize-bins(%meta --> List) is export {
    my @out;
    for @(%meta<bin> // ()) -> $b {
        my $src = $b.Str.subst('\\', '/', :g);
        my $name = $src.split('/')[*-1];
        $name = $name.subst(/ '.' (raku|rakumod) $/, '');
        @out.push: %( name => $name, source => $src );
    }
    @out.List;
}

#| 依赖摘要输入：解析 META6 depends / 已安装 ledger 条目。
our sub deps-list-for(%meta, @installed = () --> List) is export {
    my @names;
    my $dep = %meta<depends>;
    my @req;
    if $dep ~~ Hash {
        @req = @($dep<runtime><requires> // $dep<requires> // ());
    }
    elsif $dep ~~ Positional {
        @req = @$dep;
    }
    for @req -> $r {
        my $n = $r.Str;
        $n = $n.subst(/':' .* $/, '') if $n.contains(':ver<') || $n.contains(':auth<') || $n.contains(':api<');
        @names.push($n) if $n.chars;
    }
    my @out;
    for @names.unique.sort -> $n {
        my $hit = @installed.first({ ($_<provides> // ()) ~~ Positional
                                      && ($n (elem) @($_<provides>)) });
        if $hit.defined {
            @out.push: %( name => ($hit<name> // $n), version => ($hit<version> // ''),
                          digest => ($hit<digest> // '') );
        }
        else {
            @out.push: %( name => $n, version => '', digest => '' );
        }
    }
    @out.List;
}

#| 预编译计划（mode auto/all/none）。返回 %(modules, entry, mode, isolation, preload, warnings)。
our sub plan-precomp(IO::Path $store-dir, %meta, Str :$mode = 'auto', :$reku --> Hash) is export {
    my %prov = normalize-provides(%meta);
    my %ext = precache-extension(%meta);
    my Str $req-mode = %ext<mode> // 'eval';
    my Str $entry = (%ext<entry> // '').Str.subst('\\', '/', :g);
    my @preload = @(%ext<preload> // ()).map(*.Str).List;
    my Str $isolation = (%ext<isolation> // 'auto').Str;
    my @warnings;
    my Str $eff = $mode.lc;
    $eff = 'auto' unless $eff (elem) <auto all none>;

    # entry 约束：存在且在本包 provides 或 bins 范围内
    if $entry.chars {
        my $ok-path = $store-dir.add($entry).f;
        my @bin-src = normalize-bins(%meta).map(*<source>);
        my $in-range = (%prov.values.first({ $_ eq $entry }).defined)
                    || ($entry (elem) @bin-src);
        unless $ok-path && $in-range {
            @warnings.push: "raku-pm.precache.entry 无效（{$entry}）：须存在且位于本包 provides 或 bin 范围内，已忽略";
            $entry = '';
        }
    }

    my @modules;
    if $eff eq 'none' {
        @modules = ();
    }
    elsif $eff eq 'all' {
        @modules = %prov.keys.sort.List;
    }
    else {
        # auto：有 entry/preload → Reku reach 圈定启动闭包；否则 provides
        if $entry.chars || @preload.elems {
            my @closed;
            if $entry.chars {
                my $r = $reku // RakuPM::Reku.new;
                if $r.available && $r.compatible-version($r.version) {
                    my %reach = $r.reach($store-dir, :entry($entry), :mode($req-mode));
                    if (%reach<confidence> // '') eq 'certain'
                       && (%reach<reachable_modules> // ()) ~~ Positional {
                        @closed = %reach<reachable_modules>.map(*.Str).List;
                    }
                    elsif %reach<error>.defined {
                        @warnings.push: "Reku reach 不可用：{%reach<error>}，退化为 preload/provides";
                    }
                    else {
                        @warnings.push: "Reku reach 置信度不足（{%reach<confidence> // '?'}），退化为 preload/provides";
                    }
                }
                else {
                    @warnings.push: 'Reku 1.6+ 不可用，退化为 preload/provides';
                }
            }
            @modules = @closed.elems ?? @closed !! (@preload.elems ?? %prov.keys.sort.List !! @closed);
            @modules = @preload.List if @modules.elems == 0 && @preload.elems;
        }
        else {
            @modules = %prov.keys.sort.List;
        }
    }
    @modules = @modules.unique.grep({ $_.chars && $_.match(/^ <[A..Z a..z _]> <[A..Z a..z 0..9 _ -]>* [ '::' <[A..Z a..z _]> <[A..Z a..z 0..9 _ -]>* ]* $/) }).List;

    # preload 字段：作者给的优先；否则用计划模块（供 Precache 预热）
    my @manifest-preload = @preload.elems ?? @preload.unique.List !! @modules.List;

    # 可选语义 profiles（Precache profile-exec）：adapter module/handler、声明式 argv match
    my %profiles;
    if %ext<profiles> ~~ Hash {
        for %ext<profiles>.kv -> $pn, $p {
            next unless $p ~~ Hash;
            my $ad = $p<adapter>;
            next unless $ad ~~ Hash;
            my Str $amod = ($ad<module> // '').Str;
            my Str $ahan = ($ad<handler> // '').Str;
            next unless $amod ~~ /^ <[A..Z a..z _]> <[A..Z a..z 0..9 _ -]>* [ '::' <[A..Z a..z _]> <[A..Z a..z 0..9 _ -]>* ]* $/
                     && $ahan ~~ /^ <[A..Z a..z _]> <[A..Z a..z 0..9 _ -]>* $/;
            my @ppre = @($p<preload> // @manifest-preload).map(*.Str).List;
            %profiles{$pn.Str} = %(
                adapter => %( module => $amod, handler => $ahan ),
                protocol => ($p<protocol> // 1).Int,
                match => %($p<match> // %()),
                preload => @ppre,
                isolation => ($p<isolation> // $isolation).Str,
                warm => ?($p<warm> // %ext<warm> // False),
            );
        }
    }
    # 可选安装期预热模块清单（raku-pm.precache.warmup）：安装/晋升后用
    # RAKULIB=inst#<site> 在目标 Installation 仓库里编译一遍，让 launcher
    # 首次运行直接命中预编译缓存（不改变 manifest 事实字段/preload）。
    my @warmup;
    for @(%ext<warmup> // ()) -> $wm {
        my Str $m = $wm.Str;
        if $m ~~ /^ <[A..Z a..z _]> <[A..Z a..z 0..9 _ -]>* [ '::' <[A..Z a..z _]> <[A..Z a..z 0..9 _ -]>* ]* $/ {
            @warmup.push($m);
        }
        else {
            @warnings.push("raku-pm.precache.warmup 项非法（{$m}），已忽略");
        }
    }
    @warmup = @warmup.unique.List;
    my Str $warmup-code = (%ext<warmup-code> // '').Str;
    %(
        modules => @modules.List, entry => $entry, req-mode => $req-mode,
        isolation => $isolation, preload => @manifest-preload,
        warnings => @warnings.List, provides => %prov,
        bins => normalize-bins(%meta), profiles => %profiles,
        warmup => @warmup, warmup-code => $warmup-code,
    );
}

#| 子进程执行（带超时，不 die）。
my sub run-capture(@argv, Int $timeout-s = 180, :%env = %() --> Hash) {
    my @out; my @err;
    my $p;
    my %old-env;
    for %env.kv -> $k, $v { %old-env{$k} = %*ENV{$k}; %*ENV{$k} = $v }
    LEAVE {
        for %old-env.kv -> $k, $v {
            if $v.defined { %*ENV{$k} = $v } else { %*ENV{$k}:delete }
        }
    }
    try {
        $p = Proc::Async.new(|@argv>>.Str.List);
        $p.stdout.tap(-> $c { @out.push($c) });
        $p.stderr.tap(-> $c { @err.push($c) });
        CATCH { default { return %( exit => -1, out => '', err => .message ) } }
    }
    my $start = try $p.start;
    return %( exit => -1, out => '', err => 'spawn failed' ) unless $start.defined;
    await Promise.anyof($start, Promise.in($timeout-s));
    if $start.status ~~ Planned {
        try $p.kill;
        return %( exit => -1, out => @out.join, err => "timeout>{$timeout-s}s" );
    }
    my $res = try { await $start };
    %( exit => ($res.defined && $res ~~ Proc) ?? $res.exitcode !! -1,
       out => @out.join, err => @err.join );
}

#| 把编译错误压成一行提示。
my sub one-line(Str $s --> Str) {
    # 跳过 "===SORRY!=== Error while compiling ..." 外壳行，取真正的病因行
    # （安装测试/discipline 要求前台不要把 SORRY 外壳当失败详情）。
    my @lines = $s.lines.map(*.trim).grep({ .chars && !.starts-with('===SORRY!===') });
    my $l = @lines.head(2).join(' | ');
    $l = '编译失败（无详细错误输出）' unless $l.chars;
    $l.substr(0, 300);
}

#| 生成（或复用）bundle + manifest。
#| 返回 %(manifest, manifest-path, bundle-dir, reused, precompiled, warnings)。
our sub generate-bundle(
    IO::Path $target, IO::Path $store-dir, %meta,
    Str :$mode = 'auto', :@deps = (), Bool :$force = False,
    :$reku, Str :$created-at = ''
    --> Hash
) is export {
    my $platform = precomp-platform();
    my Str $name = (%meta<name> // '').Str;
    my Str $version = (%meta<version> // '').Str;
    my Str $auth = (%meta<auth> // 'unknown').Str;
    my Str $src-digest = source-digest($store-dir);
    my Str $deps-digest = deps-digest(@deps);
    my %plan = plan-precomp($store-dir, %meta, :$mode, :$reku);
    my %prov = %plan<provides>;
    my @warnings = @(%plan<warnings>);
    my Str $entry = %plan<entry>;
    my Str $isolation = %plan<isolation>;
    my @preload = @(%plan<preload>);
    my @bins = @(%plan<bins>);
    my @modules = @(%plan<modules>);
    my %profiles = %(%plan<profiles> // %());
    my @warmup = @(%plan<warmup> // ());
    my Str $warmup-code = (%plan<warmup-code> // '').Str;

    my %provides-out;
    for %prov.kv -> $mod, $src {
        %provides-out{$mod} = %( source => $src, precomp => '' );
    }

    my Str $precomp-include = '';
    my Bool $ok = False;
    my Str $err = '';
    my Bool $compiled = False;

    my IO::Path $first-dir;
    my %tmp-manifest = build-manifest(
        package => $name, version => $version, auth => $auth,
        platform => $platform, install-root => $target.add('site').absolute.Str,
        source-digest => $src-digest, deps-digest => $deps-digest,
        entry => $entry, mode => (%plan<req-mode> // 'eval').Str,
        preload => @preload, isolation => $isolation, provides => %provides-out,
        bins => @bins, profiles => %profiles, created-at => $created-at,
    );
    my $final-dir = bundle-dir($target, %tmp-manifest);

    # 已有匹配 bundle：直接复用（除非 force）
    if !$force && $final-dir.d {
        my $old = read-manifest($final-dir.add('manifest.json'));
        if $old.defined {
            my $v = validate-manifest($old, :$platform, :source-digest($src-digest),
                                      :deps-digest($deps-digest), :bundle-dir($final-dir));
            if $v<ok> {
                return %( manifest => $old, manifest-path => $final-dir.add('manifest.json').absolute.Str,
                          bundle-dir => $final-dir.absolute.Str, reused => True,
                          precompiled => True, warnings => @warnings, warmup => @warmup,
                          warmup-code => $warmup-code );
            }
        }
    }

    unless @modules.elems {
        %tmp-manifest<precomp_ok> = False;
        %tmp-manifest<precomp_error> = 'mode=none 或未选出预编译模块';
        %tmp-manifest<bundle_id> = bundle-id(%tmp-manifest);
        write-manifest-atomic($final-dir.add('manifest.json'), %tmp-manifest);
        return %( manifest => %tmp-manifest,
                  manifest-path => $final-dir.add('manifest.json').absolute.Str,
                  bundle-dir => $final-dir.absolute.Str, reused => False,
                  precompiled => False, warnings => @warnings, warmup => @warmup,
                  warmup-code => $warmup-code );
    }

    # 临时目录：<tag>/.tmp-<pkg>-<pid>-<n>
    my $tag-dir = $target.add('precomp').add($platform<tag>);
    mkdir-p($tag-dir);
    my $tmp = $tag-dir.add(".tmp-{path-component($name, what => 'package name')}-{$*PID}-" ~ (now * 1000000).Int);
    my $ok-cleanup = False;
    try {
        mkdir-p($tmp);
        die "precomp temp dir was not created: {$tmp.absolute}" unless $tmp.d;
        my $comp-root = $tmp.add('precomp');
        mkdir-p($comp-root);
        for <lib resources bin> -> $sub {
            my $s = $store-dir.add($sub);
            copy-tree($s, $comp-root.add($sub), :skip-dirs(< .precomp .git .hg .svn blib >)) if $s.d;
        }
        for <META6.json META.json> -> $f {
            $store-dir.add($f).copy($comp-root.add($f)) if $store-dir.add($f).f;
        }
        # 预编译：在 bundle 副本路径上跑 Rakudo，使 .precomp 的 repo-id 绑定稳定 bundle 路径
        my $inc = $comp-root.add('lib');
        my $code = @modules.map({ "use " ~ $_ ~ ";" }).join(' ');
        my $site = $target.add('site');
        my %env;
        for %*ENV.kv -> $k, $v { %env{$k} = $v }
        %env<RAKULIB> = 'inst#' ~ $site.absolute ~ ((%*ENV<RAKULIB> // '').chars ?? ',' ~ %*ENV<RAKULIB> !! '');
        my @argv = ($*EXECUTABLE.Str, '-I' ~ $inc.absolute, '-e', $code);
        my %r = run-capture(@argv, 180, :env(%env));
        my $pc = $inc.add('.precomp');
        if %r<exit> == 0 && $pc.d {
            $ok = True;
            $compiled = True;
            $precomp-include = 'precomp/lib';
            for %provides-out.keys -> $mod {
                my $src = (%provides-out{$mod}<source> // '').Str;
                if $src.chars && $tmp.add('precomp').add($src).f {
                    %provides-out{$mod}<precomp> = 'precomp/' ~ $src;
                }
            }
            %tmp-manifest = build-manifest(
                package => $name, version => $version, auth => $auth,
                platform => $platform, install-root => $target.add('site').absolute.Str,
                source-digest => $src-digest, deps-digest => $deps-digest,
                entry => $entry, mode => (%plan<req-mode> // 'eval').Str,
                preload => @preload, isolation => $isolation, provides => %provides-out,
                bins => @bins, profiles => %profiles, precomp-include => $precomp-include,
                created-at => $created-at,
            );
        }
        else {
            $err = (%r<err>.chars ?? one-line(%r<err>) !! "预编译进程失败（exit {%r<exit>}）");
            @warnings.push: "预编译 {$name} 失败：{$err}";
        }
        unless $ok {
            %tmp-manifest<precomp_ok> = False;
            %tmp-manifest<precomp_error> = $err;
            %tmp-manifest<bundle_id> = bundle-id(%tmp-manifest);
        }
        write-manifest-atomic($tmp.add('manifest.json'), %tmp-manifest);
        # 原子替换：旧目录先挪走再改名
        my $backup;
        if $final-dir.e {
            $backup = $final-dir.parent.add($final-dir.basename ~ ".old-{$*PID}-" ~ (now * 1000000).Int);
            try $final-dir.rename($backup);
        }
        my $renamed = try { $tmp.rename($final-dir) };
        unless $renamed {
            @warnings.push: "bundle rename 失败：{$final-dir}";
        }
        if $renamed && $backup.defined && $backup.e {
            rm-tree($backup);
        }
        elsif !$renamed && $backup.defined && $backup.e && !$final-dir.e {
            try $backup.rename($final-dir);
        }
        $ok-cleanup = True;
        CATCH {
            default {
                $err = one-line(.message);
                @warnings.push: "预编译 bundle 写入异常：{$err}";
                %tmp-manifest<precomp_ok> = False;
                %tmp-manifest<precomp_error> = $err;
                %tmp-manifest<bundle_id> = bundle-id(%tmp-manifest);
                try write-manifest-atomic($final-dir.add('manifest.json'), %tmp-manifest);
            }
        }
    }
    try rm-tree($tmp) if $tmp.e;

    %( manifest => %tmp-manifest,
       manifest-path => $final-dir.add('manifest.json').absolute.Str,
       bundle-dir => $final-dir.absolute.Str,
       reused => False, precompiled => $ok, warnings => @warnings.List,
       warmup => @warmup, warmup-code => $warmup-code );
}

#| 安装期预热：把包声明的 warmup 模块（及可选 warmup-code）在目标
#| CUR::Installation 里编译一遍，命中 launcher 的 RAKULIB=inst#<site>
#| （首次运行不再现场编译）。失败只返回 warning，不阻断安装。
our sub warmup-site(IO::Path $target, @modules, Str :$code = '', Int :$timeout = 180 --> Hash) is export {
    my @mods = @modules.map(*.Str).grep(*.chars).unique.List;
    my Str $run-code = @mods.map({ 'use ' ~ $_ ~ ';' }).join(' ');
    $run-code ~= ' ' ~ $code if $code.chars;
    return %( ok => True, warmed => 0, warnings => () ) unless $run-code.trim.chars;
    my $site = $target.add('site');
    my %env;
    for %*ENV.kv -> $k, $v { %env{$k} = $v }
    my Str $old = (%*ENV<RAKULIB> // '').Str;
    %env<RAKULIB> = 'inst#' ~ $site.absolute ~ ($old.chars ?? ',' ~ $old !! '');
    my %r = run-capture(($*EXECUTABLE.Str, '-e', $run-code), $timeout, :env(%env));
    if %r<exit> == 0 {
        %( ok => True, warmed => @mods.elems, warnings => () );
    }
    else {
        my Str $err = (%r<err>.chars ?? one-line(%r<err>) !! "exit {%r<exit>}");
        %( ok => False, warmed => 0, warnings => ("安装期预编译预热失败：{$err}",) );
    }
}

#| 读到 manifest 的路径（可能为空）。
our sub manifest-path-for(IO::Path $target, %m --> Str) is export {
    return '' unless %m<package>.defined && %m<version>.defined && %m<platform>.defined;
    my $d = bundle-dir($target, %m);
    $d.add('manifest.json').absolute.Str;
}

#| 列出 prefix 下所有 bundle manifest（跳过临时/旧目录）。
our sub list-bundles(IO::Path $target --> List) is export {
    my @out;
    my $root = $target.add('precomp');
    return @out.List unless $root.d;
    for $root.dir.grep(*.d) -> $tag {
        next unless $tag.basename.starts-with('raku-');
        for $tag.dir.grep(*.d) -> $b {
            next if $b.basename.starts-with('.');
            my $mf = $b.add('manifest.json');
            next unless $mf.f;
            my $m = read-manifest($mf);
            my $tag-name = $tag.basename;
            my $pkg = $m.defined ?? ($m<package> // '') !! '';
            my $ver = $m.defined ?? ($m<version> // '') !! '';
            @out.push: %( manifest => $m, path => $mf.absolute.Str,
                          bundle-dir => $b.absolute.Str, tag => $tag-name,
                          package => $pkg, version => $ver );
        }
    }
    @out.sort({ .<path> }).List;
}

#| 清理孤立 bundle（对应 package/version 已不在 installed 列表）+ 临时目录。
our sub gc-bundles(IO::Path $target, @installed, Bool :$dry = False --> List) is export {
    my %keep;
    for @installed -> $e {
        %keep{ ($e<name> // '').Str ~ "\0" ~ ($e<version> // '').Str } = True;
    }
    my @removed;
    my $root = $target.add('precomp');
    return @removed.List unless $root.d;
    for $root.dir.grep(*.d) -> $tag {
        next unless $tag.basename.starts-with('raku-');
        for $tag.dir.grep(*.d) -> $b {
            my $bn = $b.basename;
            if $bn.starts-with('.tmp-') {
                @removed.push: $b.absolute.Str;
                rm-tree($b) unless $dry;
                next;
            }
            my $mf = $b.add('manifest.json');
            my $m = $mf.f ?? read-manifest($mf) !! Nil;
            my $key = $m.defined
                ?? (($m<package> // '').Str ~ "\0" ~ ($m<version> // '').Str)
                !! '';
            unless $key.chars && (%keep{$key}:exists) {
                @removed.push: $b.absolute.Str;
                rm-tree($b) unless $dry;
            }
        }
        # 标签目录空了顺手删
        unless $dry {
            my @left = $tag.dir;
            try $tag.rmdir unless @left.elems;
        }
    }
    @removed.List;
}
