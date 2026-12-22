unit module RakuPM::PrecompPlan;

# RakuPM::PrecompPlan —— `raku-pm precomp plan` 的只读计划计算（契约 raku-pm/precomp-plan v1）。
#
# 设计边界：
#   · 只读：不写 META6、不写 target、不写 precomp、不生成 bundle、不跑安装；
#   · 计划计算复用 RakuPM::Precomp::plan-precomp（与安装/预编译同一条规则），
#     这里只做「消费 Precache 建议草稿（precache-suggest-1）→ 合并出计划视图」与
#     回执封包，不重新实现预编译规则；
#   · 字段冻结（见 docs/precomp-plan-contract.md）：新增字段只能以 schema_version
#     升级方式做，v1 内不改名/不删除/不改变类型。
#
# 无副作用是硬约束：本模块不调用 mkdir-p / spurt / bundle 生成 / warmup-site，
# 也不写 installed.json。

use JSON::Fast;
use RakuPM::Precomp;

# 稳定序列化（用于比较草稿与现值的差异；JSON 往返后键序无关）。
sub canon($v --> Str) {
    return '' unless $v.defined;
    my $s := try { to-json($v, :sorted-keys) };
    $s.defined ?? $s.Str !! $v.Str;
}

#| 校验 Precache 的 precache-suggest-1 JSON。返回 {ok, error}。
our sub validate-suggest(%s --> Hash) is export {
    my Str $schema := (%s<schema> // '').Str;
    return %( ok => False, error => "不支持的 suggest schema：{$schema}（需要 precache-suggest-1）" )
        unless $schema eq 'precache-suggest-1';
    return %( ok => False, error => 'suggest JSON 报告失败：' ~ (%s<error> // '').Str )
        unless ?(%s<ok> // False);
    my $draft = %s<meta6_draft>;
    return %( ok => False, error => 'suggest JSON 缺少 meta6_draft 对象' )
        unless $draft ~~ Hash;
    my $pc = $draft<raku-pm><precache>;
    return %( ok => False, error => 'suggest JSON 缺少 meta6_draft.raku-pm.precache' )
        unless $pc ~~ Hash;
    %( ok => True, error => '' );
}

#| 草稿相对当前 META6 会改动哪些字段（点分路径，按字典序）。不修改输入。
our sub draft-changes(%meta, %draft --> List) is export {
    my @out;
    my %orig-pc = precache-extension(%meta);
    my $dpc = %draft<raku-pm><precache>;
    if $dpc ~~ Hash {
        for $dpc.keys.sort -> $k {
            my $ov = %orig-pc{$k};
            my $nv = $dpc{$k};
            @out.push("raku-pm.precache.{$k}")
                unless $ov.defined && canon($ov) eq canon($nv);
        }
    }
    my $dprov = %draft<provides>;
    if $dprov ~~ Hash {
        my %oprov = normalize-provides(%meta);
        for $dprov.keys.sort -> $k {
            my $ov = %oprov{$k};
            @out.push("provides.{$k}")
                unless $ov.defined && $ov.Str eq ($dprov{$k} // '').Str;
        }
    }
    # 契约要求：按字典序排序（跨分组也要排；不能只靠组内排序）。
    @out.sort.List;
}

#| 把 suggest 草稿的 raku-pm.precache 与 provides 叠加到 META6 的副本上（只用于计划计算）。
#| 逐键合并：草稿里没有的键（例如作者已有的 warmup / warmup-code）保持原值。
our sub merge-draft(%meta, %draft --> Hash) is export {
    my %merged = %meta.elems ?? %(from-json(to-json(%meta))) !! %();
    my %pc = %(%merged<raku-pm><precache> // %());
    my $dpc = %draft<raku-pm><precache>;
    if $dpc ~~ Hash {
        for $dpc.kv -> $k, $v { %pc{$k.Str} = $v }
    }
    %merged<raku-pm> //= %();
    if %merged<raku-pm> ~~ Hash {
        %merged<raku-pm><precache> = %pc;
    }
    my $dprov = %draft<provides>;
    if $dprov ~~ Hash && $dprov.elems {
        my %prov = %(%merged<provides> // %());
        for $dprov.kv -> $k, $v { %prov{$k.Str} = $v }
        %merged<provides> = %prov;
    }
    %merged;
}

#| 生成 raku-pm/precomp-plan v1 回执（纯计算；调用方负责读 META6 与写 stdout）。
#| %meta 是未合并草稿的原始 META6；%suggest 非空时按草稿叠加计算计划。
our sub plan-receipt(
    IO::Path $dist-dir, %meta, %suggest = (),
    Str:D :$tool-version, Str :$mode = 'auto', Str :$source-kind = 'directory',
    Str :$version-filter = '', Str :$suggest-source = '',
    Instant :$t0, DateTime :$started-at,
    Bool :$ok = True, Str :$error = '', :$reku
    --> Hash
) is export {
    my Str $eff = $mode.trim.lc;
    $eff = 'auto' unless $eff (elem) <auto all none>;

    my Bool $consumed := %suggest.elems > 0;
    my @applied;
    my @suggest-warnings;
    my %merged = %meta.elems ?? %(from-json(to-json(%meta))) !! %();
    my Bool $ok-final = $ok;
    my Str $err-final = $error;

    if $consumed && $ok-final {
        my %v = validate-suggest(%suggest);
        if %v<ok> {
            @applied = draft-changes(%meta, %suggest<meta6_draft>).List;
            %merged = merge-draft(%meta, %suggest<meta6_draft>);
            @suggest-warnings = @(%suggest<warnings> // ()).map(*.Str).List;
        }
        else {
            $ok-final = False;
            $err-final = %v<error>.Str;
        }
    }

    my %plan;
    if $ok-final {
        my %p = plan-precomp($dist-dir, %merged, mode => $eff, :$reku);
        %plan = %(
            entry       => (%p<entry> // '').Str,
            req_mode    => (%p<req-mode> // '').Str,
            isolation   => (%p<isolation> // '').Str,
            modules     => @(%p<modules> // ()).map(*.Str).List,
            preload     => @(%p<preload> // ()).map(*.Str).List,
            provides    => %(%p<provides> // %()),
            bins        => @(%p<bins> // ()).map(-> %b {
                %( name => (%b<name> // '').Str, source => (%b<source> // '').Str )
            }).List,
            profiles    => %(%p<profiles> // %()),
            warmup      => @(%p<warmup> // ()).map(*.Str).List,
            warmup_code => (%p<warmup-code> // '').Str,
            warnings    => @(%p<warnings> // ()).map(*.Str).List,
        );
    }
    else {
        %plan = %(
            entry => '', req_mode => '', isolation => '', modules => (),
            preload => (), provides => %(), bins => (), profiles => %(),
            warmup => (), warmup_code => '', warnings => (),
        );
    }

    my %draft-view;
    my $drag = %suggest<meta6_draft>;
    if $consumed && $drag ~~ Hash {
        %draft-view = %(
            write_ready => ?($drag<write_ready> // False),
            provides    => %(%($drag<provides> // %())),
            precache    => %(%($drag<raku-pm><precache> // %())),
        );
    }
    else {
        %draft-view = %( write_ready => False, provides => %(), precache => %() );
    }

    my Instant $t1 := now;
    my DateTime $finished := DateTime.now;
    %(
        schema         => 'raku-pm/precomp-plan',
        schema_version => 1,
        command        => 'precomp plan',
        ok             => $ok-final,
        exit_code      => ($ok-final ?? 0 !! 1),
        error          => $err-final,
        tool           => %( name => 'RakuPM', version => $tool-version ),
        source         => %(
            kind    => $source-kind,
            path    => $dist-dir.absolute.Str,
            name    => (%meta<name> // '').Str,
            version => (%meta<version> // '').Str,
            auth    => (%meta<auth> // '').Str,
        ),
        request        => %(
            mode         => $eff,
            version      => $version-filter,
            from_suggest => $suggest-source,
        ),
        plan           => %plan,
        suggestions    => %(
            consumed       => $consumed,
            source         => $suggest-source,
            schema         => $consumed ?? (%suggest<schema> // '').Str !! '',
            confidence     => $consumed ?? (%suggest<confidence> // '').Str !! '',
            draft          => %draft-view,
            applied_fields => @applied.List,
            warnings       => @suggest-warnings.List,
        ),
        writes           => (),
        started_at       => $started-at.Str,
        finished_at      => $finished.Str,
        duration_s       => (($t1 - $t0).Num).round(0.001),
    );
}
