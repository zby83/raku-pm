use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::NativeLib;

# 回归：normalize 必须把「同一逻辑库的多平台候选」归并成一个逻辑名，并丢弃别的
# 平台的候选。否则 raku-pm 自装时（自身 MD5 声明了一组 libcrypto 多平台候选）
# 会把 libcrypto.dylib / libcrypto.3.dylib / libcrypto-3-x64.dll / libcrypto.so.1.1
# 全判成「缺失」而放弃安装 —— 其实这些候选是「任一存在即满足」的 OR 关系。
#
# 用 NativeLib.new(:os<...>) 强制平台，让三条平台分支在同一台机器上都被覆盖
# （os-key 尊重 $.os，绕过本机真实 $*DISTRO）。

plan 12;

# ---- Linux：crypto 多平台候选应归并成 'crypto'，且非 Linux 候选被丢弃 ----
{
    my $nl = RakuPM::NativeLib.new(:os<linux>);
    my @raw = <libcrypto libcrypto.so libcrypto.so.3 libcrypto.so.1.1
               libcrypto.dylib libcrypto.3.dylib libcrypto-3-x64.dll>;
    my @got = $nl.normalize(@raw);
    is @got.sort.join(','), 'crypto',
       'Linux：crypto 多平台候选归并为单一逻辑名 crypto';
    nok @got.grep({ $_ ~~ /\.dylib/ || $_ ~~ /\.dll/ }),
       'Linux：macOS/Windows 候选被丢弃';
}

# ---- macOS：同样归并为 crypto，且 .so / .dll 候选被丢弃 ----
{
    my $nl = RakuPM::NativeLib.new(:os<darwin>);
    my @raw = <libcrypto libcrypto.so libcrypto.so.3 libcrypto.so.1.1
               libcrypto.dylib libcrypto.3.dylib libcrypto-3-x64.dll>;
    my @got = $nl.normalize(@raw);
    is @got.sort.join(','), 'crypto',
       'macOS：crypto 多平台候选归并为单一逻辑名 crypto';
    nok @got.grep({ $_ ~~ /\.so/ || $_ ~~ /\.dll/ }),
       'macOS：Linux/Windows 候选被丢弃';
}

# ---- Windows：同样归并为 crypto，且 .so / .dylib 候选被丢弃 ----
{
    my $nl = RakuPM::NativeLib.new(:os<win32>);
    my @raw = <libcrypto libcrypto.so libcrypto.so.3 libcrypto.so.1.1
               libcrypto.dylib libcrypto.3.dylib libcrypto-3-x64.dll>;
    my @got = $nl.normalize(@raw);
    is @got.sort.join(','), 'crypto',
       'Windows：crypto 多平台候选归并为单一逻辑名 crypto';
    nok @got.grep({ $_ ~~ /\.so/ || $_ ~~ /\.dylib/ }),
       'Windows：Linux/macOS 候选被丢弃';
}

# ---- 未知库、无扩展名：原样保留（走通用命名规则，不误并）----
{
    my $nl = RakuPM::NativeLib.new(:os<linux>);
    my @raw = <duckdb zzz-rakupm-absent-lib>;
    my @got = $nl.normalize(@raw);
    is @got.sort.join(','), 'duckdb,zzz-rakupm-absent-lib',
       '未知/无扩展名库原样保留，不被误并';
}

# ---- 单一平台无关库名保持不变（Duckie 的 is native('duckdb') 不被改动）----
{
    my $nl = RakuPM::NativeLib.new(:os<linux>);
    my @single = <duckdb>;
    my @got = $nl.normalize(@single);
    is @got.sort.join(','), 'duckdb',
       '单一平台无关库名保持不变';
}

# ---- Windows 系统自带 DLL 裸名（kernel32 等）仅 Windows 视为依赖 ----
# 回归：Rakuish 1.38.2 有 Sys/WinJob、Sys/Term、Sys/Console、Snapshot 四个
# Windows 专属模块写 is native('kernel32')（裸名，无 .dll 尾巴）。Linux 上
# 若把裸名当硬依赖，会去找 libkernel32.so → 找不到 → 整个安装被误杀回滚。
{
    my @raw = <kernel32 user32 gdi32 ntdll shell32 advapi32 ws2_32
               libcrypto.libfoo>;
    my $linux = RakuPM::NativeLib.new(:os<linux>).normalize(@raw);
    is $linux.join(','), 'libcrypto.libfoo',
       'Linux：Windows 系统 DLL 裸名（kernel32/user32/…）被丢弃，仅剩非系统库';

    my $darwin = RakuPM::NativeLib.new(:os<darwin>).normalize(@raw);
    is $darwin.join(','), 'libcrypto.libfoo',
       'macOS：Windows 系统 DLL 裸名被丢弃';

    my $win = RakuPM::NativeLib.new(:os<win32>).normalize(@raw);
    is $win.sort.join(','),
       'advapi32,gdi32,kernel32,libcrypto.libfoo,ntdll,shell32,user32,ws2_32',
       'Windows：kernel32 等系统 DLL 裸名保留（本是系统自带，无需安装）';
}

# ---- 大小写不敏感：KERNEL32 / Kernel32 同样被丢弃 ----
{
    my $nl = RakuPM::NativeLib.new(:os<linux>);
    my @got = $nl.normalize(<KERNEL32 Kernel32 kernel32>);
    is @got.join(','), '', 'Linux：KERNEL32 大小写变体也被丢弃（DLL 名不分大小写）';
}
