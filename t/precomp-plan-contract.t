use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use lib $*PROGRAM.parent.parent.add('tools').Str;
use JSON::Fast;
use RakuPM::PrecompPlan;
use PrecompPlanContract;

# t/precomp-plan-contract.t —— 契约 `raku-pm/precomp-plan` v1 的契约级校验：
#   · 字段冻结 / 类型 / 必填字段 / schema_version / writes 恒空 / 错误信封
#   · 样例夹具 docs/fixtures/precomp-plan.sample.json 与 precache-suggest.sample.json
#   · --from-suggest 消费真实形态的 precache-suggest-1（Precache 输出形状）
#   · tools/check-precomp-plan.raku（消费方独立校验器）正反例
#   · 校验器自身能抓住各类契约漂移（负向变异测试）

sub rmrf(IO::Path $p) {
    return unless $p.e;
    if $p.d { rmrf($_) for $p.dir; try { $p.rmdir } }
    else    { try { $p.unlink } }
}

my $raku := $*EXECUTABLE.Str;
my $repo = $*PROGRAM.resolve.parent.parent;
my $lib  := $repo.add('lib').absolute.Str;
my $bin  := $repo.add('bin/raku-pm.raku').absolute.Str;
my $checker := $repo.add('tools/check-precomp-plan.raku').absolute.Str;
my $fixtures = $repo.add('docs/fixtures');
my $sample-plan := $fixtures.add('precomp-plan.sample.json');
my $sample-suggest = $fixtures.add('precache-suggest.sample.json');

my $root = $*TMPDIR.add("rakupm-precomp-contract-{$*PID}-" ~ now.floor);
$root.mkdir(:parents);
LEAVE { rmrf($root) unless %*ENV<RAKUPM_TEST_KEEP> }

sub run-cli(*@args, :$cwd = $root.Str) {
    my $p = run($raku, "-I$lib", $bin, |@args, :out, :err, :cwd($cwd));
    my Str $out := $p.out.slurp(:close);
    my Str $err := $p.err.slurp(:close);
    ($p.exitcode, $out, $err)
}

sub run-checker(*@args) {
    my $p = run($raku, $checker, |@args, :out, :err);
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

sub clone-hash($h) { from-json(to-json($h)) }

# ---- 0) 夹具自身是合法 JSON，且 precache-suggest 夹具符合 Precache 输入契约 ----
ok $sample-plan.f, 'docs/fixtures/precomp-plan.sample.json 存在';
ok $sample-suggest.f, 'docs/fixtures/precache-suggest.sample.json 存在';
my $sample = from-json($sample-plan.slurp(:enc('utf8')));
is-deeply validate-receipt(%$sample).List, ().List, '样例 precomp-plan 夹具通过 v1 契约校验';
is $sample<schema>.Str, 'raku-pm/precomp-plan', '样例夹具 schema';
is $sample<schema_version>.Int, 1, '样例夹具 schema_version=1';
is-deeply $sample<writes>.List, ().List, '样例夹具 writes=[]';

my $sg = from-json($sample-suggest.slurp(:enc('utf8')));
is $sg<schema>.Str, 'precache-suggest-1', 'suggest 夹具 schema=precache-suggest-1';
ok $sg<ok>, 'suggest 夹具 ok=true';
ok $sg<meta6_draft> ~~ Hash, 'suggest 夹具含 meta6_draft';
ok $sg<meta6_draft><write_ready>, 'suggest 夹具写就绪标记为 true';
ok $sg<meta6_draft><raku-pm><precache> ~~ Hash, 'suggest 夹具含 meta6_draft.raku-pm.precache';
ok $sg<meta6_draft><provides> ~~ Hash, 'suggest 夹具含 meta6_draft.provides';
my %v = validate-suggest(%$sg);
ok %v<ok>, 'RakuPM::PrecompPlan.validate-suggest 接受 suggest 夹具';
is %v<error>.Str, '', 'validate-suggest 对夹具无报错';
my $adapter-mod := $sg<meta6_draft><provides>.keys.List.head;
is $sg<meta6_draft><raku-pm><precache><profiles><eval><adapter><module>.Str, $adapter-mod.Str,
    'suggest 夹具 profiles adapter 指向 draft.provides 里的模块';
is $sg<profiles_draft><adapter><file>.Str, $sg<meta6_draft><provides>{$adapter-mod}.Str,
    'suggest 夹具 profiles_draft.adapter.file 与 draft.provides 一致';

# ---- 1) 夹具项目：真实形态 precache-suggest-1 喂给 --from-suggest ----
my $src = $root.add('src');
$src.add('lib/Fixture').mkdir(:parents);
$src.add('bin').mkdir(:parents);
$src.add('lib/Fixture/CLI.rakumod').spurt("unit module Fixture::CLI;\n", :enc('utf8'));
$src.add('lib/Fixture/Core.rakumod').spurt("unit module Fixture::Core;\n", :enc('utf8'));
$src.add('bin/fixture-app').spurt("#!/usr/bin/env raku\nuse Fixture::CLI;\n", :enc('utf8'));
my %meta = %(
    name => 'FixtureProj', version => '0.3.0', auth => 'demo:fixture',
    provides => {
        'Fixture::CLI'  => 'lib/Fixture/CLI.rakumod',
        'Fixture::Core' => 'lib/Fixture/Core.rakumod',
    },
    bin => ['bin/fixture-app'],
    depends => {},
    'raku-pm' => %( precache => %(
        entry => 'bin/fixture-app', mode => 'eval', preload => [],
    ) ),
);
$src.add('META6.json').spurt(to-json(%meta, :sorted-keys), :enc('utf8'));
my Str $meta-before := $src.add('META6.json').slurp(:enc('utf8'));
my %snap-before = snapshot($src);
my $tgt := $root.add('tgt-unused');

my ($rc, $out, $err) = run-cli("--target=$tgt", 'precomp', 'plan', $src.Str,
                               "--from-suggest=$sample-suggest", '--json');
is $rc, 0, '消费夹具 suggest 退出码 0';
ok $out.trim.starts-with('{'), '--json stdout 只输出 JSON 对象（无前置杂讯）';
my $r = from-json($out);
is-deeply validate-receipt(%$r).List, ().List, '真实回执通过 v1 契约校验';
is $r<schema_version>.Int, 1, '回执 schema_version=1';
ok $r<ok>, '回执 ok=true';
is $r<exit_code>.Int, 0, '回执 exit_code=0';
is $r<error>.Str, '', '成功回执 error 为空';
is $r<tool><name>.Str, 'RakuPM', 'tool.name';
ok $r<tool><version>.Str.chars > 0, 'tool.version 非空';
is $r<source><kind>.Str, 'directory', 'source.kind=directory';
is $r<source><name>.Str, 'FixtureProj', 'source.name';
is $r<source><version>.Str, '0.3.0', 'source.version';
is $r<source><auth>.Str, 'demo:fixture', 'source.auth';
is $r<request><mode>.Str, 'auto', 'request.mode 默认 auto';
is $r<request><from_suggest>.Str, $sample-suggest.absolute.Str, 'request.from_suggest 回显';
is $r<suggestions><consumed>, True, 'suggestions.consumed=true';
is $r<suggestions><schema>.Str, 'precache-suggest-1', 'suggestions.schema';
is $r<suggestions><confidence>.Str, 'certain', 'suggestions.confidence 透传';
is $r<suggestions><source>.Str, $sample-suggest.absolute.Str, 'suggestions.source 与 request 一致';

# 草稿合并后的计划（内存叠加，不落盘）
is $r<plan><entry>.Str, 'bin/fixture-app', 'plan.entry 采用草稿 entry';
is $r<plan><req_mode>.Str, 'eval', 'plan.req_mode 采用草稿 mode';
is $r<plan><isolation>.Str, 'auto', 'plan.isolation 采用草稿 isolation';
is-deeply $r<plan><preload>.List, ('Fixture::CLI', 'Fixture::Core').List,
    'plan.preload 采用草稿 preload';
ok $r<plan><modules> ~~ List, 'plan.modules 是数组';
ok ($r<plan><provides>{'Fixture::Adapter'} // '').Str eq 'lib/Fixture/Adapter.rakumod',
    'plan.provides 合并草稿新增的 adapter';
is-deeply $r<plan><profiles>.keys.sort.List, <eval script-run subcommand version>.List,
    'plan.profiles 采用草稿 profiles 四个绑定';
is $r<plan><profiles><eval><adapter><module>.Str, 'Fixture::Adapter', 'plan.profiles.eval adapter 模块';
ok $r<plan><profiles><eval><warm>, 'plan.profiles.eval warm=true';
ok $r<plan><warmup> ~~ List, 'plan.warmup 仍是数组';

# applied_fields：精确清单 + 字典序（跨分组排序是契约要求）
is-deeply $r<suggestions><applied_fields>.List,
    ('provides.Fixture::Adapter', 'raku-pm.precache.isolation', 'raku-pm.precache.preload',
     'raku-pm.precache.profiles', 'raku-pm.precache.warm').List,
    'applied_fields 精确列出草稿相对 META6 的改动（entry/mode 未变不列）';
is-deeply $r<suggestions><draft><provides>.Hash,
    %( 'Fixture::Adapter' => 'lib/Fixture/Adapter.rakumod' ),
    'suggestions.draft.provides 原样回显草稿';
is $r<suggestions><draft><precache><entry>.Str, 'bin/fixture-app', 'draft.precache 原样回显';
is-deeply $r<suggestions><warnings>.List, $sg<warnings>.List, 'suggest warnings 透传';
is-deeply $r<writes>.List, ().List, 'writes 恒为空数组';

# 只读证据：项目文件、META6 字节、target 均未变化
is-deeply snapshot($src), %snap-before, '消费夹具 suggest 后项目文件集合与内容不变';
is $src.add('META6.json').slurp(:enc('utf8')), $meta-before, 'META6.json 字节完全一致';
nok $src.add('lib/Fixture/Adapter.rakumod').e, '不生成 adapter 源文件（只读计划）';
nok $tgt.e, '不创建 --target 目录';

# ---- 2) 独立校验器：合法回执 rc=0 ----
my $receipt-file = $root.add('receipt.json');
$receipt-file.spurt($out, :enc('utf8'));
my ($crc, $cout, $cerr) = run-checker($receipt-file.Str);
is $crc, 0, 'check-precomp-plan.raku 接受真实回执（rc=0）';
ok $cout.contains('ok'), '校验器人读输出 ok';
($crc, $cout, $cerr) = run-checker($receipt-file.Str, '--json');
is $crc, 0, '校验器 --json 模式 rc=0';
my $cj = from-json($cout);
ok $cj<ok>, '校验器 --json ok=true';
is-deeply $cj<errors>.List, ().List, '校验器 --json errors 为空';
is $cj<schema>.Str, 'raku-pm/precomp-plan', '校验器回显 schema';
is $cj<schema_version>.Int, 1, '校验器回显 schema_version';

# ---- 3) 无 suggest 的基线条目（快路径项目，不触发 entry→Reku） ----
my $plain = $root.add('plain');
$plain.add('lib').mkdir(:parents);
$plain.add('lib/PlainA.rakumod').spurt("unit module PlainA;\n", :enc('utf8'));
$plain.add('lib/PlainB.rakumod').spurt("unit module PlainB;\n", :enc('utf8'));
my %pmeta = %(
    name => 'PlainProbe', version => '0.1.0', auth => 'demo:plain',
    provides => { 'PlainA' => 'lib/PlainA.rakumod', 'PlainB' => 'lib/PlainB.rakumod' },
    depends => {},
);
$plain.add('META6.json').spurt(to-json(%pmeta, :sorted-keys), :enc('utf8'));
($rc, $out, $err) = run-cli("--target=$tgt", 'precomp', 'plan', $plain.Str, '--json');
is $rc, 0, '无 suggest 基线计划退出码 0';
my $rp = from-json($out);
is-deeply validate-receipt(%$rp).List, ().List, '无 suggest 基线回执通过契约校验';
is $rp<suggestions><consumed>, False, '未传 suggest → consumed=false';
is $rp<suggestions><schema>.Str, '', '未消费时 suggestions.schema 为空';
is $rp<suggestions><confidence>.Str, '', '未消费时 suggestions.confidence 为空';
is-deeply $rp<suggestions><applied_fields>.List, ().List, '未消费时 applied_fields 空';
is-deeply $rp<suggestions><draft><provides>.Hash, %(), '未消费时 draft.provides 空对象';
is-deeply $rp<suggestions><draft><precache>.Hash, %(), '未消费时 draft.precache 空对象';
is-deeply $rp<plan><modules>.List, ('PlainA', 'PlainB').List, 'auto+无 entry/preload → 全 provides';
is-deeply $rp<writes>.List, ().List, '基线回执 writes=[]';

# 同一份基线再跑 --mode=none：modules 空但 preload 仍透传（字段语义冻结）
($rc, $out, $err) = run-cli("--target=$tgt", 'precomp', 'plan', $plain.Str, '--mode=none', '--json');
is $rc, 0, '--mode=none 退出码 0';
my $rn = from-json($out);
is-deeply validate-receipt(%$rn).List, ().List, '--mode=none 回执通过契约校验';
is $rn<request><mode>.Str, 'none', 'request.mode=none';
is-deeply $rn<plan><modules>.List, ().List, '--mode=none → plan.modules 空';

# ---- 4) 错误信封：仍是完整 v1 信封，且 plan 空壳、writes=[] ----
my $empty-dir = $root.add('empty-dir');
$empty-dir.mkdir(:parents);
($rc, $out, $err) = run-cli("--target=$tgt", 'precomp', 'plan', $empty-dir.Str, '--json');
is $rc, 1, '缺 META6.json → 退出码 1';
my $re = from-json($out);
is-deeply validate-receipt(%$re).List, ().List, '错误信封（缺 META6）通过契约校验';
nok $re<ok>, '缺 META6 ok=false';
is $re<exit_code>.Int, 1, '错误信封 exit_code=1';
ok $re<error>.Str.contains('META6.json'), '错误信息指出缺 META6.json';
is-deeply $re<plan><modules>.List, ().List, '错误信封 plan.modules 空';
is-deeply $re<plan><provides>.Hash, %(), '错误信封 plan.provides 空对象';
is $re<plan><entry>.Str, '', '错误信封 plan.entry 空串';
is-deeply $re<writes>.List, ().List, '错误信封 writes=[]';

my $missing-suggest := $root.add('nope-suggest.json');
($rc, $out, $err) = run-cli("--target=$tgt", 'precomp', 'plan', $plain.Str,
                            "--from-suggest=$missing-suggest", '--json');
is $rc, 1, '缺 suggest 文件 → 退出码 1';
my $rm := from-json($out);
is-deeply validate-receipt(%$rm).List, ().List, '错误信封（缺 suggest）通过契约校验';
is $rm<suggestions><consumed>, False, '缺 suggest 文件 consumed=false';
ok $rm<request><from_suggest>.Str.ends-with('nope-suggest.json'), 'request.from_suggest 回显请求路径';

my $bad-schema = $root.add('suggest-bad-schema.json');
$bad-schema.spurt(to-json(%(schema => 'precache-suggest-2', ok => True,
                            meta6_draft => %()), :sorted-keys), :enc('utf8'));
($rc, $out, $err) = run-cli("--target=$tgt", 'precomp', 'plan', $plain.Str,
                            "--from-suggest=$bad-schema", '--json');
is $rc, 1, '坏 suggest schema → 退出码 1';
my $rb := from-json($out);
is-deeply validate-receipt(%$rb).List, ().List, '错误信封（坏 suggest schema）通过契约校验';
nok $rb<ok>, '坏 schema ok=false';
is $rb<suggestions><consumed>, True, '坏 schema 仍标记 consumed=true（已读入 JSON 对象）';
ok $rb<error>.Str.contains('precache-suggest-1'), '错误信息指出需要的 schema';

my $sug-fail = $root.add('suggest-ok-false.json');
$sug-fail.spurt(to-json(%(schema => 'precache-suggest-1', ok => False, error => 'Reku 不可用',
                         meta6_draft => %()), :sorted-keys), :enc('utf8'));
($rc, $out, $err) = run-cli("--target=$tgt", 'precomp', 'plan', $plain.Str,
                            "--from-suggest=$sug-fail", '--json');
is $rc, 1, 'suggest ok=false → 退出码 1';
my $rf := from-json($out);
is-deeply validate-receipt(%$rf).List, ().List, '错误信封（suggest ok=false）通过契约校验';
ok $rf<error>.Str.contains('Reku 不可用'), '透传 suggest 的 error 文本';

my $sug-nodraft = $root.add('suggest-no-draft.json');
$sug-nodraft.spurt(to-json(%(schema => 'precache-suggest-1', ok => True), :sorted-keys), :enc('utf8'));
($rc, $out, $err) = run-cli("--target=$tgt", 'precomp', 'plan', $plain.Str,
                            "--from-suggest=$sug-nodraft", '--json');
is $rc, 1, 'suggest 缺 meta6_draft → 退出码 1';
my $rd := from-json($out);
is-deeply validate-receipt(%$rd).List, ().List, '错误信封（缺 meta6_draft）通过契约校验';
ok $rd<error>.Str.contains('meta6_draft'), '错误信息指出缺 meta6_draft';

($rc, $out, $err) = run-cli("--target=$root.add('tgt-none')", 'precomp', 'plan', 'NoSuchPkgZZZ', '--json');
is $rc, 1, '未知包名 → 退出码 1';
my $ru := from-json($out);
is-deeply validate-receipt(%$ru).List, ().List, '错误信封（未知包）通过契约校验';
nok $ru<ok>, '未知包 ok=false';

# ---- 5) 校验器负向测试：合法回执逐项变异，必须被抓住 ----
my @mutations = (
    ('缺顶层 writes 字段', sub ($m) { $m<writes>:delete }, 'writes'),
    ('schema_version 漂移为 2', sub ($m) { $m<schema_version> = 2 }, 'schema_version'),
    ('schema 改名', sub ($m) { $m<schema> = 'raku-pm/precomp-plan-v2' }, 'schema'),
    ('command 改名', sub ($m) { $m<command> = 'precomp' }, 'command'),
    ('writes 非空', sub ($m) { $m<writes> = ['META6.json'] }, 'writes'),
    ('ok=false 但 exit_code 仍为 0', sub ($m) { $m<ok> = False }, 'exit_code'),
    ('ok=false 但 error 为空', sub ($m) { $m<ok> = False; $m<exit_code> = 1; $m<error> = '' }, 'error'),
    ('错误信封里 plan 非空壳', sub ($m) { $m<ok> = False; $m<exit_code> = 1; $m<error> = 'boom'; $m<plan><modules> = ['X'] }, '错误信封'),
    ('plan.modules 类型错误', sub ($m) { $m<plan><modules> = 'Fixture::CLI' }, 'plan.modules'),
    ('plan.bins 元素缺字段', sub ($m) { $m<plan><bins> = [%(name => 'x')] }, 'plan.bins'),
    ('draft.write_ready 类型错误', sub ($m) { $m<suggestions><draft><write_ready> = 'yes' }, 'write_ready'),
    ('applied_fields 未排序', sub ($m) { $m<suggestions><applied_fields> = $m<suggestions><applied_fields>.reverse.List }, '字典序'),
    ('suggestions.source 与 request 不一致', sub ($m) { $m<suggestions><source> = 'C:/elsewhere.json' }, 'request.from_suggest'),
    ('缺 source.auth（字段冻结）', sub ($m) { $m<source><auth>:delete }, '字段冻结'),
    ('多出未知顶层字段', sub ($m) { $m<extra> = 1 }, '字段冻结'),
    ('duration_s 为负', sub ($m) { $m<duration_s> = -1 }, 'duration_s'),
    ('started_at 非 ISO-8601', sub ($m) { $m<started_at> = 'yesterday' }, 'ISO-8601'),
    ('未消费 suggest 却带 draft', sub ($m) { $m<suggestions><consumed> = False }, '未消费'),
    ('consumed=true 但 schema 未回显', sub ($m) { $m<suggestions><schema> = '' }, 'precache-suggest-1'),
    ('plan.provides 值类型错误', sub ($m) { $m<plan><provides><Fixture::CLI> = 42 }, 'plan.provides'),
);
for @mutations -> ($label, &mutator, $needle) {
    my $m = clone-hash($r);
    &mutator($m);
    my @e = validate-receipt(%$m).List;
    ok @e.elems > 0, "校验器抓住：{$label}";
    ok @e.join(' | ').contains($needle), "报错指明：{$label}（含「{$needle}」）";
}

# ---- 6) 校验器 CLI 反例：坏回执 rc=1，--json 输出 ok=false ----
my $bad-receipt := clone-hash($r);
$bad-receipt<writes> = ['META6.json'];
$bad-receipt<schema_version> = 9;
my $bad-file = $root.add('bad-receipt.json');
$bad-file.spurt(to-json($bad-receipt, :sorted-keys), :enc('utf8'));
($crc, $cout, $cerr) = run-checker($bad-file.Str);
is $crc, 1, '校验器对坏回执 rc=1';
ok $cout.contains('FAIL'), '校验器人读输出 FAIL';
ok $cout.contains('writes'), '校验器报出 writes 违规';
ok $cout.contains('schema_version'), '校验器报出 schema_version 违规';
($crc, $cout, $cerr) = run-checker($bad-file.Str, '--json');
is $crc, 1, '校验器 --json 对坏回执 rc=1';
my $cbj := from-json($cout);
nok $cbj<ok>, '校验器 --json ok=false';
ok $cbj<errors>.elems >= 2, '校验器列出全部违规';
is $cbj<schema_version>.Int, 9, '校验器回显实际 schema_version';

my $not-json = $root.add('not-json.json');
$not-json.spurt('not json', :enc('utf8'));
($crc, $cout, $cerr) = run-checker($not-json.Str);
is $crc, 1, '校验器对非 JSON 文件 rc=1';

($crc, $cout, $cerr) = run-checker($root.add('missing.json').Str);
is $crc, 1, '校验器对不存在文件 rc=1';

# 校验器从 stdin 读（管道消费场景）
my $p = run($raku, $checker, '-', :in, :out, :err);
$p.in.print($out);
$p.in.close;
my Str $pout := $p.out.slurp(:close);
is $p.exitcode, 0, '校验器可从未命名 stdin 读回执（rc=0）';
ok $pout.contains('ok'), 'stdin 校验输出 ok';

done-testing;
