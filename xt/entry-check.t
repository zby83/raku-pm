use Test;
use File::Temp;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Installer;
use RakuPM::Store;
use RakuPM::Fs;

# 入口体检：Windows 上 `raku-pm.exe`（zef/CUR 时代留下的）会遮蔽 raku-pm 自己写的
# bash/.bat wrapper —— PATHEXT 里 .EXE 优先，于是 self-upgrade 装完新版、账本与
# store 都更新了，用户敲 `raku-pm` 跑的还是旧版（本机实测 0.46.1）。
# 体检要认出「实际会被执行的那份」，把不是自己写的那个**改名备份**（可逆）。
#
# 放 xt/ 而非 t/：失败分支会打印 `⚠`，而 t/ 有洁净度硬约束（zef install 会跑 t/）。

plan 8;

my $root = $*TMPDIR.add("rakupm-entry-{$*PID}");
LEAVE { rm-tree($root) if $root.defined && $root.e }

my $inst = RakuPM::Installer.new(
    :target($root.add('target')),
    :store(RakuPM::Store.new(:root($root.add('store')))),
);

# ---------- 场景 1：残留的 .exe 遮蔽自写的 .bat ----------
{
    my $d = $root.add('bin1');
    mkdir-p($d);
    $d.add('raku-pm.exe').spurt('FAKE-OLD-EXE');
    $d.add('raku-pm.bat').spurt('FAKE-OUR-BAT');

    $inst.ensure-bin-entry('raku-pm', :dir($d));

    ok !$d.add('raku-pm.exe').e, '场景1：遮蔽用的 .exe 已从原位置移走';
    ok $d.add('raku-pm.exe.zef-old').e, '场景1：以 .zef-old 备份保留（可逆，没删数据）';
    is $d.add('raku-pm.exe.zef-old').slurp, 'FAKE-OLD-EXE', '场景1：备份内容与原文件一致';
    ok $d.add('raku-pm.bat').e, '场景1：自写的 .bat 原样保留';
}

# ---------- 场景 2：幂等 ----------
{
    my $d = $root.add('bin1');
    my $before = $d.dir.map(*.basename).sort.List;
    $inst.ensure-bin-entry('raku-pm', :dir($d));
    is $d.dir.map(*.basename).sort.List, $before, '场景2：重复执行幂等（不产生新文件）';
}

# ---------- 场景 3：本来就只有自写的 wrapper → 一个都不动 ----------
{
    my $d = $root.add('bin3');
    mkdir-p($d);
    $d.add('raku-pm').spurt('OUR-BASH');
    $d.add('raku-pm.bat').spurt('OUR-BAT');
    $inst.ensure-bin-entry('raku-pm', :dir($d));
    is $d.dir.map(*.basename).sort.List, ('raku-pm', 'raku-pm.bat'),
       '场景3：全是自写的 → 不动手';
}

# ---------- 场景 4：没有自写 wrapper（promote 失败等）→ 也不能接管 ----------
# 否则把唯一入口改名走，用户会连命令都没有 —— 比遮蔽更糟。
{
    my $d = $root.add('bin4');
    mkdir-p($d);
    $d.add('raku-pm.exe').spurt('ONLY-EXE');
    $inst.ensure-bin-entry('raku-pm', :dir($d));
    ok $d.add('raku-pm.exe').e, '场景4：没有自写 wrapper 时不接管（避免制造「没入口」）';
}

# ---------- 场景 5：别的命令不受牵连 ----------
{
    my $d = $root.add('bin5');
    mkdir-p($d);
    $d.add('raku-pm.bat').spurt('OURS');
    $d.add('zef.exe').spurt('OTHER-TOOL');
    $inst.ensure-bin-entry('raku-pm', :dir($d));
    ok $d.add('zef.exe').e, '场景5：别的命令（zef.exe）不被牵连';
}
