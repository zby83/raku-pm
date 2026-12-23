use Test;
use RakuPM::Distribution;
use RakuPM::Store;
use RakuPM::Installer;
use RakuPM::Fs;

# launcher 回收：store 条目被 clean / uninstall 删掉后，指向它的
# raku-pm launcher（bash/.bat/.ps1，硬编码 store 路径）必须连坐删掉，
# 否则用户一敲命令就报 "Failed to stat file"（Rakuish 1.38.0 事故现场）。
#
# 判据（launcher-files-for）：
#   · 只认 raku-pm 生成的（内容含 "raku-pm launcher" 抬头注释）；
#   · 且文本里含 <store-root>\<name>\<version>\ 这一段路径；
#   · 绝不碰用户自己写的脚本 / 指向其它版本的 launcher。

my $tmp = $*TMPDIR.add("_t-launcher-{$*PID}-" ~ now.floor);
END { try { rm-tree($tmp) if $tmp.d } }

sub json-dist($name, $v) {
    RakuPM::Distribution.new(:name($name), :version($v), :auth('t:me'),
                             :provides(['JSON']));
}

my $src = $tmp.add('src');
$src.add('lib').mkdir;
$src.add('lib/JSON.rakumod').spurt("unit module JSON;\n");
$src.add('META6.json').spurt(q:to/META/);
    { "name": "JSON", "version": "1.0.0", "auth": "t:me",
      "provides": { "JSON": "lib/JSON.rakumod" } }
    META

my $store = RakuPM::Store.new(:root($tmp.add('store')));
my $inst  = RakuPM::Installer.new(:target($tmp), :store($store));
$store.put(json-dist('JSON', '1.0.0'), $src);

# ---- 造出三份指向 JSON 1.0.0 的 launcher（模仿 write-dist-wrapper 产物）----
my $entry = $tmp.add('store').add('JSON').add('1.0.0').add('bin').add('json.raku');
$entry.parent.mkdir;
$entry.spurt("#!/usr/bin/env raku\nuse JSON;\n");

my $bin-dir = $tmp.add('bin');
mkdir-p($bin-dir);

sub launcher(Str $body, Str $name) {
    $bin-dir.add($name).spurt($body);
}

my $store-abs := $store.root.absolute;
my $needle    := $store-abs ~ '/' ~ 'JSON' ~ '/' ~ '1.0.0' ~ '/';
launcher("#!/usr/bin/env bash\n# raku-pm launcher for JSON 1.0.0\nSRC='{$needle}bin/json.raku'\nexec raku \"\$SRC\" \"\$@\"\n", 'json');
launcher("@echo off\r\nrem raku-pm launcher for JSON 1.0.0 (Windows cmd/PowerShell)\r\nset \"RAKUPM_ENTRY={$needle}bin/json.raku\"\r\n", 'json.bat');
launcher("# raku-pm launcher for JSON 1.0.0 (PowerShell)\n\$RAKUPM_ENTRY = '{$needle}bin/json.raku'\n", 'json.ps1');

# 干扰项：指向另一版本、用户自写脚本、非 raku-pm 生成
launcher("#!/usr/bin/env bash\n# raku-pm launcher for JSON 2.0.0\nSRC='{$store-abs}/JSON/2.0.0/bin/json.raku'\n", 'other-ver');
$bin-dir.add('mine').spurt("#!/bin/bash\n# my own script, points at {$needle}bin/json.raku\n");
$bin-dir.add('weird').spurt("SRC='{$needle}bin/json.raku'\nno-raku-pm-comment\n");

# ---- launcher-files-for 判据 ----
my @found = $inst.launcher-files-for('JSON', '1.0.0');
is @found.elems, 3, '找出三份指向目标条目的 launcher（bash/.bat/.ps1）';
my @names = @found.map(*.basename).sort;
is @names.join(','), 'json,json.bat,json.ps1',
   '命中的正好是 json / json.bat / json.ps1（不含干扰项）';

# ---- remove-dist-wrappers 删除 ----
$inst.remove-dist-wrappers('JSON', '1.0.0');
nok $bin-dir.add('json').e, 'json 被删';
nok $bin-dir.add('json.bat').e, 'json.bat 被删';
nok $bin-dir.add('json.ps1').e, 'json.ps1 被删';
ok  $bin-dir.add('other-ver').e, '指向其它版本的 launcher 不受影响';
ok  $bin-dir.add('mine').e, '用户自写脚本不受影响';
ok  $bin-dir.add('weird').e, '无 raku-pm 标记的文件不受影响';

# ---- uninstall 联动：删 store 快照时连坐删 launcher ----
{
    # 重新铺一份 store 条目 + 三份 launcher
    $store.put(json-dist('JSON', '1.0.0'), $src);
    launcher("#!/usr/bin/env bash\n# raku-pm launcher for JSON 1.0.0\nSRC='{$needle}bin/json.raku'\nexec raku \"\$SRC\" \"\$@\"\n", 'json');
    launcher("@echo off\r\nrem raku-pm launcher for JSON 1.0.0 (Windows cmd/PowerShell)\r\nset \"RAKUPM_ENTRY={$needle}bin/json.raku\"\r\n", 'json.bat');
    launcher("# raku-pm launcher for JSON 1.0.0 (PowerShell)\n\$RAKUPM_ENTRY = '{$needle}bin/json.raku'\n", 'json.ps1');

    $inst.install(json-dist('JSON', '1.0.0'));
    ok $bin-dir.add('json').e, '前提：uninstall 前 launcher 还在';

    $inst.uninstall('JSON');
    nok $store.has('JSON', '1.0.0'), 'uninstall 默认清 store 快照';
    nok $bin-dir.add('json').e, 'uninstall 后 json 连坐删除';
    nok $bin-dir.add('json.bat').e, 'uninstall 后 json.bat 连坐删除';
    nok $bin-dir.add('json.ps1').e, 'uninstall 后 json.ps1 连坐删除';
    ok  $bin-dir.add('other-ver').e, 'uninstall 不影响其它版本 launcher';
}

# ---- uninstall --keep-store 不删 launcher ----
{
    $store.put(json-dist('JSON', '1.0.0'), $src);
    launcher("#!/usr/bin/env bash\n# raku-pm launcher for JSON 1.0.0\nSRC='{$needle}bin/json.raku'\nexec raku \"\$SRC\" \"\$@\"\n", 'json');

    $inst.install(json-dist('JSON', '1.0.0'));
    $inst.uninstall('JSON', :keep-store);
    ok $store.has('JSON', '1.0.0'), '--keep-store 保留 store 快照';
    ok $bin-dir.add('json').e, '--keep-store 时 launcher 保留（store 还在，不算悬空）';
}

done-testing;
