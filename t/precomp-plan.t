use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use JSON::Fast;

# t/precomp-plan.t —— `raku-pm precomp plan` 只读计划（契约 raku-pm/precomp-plan v1）：
# 字段冻结、目录/已安装包两种来源、--from-suggest 消费 precache-suggest-1、
# 错误回执，以及「不写项目 META6 / 不写 target / 不新增文件」。

sub rmrf(IO::Path $p) {
    return unless $p.e;
    if $p.d { rmrf($_) for $p.dir; try { $p.rmdir } }
    else    { try { $p.unlink } }
}

my $raku := $*EXECUTABLE.Str;
my $lib  := $*PROGRAM.parent.parent.add('lib').absolute.Str;
my $bin  := $*PROGRAM.parent.parent.add('bin/raku-pm.raku').absolute.Str;
my $root = $*TMPDIR.add("rakupm-precomp-plan-{$*PID}-" ~ now.floor);
$root.mkdir(:parents);
LEAVE { rmrf($root) unless %*ENV<RAKUPM_TEST_KEEP> }

sub run-cli(*@args, :$cwd = $root.Str) {
    my $p = run($raku, "-I$lib", $bin, |@args, :out, :err, :cwd($cwd));
    my Str $out := $p.out.slurp(:close);
    my Str $err := $p.err.slurp(:close);
    ($p.exitcode, $out, $err)
}

sub snapshot(IO::Path $d --> Hash) {
    my %snap;
    return %snap unless $d.e;
    my @walk = ($d,);
    while @walk {
        my $cur = @walk.pop;
        for $cur.dir -> $e {
            if $e.d { @walk.push($e) }
            else { %snap{$e.relative($d).Str} = $e.slurp(:enc('utf8')) }
        }
    }
    %snap;
}

my $src = $root.add('src');
$src.add('lib/PlanProbe').mkdir(:parents);
$src.add('lib/PlanProbe.rakumod').spurt("unit module PlanProbe;\nour sub ping() is export \{ 'pong' \}\n", :enc('utf8'));
$src.add('lib/PlanProbe/CLI.rakumod').spurt("unit module PlanProbe::CLI;\n", :enc('utf8'));
$src.add('lib/PlanProbe/Core.rakumod').spurt("unit module PlanProbe::Core;\n", :enc('utf8'));
my %meta = %(
    name => 'PlanProbe', version => '1.2.3', auth => 'demo:test',
    provides => {
        'PlanProbe'      => 'lib/PlanProbe.rakumod',
        'PlanProbe::CLI' => 'lib/PlanProbe/CLI.rakumod',
        'PlanProbe::Core'=> 'lib/PlanProbe/Core.rakumod',
    },
    depends => {},
    'raku-pm' => %( precache => %(
        entry => 'lib/PlanProbe.rakumod', mode => 'eval',
        preload => ['PlanProbe::CLI'],
        warmup => ['PlanProbe'], 'warmup-code' => 'PlanProbe::ping();',
    ) ),
);
$src.add('META6.json').spurt(to-json(%meta, :sorted-keys), :enc('utf8'));
my Str $meta0 = $src.add('META6.json').slurp(:enc('utf8'));

# ---- 1) 本地目录：默认 --mode=auto，字段冻结 ----
my $tgt = $root.add('tgt-unused');
my %before-src = snapshot($src);
my ($rc, $out, $err) = run-cli("--target=$tgt", 'precomp', 'plan', $src.Str, '--json');
is $rc, 0, '目录计划退出码 0';
my $j = try { from-json($out) };
ok $j ~~ Hash, '--json 输出单个 JSON 对象';

is $j<schema>.Str, 'raku-pm/precomp-plan', 'schema';
is $j<schema_version>.Int, 1, 'schema_version=1';
is $j<command>.Str, 'precomp plan', 'command';
ok $j<ok>, 'ok=True';
is $j<exit_code>.Int, 0, 'exit_code=0';
is $j<error>.Str, '', 'error 为空';
is-deeply $j.keys.sort.List, <command duration_s error exit_code finished_at ok plan request schema schema_version source started_at suggestions tool writes>.List,
    '顶层字段冻结（precomp-plan v1）';
is-deeply $j<source>.keys.sort.List, <auth kind name path version>.List, 'source 字段冻结';
is-deeply $j<request>.keys.sort.List, <from_suggest mode version>.List, 'request 字段冻结';
is-deeply $j<plan>.keys.sort.List, <bins entry isolation modules preload profiles provides req_mode warmup warmup_code warnings>.List,
    'plan 字段冻结';
is-deeply $j<suggestions>.keys.sort.List, <applied_fields confidence consumed draft schema source warnings>.List,
    'suggestions 字段冻结';
is-deeply $j<suggestions><draft>.keys.sort.List, <precache provides write_ready>.List, 'suggestions.draft 字段冻结';
is-deeply $j<tool>.keys.sort.List, <name version>.List, 'tool 字段冻结';
is-deeply $j<writes>.List, ().List, 'writes 恒为空数组（无副作用证据）';

is $j<tool><name>.Str, 'RakuPM', 'tool.name';
ok $j<tool><version>.Str.chars > 0, 'tool.version 非空';
is $j<source><kind>.Str, 'directory', 'source.kind=directory';
is $j<source><name>.Str, 'PlanProbe', 'source.name';
is $j<source><version>.Str, '1.2.3', 'source.version';
is $j<source><auth>.Str, 'demo:test', 'source.auth';
is $j<source><path>.Str, $src.absolute.Str, 'source.path 为发行版目录绝对路径';
is $j<request><mode>.Str, 'auto', 'request.mode 默认 auto';
is $j<request><version>.Str, '', 'request.version 默认空';
is $j<request><from_suggest>.Str, '', 'request.from_suggest 默认空';

is $j<plan><entry>.Str, 'lib/PlanProbe.rakumod', 'plan.entry';
is $j<plan><req_mode>.Str, 'eval', 'plan.req_mode';
is $j<plan><isolation>.Str, 'auto', 'plan.isolation';
is-deeply $j<plan><provides>.keys.sort.List, <PlanProbe PlanProbe::CLI PlanProbe::Core>.List, 'plan.provides 模块表';
is $j<plan><warmup>.join(','), 'PlanProbe', 'plan.warmup 透传';
is $j<plan><warmup_code>.Str, 'PlanProbe::ping();', 'plan.warmup_code 透传';
ok $j<plan><modules> ~~ List, 'plan.modules 为数组';
ok $j<plan><preload> ~~ List, 'plan.preload 为数组';
ok $j<plan><bins> ~~ List, 'plan.bins 为数组';
ok $j<plan><profiles> ~~ Hash, 'plan.profiles 为对象';
ok $j<plan><warnings> ~~ List, 'plan.warnings 为数组';
nok $j<suggestions><consumed>, '未传 --from-suggest → consumed=False';
is $j<suggestions><source>.Str, '', 'suggestions.source 空';
is-deeply $j<suggestions><applied_fields>.List, ().List, 'applied_fields 空';

# ---- 2) 无副作用：项目目录、META6 字节、target 均不变 ----
is-deeply snapshot($src), %before-src, '目录计划后项目文件集合与内容不变（META6 未被改写）';
is $src.add('META6.json').slurp(:enc('utf8')), $meta0, 'META6.json 字节完全一致';
nok $tgt.e, 'precomp plan 不创建 --target 目录';

# ---- 3) 默认目标为当前目录；--mode=none 给出空计划 ----
($rc, $out, $err) = run-cli('precomp', 'plan', '--json', :cwd($src.Str));
is $rc, 0, '无位置参数时以当前目录为计划对象';
my $jd = from-json($out);
is $jd<source><path>.Str, $src.absolute.Str, '默认目录 = cwd';
is-deeply snapshot($src), %before-src, '默认目录计划也不改动项目文件';

($rc, $out, $err) = run-cli('precomp', 'plan', $src.Str, '--mode=none', '--json');
is $rc, 0, '--mode=none 退出码 0';
my $jn = from-json($out);
is $jn<request><mode>.Str, 'none', 'request.mode 反映 none';
is-deeply $jn<plan><modules>.List, ().List, '--mode=none → plan.modules 为空';
is-deeply $jn<plan><preload>.List, ('PlanProbe::CLI',).List, '--mode=none 保留作者声明的 preload（仅不选预编译模块）';

# ---- 4) --from-suggest 消费 precache-suggest-1（只读叠加，不写 META6/不生成 adapter） ----
my %suggest = %(
    schema => 'precache-suggest-1', ok => True, kind => 'precomp-suggest',
    confidence => 'high',
    warnings => ['suggest 提示：sample'],
    meta6_draft => %(
        write_ready => True,
        provides => { 'PlanProbe::Adapter' => 'lib/PlanProbe/Adapter.rakumod' },
        'raku-pm' => %( precache => %(
            entry => 'lib/PlanProbe/Core.rakumod', mode => 'eval',
            preload => ['PlanProbe::CLI'],
            warm => True,
            profiles => { 'cli' => { adapter => 'PlanProbe::Adapter', argv => ['--help'], expect => 'Usage' } },
        ) ),
    ),
);
my $sfile = $root.add('suggest.json');
$sfile.spurt(to-json(%suggest, :sorted-keys), :enc('utf8'));
my %before-src2 = snapshot($src);
($rc, $out, $err) = run-cli('precomp', 'plan', $src.Str, "--from-suggest=$sfile", '--mode=auto', '--json');
is $rc, 0, '消费 suggest 退出码 0';
my $js = from-json($out);
ok $js<ok>, '消费 suggest ok=True';
is $js<request><from_suggest>.Str, $sfile.absolute.Str, 'request.from_suggest 回显绝对路径';
ok $js<suggestions><consumed>, 'suggestions.consumed=True';
is $js<suggestions><schema>.Str, 'precache-suggest-1', 'suggestions.schema';
is $js<suggestions><confidence>.Str, 'high', 'suggestions.confidence 透传';
ok $js<suggestions><draft><write_ready>, 'suggestions.draft.write_ready';
is $js<suggestions><draft><precache><entry>.Str, 'lib/PlanProbe/Core.rakumod', 'draft.precache 原样回显';
is $js<suggestions><draft><provides>{'PlanProbe::Adapter'}.Str, 'lib/PlanProbe/Adapter.rakumod', 'draft.provides 原样回显';
is $js<plan><entry>.Str, 'lib/PlanProbe/Core.rakumod', '计划采用草稿 entry（仅内存叠加）';
ok ($js<plan><provides>{'PlanProbe::Adapter'} // '').Str eq 'lib/PlanProbe/Adapter.rakumod', '计划 provides 合并草稿 adapter';
ok ($js<suggestions><applied_fields>.List.join('|')).contains('raku-pm.precache.entry'), 'applied_fields 列出 entry 变更';
ok ($js<suggestions><applied_fields>.List.join('|')).contains('raku-pm.precache.profiles'), 'applied_fields 列出 profiles 变更';
ok ($js<suggestions><applied_fields>.List.join('|')).contains('provides.PlanProbe::Adapter'), 'applied_fields 列出 provides 新增';
is $js<suggestions><warnings>.join('|'), 'suggest 提示：sample', 'suggest warnings 透传';
ok ($js<plan><warmup>.join(',')).contains('PlanProbe'), '草稿未覆盖的既有 warmup 仍保留';
nok $src.add('lib/PlanProbe/Adapter.rakumod').e, '不生成 adapter 文件';
is-deeply snapshot($src), %before-src2, '消费 suggest 后项目文件仍不变（META6 未改写）';
is $src.add('META6.json').slurp(:enc('utf8')), $meta0, '消费 suggest 后 META6.json 字节不变';

# ---- 5) 错误回执：坏 schema / 缺文件 / 无 META6（--json 仍输出完整 v1 信封，退出码 1） ----
my $bad = $root.add('suggest-bad.json');
$bad.spurt(to-json(%(schema => 'other', ok => True, meta6_draft => %()), :sorted-keys), :enc('utf8'));
($rc, $out, $err) = run-cli('precomp', 'plan', $src.Str, "--from-suggest=$bad", '--json');
is $rc, 1, '坏 suggest schema 退出码 1';
my $jb = try { from-json($out) };
ok $jb ~~ Hash, '错误路径仍输出 JSON 对象';
nok $jb<ok>, '坏 suggest schema → ok=False';
is $jb<exit_code>.Int, 1, '错误回执 exit_code=1';
ok $jb<error>.Str.contains('precache-suggest-1'), '错误信息指出支持的 schema';
is-deeply $jb.keys.sort.List, <command duration_s error exit_code finished_at ok plan request schema schema_version source started_at suggestions tool writes>.List,
    '错误回执仍满足字段冻结';
is-deeply $jb<writes>.List, ().List, '错误回执 writes 空';

($rc, $out, $err) = run-cli('precomp', 'plan', $src.Str, "--from-suggest=$root.add('nope.json')", '--json');
is $rc, 1, '--from-suggest 文件不存在 → 退出码 1';
my $jm = from-json($out);
nok $jm<ok>, '缺 suggest 文件 ok=False';
ok $jm<request><from_suggest>.Str.contains('nope.json'), 'request.from_suggest 回显请求路径';
is-deeply snapshot($src), %before-src2, '错误路径也不写项目文件';

my $empty = $root.add('empty-dir');
$empty.mkdir(:parents);
($rc, $out, $err) = run-cli('precomp', 'plan', $empty.Str, '--json');
is $rc, 1, '目录缺 META6.json → 退出码 1';
my $je = from-json($out);
nok $je<ok>, '缺 META6 ok=False';
ok $je<error>.Str.contains('META6.json'), '错误信息指出缺 META6.json';

($rc, $out, $err) = run-cli('--target=' ~ $root.add('tgt-none'), 'precomp', 'plan', 'NoSuchInstalledPkgZZZ', '--json');
is $rc, 1, '未知包名/不存在目录 → 退出码 1';
my $ju = from-json($out);
nok $ju<ok>, '未知包名 ok=False';

# ---- 6) 已安装包来源：按名/版本从 target store 只读定位 ----
my $tgt2 = $root.add('tgt-planned');
my $lock = $root.add('lock-planned.lock');
my @r = run-cli("--target=$tgt2", "--lock-file=$lock", 'install', $src.Str, '--precompile=none', '--no-test', '--json');
is @r[0], 0, '为已安装包来源准备一次本地安装（--precompile=none）';
my %before-tgt = snapshot($tgt2);
($rc, $out, $err) = run-cli("--target=$tgt2", 'precomp', 'plan', 'PlanProbe', '--version=1.2.3', '--json');
is $rc, 0, '已安装包计划退出码 0';
my $ji = from-json($out);
ok $ji<ok>, '已安装包计划 ok=True';
is $ji<source><kind>.Str, 'installed', 'source.kind=installed';
is $ji<source><name>.Str, 'PlanProbe', '已安装包 name';
is $ji<source><version>.Str, '1.2.3', '已安装包 version';
is $ji<request><version>.Str, '1.2.3', 'request.version 回显';
is $ji<plan><warmup>.join(','), 'PlanProbe', '从 store META6 读取 warmup';
is-deeply snapshot($tgt2), %before-tgt, '已安装包计划不改写 target（store/ledger/precomp 均不变）';

($rc, $out, $err) = run-cli("--target=$tgt2", 'precomp', 'plan', 'PlanProbe', '--version=9.9.9', '--json');
is $rc, 1, '已安装包版本不存在 → 退出码 1';
nok from-json($out)<ok>, '版本不存在 ok=False';

# ---- 7) 人类可读模式：退出码 0 且不产生 JSON 之外的副作用 ----
($rc, $out, $err) = run-cli("--target=$tgt2", 'precomp', 'plan', 'PlanProbe');
is $rc, 0, '人类可读计划退出码 0';
ok $out.contains('precomp plan'), '人类输出包含 precomp plan 标题';
ok $out.contains('PlanProbe'), '人类输出包含包名';
is-deeply snapshot($tgt2), %before-tgt, '人类可读计划也不改 target';

done-testing;
