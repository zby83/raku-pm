unit module RakuPM::Receipt;

# RakuPM::Receipt —— install / precomp 机器可读回执（raku-pm/install、raku-pm/precomp v1）。
# 只读取 target 工件（installed.json / precomp bundle manifest），不重写安装/预编译逻辑。

use RakuPM::Ledger;
use RakuPM::Precomp;

our sub ledger-entries(IO::Path $target --> List) is export {
    my IO::Path $ledger := $target.add('installed.json');
    return () unless $ledger.e;
    my $e = try {
        RakuPM::Ledger.new(:path($ledger)).entries;
    };
    $e.defined ?? $e.List !! ();
}

sub entry-key(%e --> Str) {
    my Str $vers := @(%e<versions> // [%e<version> // '']).map(*.Str).join(',');
    (%e<version> // '').Str ~ '|' ~ (%e<installed-at> // '').Str ~ '|' ~ $vers;
}

our sub installed-summary(%e --> Hash) is export {
    my %o = %(
        name             => (%e<name> // '').Str,
        version          => (%e<version> // '').Str,
        versions         => @(%e<versions> // [%e<version> // '']).map(*.Str).List,
        auth             => (%e<auth> // '').Str,
        reason           => (%e<reason> // '').Str,
        explicit         => ((%e<reason> // '') eq 'explicit'),
        installed_at     => (%e<installed-at> // '').Str,
        digest           => (%e<digest> // '').Str,
        precomp_manifest => (%e<precomp-manifest> // '').Str,
    );
    if %e<warmup> ~~ Hash {
        my %w = %e<warmup>.Hash;
        %o<warmup> = %(
            ok       => ?(%w<ok> // False),
            warmed   => (%w<warmed> // 0).Int,
            modules  => @(%w<modules> // []).map(*.Str).List,
            code     => (%w<code> // '').Str,
            warnings => @(%w<warnings> // []).List,
        );
    }
    %o;
}

our sub bundle-summaries(IO::Path $target --> List) is export {
    my @out;
    for RakuPM::Precomp::list-bundles($target) -> %b {
        my %m = %(%b<manifest> // %());
        @out.push(%(
            package       => (%b<package> // %m<package> // '').Str,
            version       => (%b<version> // %m<version> // '').Str,
            manifest_path => (%b<path> // '').Str,
            bundle_dir    => (%b<bundle-dir> // '').Str,
            platform_tag  => (%b<tag> // '').Str,
            bundle_id     => (%m<bundle_id> // '').Str,
            precomp_ok    => ?(%m<precomp_ok> // False),
            precomp_error => (%m<precomp_error> // '').Str,
        ));
    }
    @out.sort({ (.<package> // '') ~ '|' ~ (.<version> // '') }).List;
}

our sub warmup-summary(@entries --> Hash) is export {
    my @pkgs;
    my @skipped;
    for @entries -> %e {
        if %e<warmup-skipped> ~~ Hash {
            my %s = %e<warmup-skipped>.Hash;
            @skipped.push(%(
                name    => (%e<name> // '').Str,
                version => (%e<version> // '').Str,
                reason  => (%s<reason> // '').Str,
                modules => @(%s<modules> // []).map(*.Str).List,
                code    => (%s<code> // '').Str,
            ));
        }
        next unless %e<warmup> ~~ Hash;
        my %w = %e<warmup>.Hash;
        @pkgs.push(%(
            name     => (%e<name> // '').Str,
            version  => (%e<version> // '').Str,
            ok       => ?(%w<ok> // False),
            warmed   => (%w<warmed> // 0).Int,
            modules  => @(%w<modules> // []).map(*.Str).List,
            code     => (%w<code> // '').Str,
            warnings => @(%w<warnings> // []).List,
        ));
    }
    my @warnings;
    for @pkgs -> %p {
        for @(%p<warnings> // ()) -> $w { @warnings.push($w.Str) }
    }
    my Str $skip-reason = @skipped.elems
        ?? @skipped.map(-> %s { %s<reason> }).grep(*.chars).unique.sort.join(',')
        !! '';
    %(
        requested        => @pkgs.elems > 0,
        ok               => @pkgs.grep({ !.<ok> }).elems == 0,
        packages         => @pkgs.List,
        warnings         => @warnings.List,
        # 1.18.0 追加（字段冻结内只增不改）：声明了 warmup 但被显式跳过
        # （--precompile=none 或 --no-warmup）时 requested 仍为 false，skipped 为 true。
        declared         => (@pkgs.elems + @skipped.elems) > 0,
        skipped          => @skipped.elems > 0,
        skip_reason      => $skip-reason,
        skipped_packages => @skipped.List,
    );
}

our sub install-receipt(
    Str $spec, Str $tool-version,
    IO::Path $target, Instant $t0, DateTime $started-at,
    Bool $ok, Str $error,
    @before, Bool $dry, Bool $no-test, Str $precomp-mode
    --> Hash
) is export {
    my @after = ledger-entries($target);
    my %before-map;
    for @before -> %e {
        %before-map{(%e<name> // '').Str} = entry-key(%e);
    }
    my @changed;
    for @after -> %e {
        my Str $nm := (%e<name> // '').Str;
        my Str $k := entry-key(%e);
        @changed.push(%e)
            if !(%before-map{$nm}:exists) || %before-map{$nm} ne $k;
    }
    my @installed = @after.map(-> %e { installed-summary(%e) }).List;
    my @changed-s = @changed.map(-> %e { installed-summary(%e) }).List;
    my @bundles = bundle-summaries($target);
    my %warmup = warmup-summary(@changed.map(-> %e { %e.Hash }).List);
    my DateTime $finished := DateTime.now;
    %(
        schema            => 'raku-pm/install',
        schema_version    => 1,
        command           => 'install',
        ok                => $ok,
        exit_code         => ($ok ?? 0 !! 1),
        error             => $error,
        tool              => %( name => 'RakuPM', version => $tool-version ),
        spec              => $spec,
        target            => $target.absolute.Str,
        started_at        => $started-at.Str,
        finished_at       => $finished.Str,
        duration_s        => ((now - $t0).Num).round(0.001),
        dry_run           => $dry,
        no_test           => $no-test,
        precomp_mode      => $precomp-mode,
        installed         => @installed.List,
        installed_changed => @changed-s.List,
        bundles           => @bundles.List,
        warmup            => %warmup,
    );
}

our sub precomp-receipt(
    Str $tool-version, IO::Path $target,
    Instant $t0, DateTime $started-at,
    Bool $ok, Str $error,
    Str $mode, Bool $force, Str $filter-name, Str $filter-ver,
    @results, Int $ok-count, Int $fail-count
    --> Hash
) is export {
    my @entries = ledger-entries($target);
    my %warmup = warmup-summary(@entries);
    my DateTime $finished := DateTime.now;
    %(
        schema         => 'raku-pm/precomp',
        schema_version => 1,
        command        => 'precomp',
        ok             => $ok,
        exit_code      => ($ok ?? 0 !! 1),
        error          => $error,
        tool           => %( name => 'RakuPM', version => $tool-version ),
        target         => $target.absolute.Str,
        started_at     => $started-at.Str,
        finished_at    => $finished.Str,
        duration_s     => ((now - $t0).Num).round(0.001),
        mode           => $mode,
        force          => $force,
        filter         => %( name => $filter-name, version => $filter-ver ),
        ok_count       => $ok-count,
        failed_count   => $fail-count,
        results        => @results.List,
        bundles        => bundle-summaries($target).List,
        warmup         => %warmup,
    );
}
