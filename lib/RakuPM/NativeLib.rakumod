# RakuPM::NativeLib — 跨系统的本地库（:from<native>）解析
#
# 为什么需要这个模块：META6.json 里的 `sqlite3:from<native>` 只写了个【逻辑名】，
# 而真正要加载的文件在不同操作系统上长得完全不一样：
#
#   sqlite3 → Linux  libsqlite3.so        （/usr/lib/x86_64-linux-gnu/ 等）
#           → macOS  libsqlite3.dylib     （/opt/homebrew/lib、/usr/lib 等）
#           → Windows sqlite3.dll         （PATH 上的目录、System32、vcpkg 的 bin）
#
# 而且找库的【路径集合】也随系统不同。这个模块负责三件事：
#   1. 逻辑名 → 本系统上的真实文件名（已知库查表，未知库走通用命名规则）
#   2. 本系统的库搜索路径
#   3. 探测是否已安装，没装则给出本系统（Linux 还细分发行版）的安装命令
#
# 对应真实世界里 zef 的做法：zef 自己不管本地库，是 NativeLibs 这个发行版
# （github:raku-community-modules/NativeLibs）在做类似的事。

use RakuPM::Fs;

# ============ heredoc / 多行字符串识别（runtime-native-libs 专用）============
#
# 【为什么需要】逐行扫描器看不出「这一行其实在字符串里」。heredoc 的正文若含
# 以 `=` 开头的行（内嵌 Markdown / 配置片段 / 文档片段都很常见），会被误判成
# POD 缩写块 —— 而缩写块按 Raku 规则要到【空行】才结束，于是紧随其后的
# 真实 `is native(...)` 声明会被一起吞掉（实测：漏报真实依赖 → 不报缺库 →
# 安装照跑 → 运行期才以 Slip(Empty) / Cannot locate native library 崩，
# 正是这个检查本来要消灭的失败形态）。
# 所以要把 heredoc 正文整段跳过：识别起始行并取出【结束定界符】。
#
# 支持的写法（生态里实际会出现的）：
#   q:to/END/    qq:to«END»    Q:to[END]    q:to(END)    q:to{END}
#   :to<END>     :heredoc<END>      裸 to/END/
# 认不出就返回空串 = 按普通代码行处理（行为与修复前一致，不会更糟）。
#
# 已知边界（诚实声明）：一行里若有两个 heredoc（Raku 允许），只跟踪第一个；
# 定界符直到文件结束都没出现时，剩余内容会被跳过（宁可漏报也不误报 ——
# 误报会让安装直接中止，正是 0.41.x 那个自锁死循环的成因）。

my %HEREDOC-CLOSE =
    '<' => '>', '[' => ']', '(' => ')', '{' => '}', '«' => '»',
    "'" => "'", '"' => '"', '/' => '/', '|' => '|', '!' => '!';

# 从下标 $i 起（跳过空白）读一对定界符，返回其中的【结束定界符】；读不出返回空串。
my sub delim-after(Str $line, Int $i --> Str) {
    my $j = $i;
    while $j < $line.chars && $line.substr($j, 1) ~~ /\s/ { $j++ }
    return '' if $j >= $line.chars;
    my $open  = $line.substr($j, 1);
    my $close = %HEREDOC-CLOSE{$open};
    return '' unless $close.defined;
    my $rest = $line.substr($j + 1);
    my $e    = $rest.index($close);
    return '' unless $e.defined;
    $rest.substr(0, $e)
}

# 这一行是否是 heredoc / 多行字符串的起始？是则返回结束定界符，否则空串。
my sub heredoc-delim(Str $line --> Str) {
    # ① 带冒号的写法（q:to / :to / :heredoc）——无歧义，直接找
    for ':heredoc', ':to' -> $kw {
        my $at = $line.index($kw);
        next unless $at.defined;
        # 前一个字符必须是 q/Q（q:to）或一个「分隔位」（行首 / 空白 / ( = ,），
        # 借此排除 `say ":to/x/"` 这类「字符串字面量里出现 :to」的误判。
        my $prev = $at > 0 ?? $line.substr($at - 1, 1) !! '';
        next unless $prev eq '' || $prev ~~ /^ <[qQ\s(=,]> $/;
        my $d = delim-after($line, $at + $kw.chars);
        return $d if $d.chars;
    }
    # ② 裸 to/END/ 写法：可能出现在行中任意位置，逐个候选试。
    #    靠「前一个字符是分隔位」+「后面真的是 开括号…闭括号」两道校验挡住误判。
    my $from = 0;
    loop {
        my $at = $line.index('to', $from);
        last unless $at.defined;
        $from = $at + 1;
        my $prev = $at > 0 ?? $line.substr($at - 1, 1) !! '';
        next unless $prev eq '' || $prev ~~ /^ <[\s(=,]> $/;
        my $d = delim-after($line, $at + 2);
        return $d if $d.chars;
    }
    ''
}

unit class RakuPM::NativeLib;

# ============ 已知库表 ============
#
# 逻辑名就是 :from<native> 前面写的那个名字。
#   files.<系统> = 该库在此系统上的可能文件名（按可能性从高到低）
#   pkgs.<系统或发行版族> = 安装命令
#
# 只收录生态里真正常见的库；不在表里的走下面的通用命名规则。
my %LIBS =
    'sqlite3' => %(
        files => %( win32  => ['sqlite3.dll'],
                    darwin => ['libsqlite3.dylib', 'libsqlite3.0.dylib'],
                    linux  => ['libsqlite3.so', 'libsqlite3.so.0'] ),
        pkgs  => %( win32  => 'vcpkg install sqlite3（或 choco install sqlite）',
                    darwin => 'brew install sqlite',
                    debian => 'apt install libsqlite3-dev',
                    rhel   => 'dnf install sqlite-devel（CentOS 7 用 yum）',
                    arch   => 'pacman -S sqlite',
                    alpine => 'apk add sqlite-dev',
                    suse   => 'zypper install sqlite3-devel' ),
    ),
    'ssl' => %(
        files => %( win32  => ['libssl-3-x64.dll', 'libssl-1_1-x64.dll',
                               'ssleay32.dll'],
                    darwin => ['libssl.dylib'],
                    linux  => ['libssl.so', 'libssl.so.3', 'libssl.so.1.1'] ),
        pkgs  => %( win32  => 'vcpkg install openssl',
                    darwin => 'brew install openssl',
                    debian => 'apt install libssl-dev',
                    rhel   => 'dnf install openssl-devel',
                    arch   => 'pacman -S openssl',
                    alpine => 'apk add openssl-dev',
                    suse   => 'zypper install libopenssl-devel' ),
    ),
    'crypto' => %(
        files => %( win32  => ['libcrypto-3-x64.dll', 'libcrypto-1_1-x64.dll',
                               'libeay32.dll'],
                    darwin => ['libcrypto.dylib'],
                    linux  => ['libcrypto.so', 'libcrypto.so.3', 'libcrypto.so.1.1'] ),
        pkgs  => %( win32  => 'vcpkg install openssl',
                    darwin => 'brew install openssl',
                    debian => 'apt install libssl-dev',
                    rhel   => 'dnf install openssl-devel',
                    arch   => 'pacman -S openssl',
                    alpine => 'apk add openssl-dev',
                    suse   => 'zypper install libopenssl-devel' ),
    ),
    'libffi' => %(
        files => %( win32  => ['libffi-8.dll', 'libffi-7.dll', 'libffi.dll'],
                    darwin => ['libffi.dylib'],
                    linux  => ['libffi.so', 'libffi.so.8', 'libffi.so.7'] ),
        pkgs  => %( win32  => 'vcpkg install libffi',
                    darwin => 'brew install libffi',
                    debian => 'apt install libffi-dev',
                    rhel   => 'dnf install libffi-devel',
                    arch   => 'pacman -S libffi',
                    alpine => 'apk add libffi-dev',
                    suse   => 'zypper install libffi-devel' ),
    ),
    'curl' => %(
        files => %( win32  => ['libcurl.dll', 'libcurl-4.dll'],
                    darwin => ['libcurl.dylib'],
                    linux  => ['libcurl.so', 'libcurl.so.4'] ),
        pkgs  => %( win32  => 'vcpkg install curl',
                    darwin => 'brew install curl',
                    debian => 'apt install libcurl4-openssl-dev',
                    rhel   => 'dnf install libcurl-devel',
                    arch   => 'pacman -S curl',
                    alpine => 'apk add curl-dev',
                    suse   => 'zypper install libcurl-devel' ),
    ),
    'zlib' => %(
        files => %( win32  => ['zlib1.dll', 'zlib.dll'],
                    darwin => ['libz.dylib'],
                    linux  => ['libz.so', 'libz.so.1'] ),
        pkgs  => %( win32  => 'vcpkg install zlib',
                    darwin => 'brew install zlib',
                    debian => 'apt install zlib1g-dev',
                    rhel   => 'dnf install zlib-devel',
                    arch   => 'pacman -S zlib',
                    alpine => 'apk add zlib-dev',
                    suse   => 'zypper install zlib-devel' ),
    ),
    'xml2' => %(
        files => %( win32  => ['libxml2.dll', 'libxml2-2.dll'],
                    darwin => ['libxml2.dylib'],
                    linux  => ['libxml2.so', 'libxml2.so.2'] ),
        pkgs  => %( win32  => 'vcpkg install libxml2',
                    darwin => 'brew install libxml2',
                    debian => 'apt install libxml2-dev',
                    rhel   => 'dnf install libxml2-devel',
                    arch   => 'pacman -S libxml2',
                    alpine => 'apk add libxml2-dev',
                    suse   => 'zypper install libxml2-devel' ),
    ),
    'pq' => %(
        files => %( win32  => ['libpq.dll'],
                    darwin => ['libpq.dylib'],
                    linux  => ['libpq.so', 'libpq.so.5'] ),
        pkgs  => %( win32  => 'vcpkg install libpq（或装 PostgreSQL 官方安装包）',
                    darwin => 'brew install libpq',
                    debian => 'apt install libpq-dev',
                    rhel   => 'dnf install libpq-devel',
                    arch   => 'pacman -S postgresql-libs',
                    alpine => 'apk add libpq-dev',
                    suse   => 'zypper install postgresql-devel' ),
    ),
    'mysqlclient' => %(
        files => %( win32  => ['libmysql.dll'],
                    darwin => ['libmysqlclient.dylib'],
                    linux  => ['libmysqlclient.so', 'libmariadb.so'] ),
        pkgs  => %( win32  => 'vcpkg install libmysql',
                    darwin => 'brew install mysql-client',
                    debian => 'apt install libmysqlclient-dev（或 default-libmysqlclient-dev）',
                    rhel   => 'dnf install mysql-devel',
                    arch   => 'pacman -S mariadb-libs',
                    alpine => 'apk add mariadb-dev',
                    suse   => 'zypper install libmysqlclient-devel' ),
    ),
    'uv' => %(
        files => %( win32  => ['libuv.dll', 'uv.dll'],
                    darwin => ['libuv.dylib'],
                    linux  => ['libuv.so', 'libuv.so.1'] ),
        pkgs  => %( win32  => 'vcpkg install libuv',
                    darwin => 'brew install libuv',
                    debian => 'apt install libuv1-dev',
                    rhel   => 'dnf install libuv-devel',
                    arch   => 'pacman -S libuv',
                    alpine => 'apk add libuv-dev',
                    suse   => 'zypper install libuv-devel' ),
    ),
    'gmp' => %(
        files => %( win32  => ['libgmp-10.dll', 'libgmp.dll'],
                    darwin => ['libgmp.dylib'],
                    linux  => ['libgmp.so', 'libgmp.so.10'] ),
        pkgs  => %( win32  => 'vcpkg install gmp',
                    darwin => 'brew install gmp',
                    debian => 'apt install libgmp-dev',
                    rhel   => 'dnf install gmp-devel',
                    arch   => 'pacman -S gmp',
                    alpine => 'apk add gmp-dev',
                    suse   => 'zypper install gmp-devel' ),
    ),
    'ncurses' => %(
        files => %( win32  => ['pdcurses.dll'],
                    darwin => ['libncurses.dylib', 'libncursesw.dylib'],
                    linux  => ['libncursesw.so', 'libncurses.so',
                               'libncursesw.so.6', 'libncurses.so.6'] ),
        pkgs  => %( win32  => 'vcpkg install pdcurses',
                    darwin => 'brew install ncurses',
                    debian => 'apt install libncurses-dev',
                    rhel   => 'dnf install ncurses-devel',
                    arch   => 'pacman -S ncurses',
                    alpine => 'apk add ncurses-dev',
                    suse   => 'zypper install ncurses-devel' ),
    ),
    'odbc' => %(
        files => %( win32  => ['odbc32.dll'],
                    darwin => ['libodbc.dylib', 'libiodbc.dylib'],
                    linux  => ['libodbc.so', 'libodbc.so.2'] ),
        pkgs  => %( win32  => 'Windows 自带（ODBC Driver Manager）；驱动需另行安装',
                    darwin => 'brew install unixodbc',
                    debian => 'apt install unixodbc-dev',
                    rhel   => 'dnf install unixODBC-devel',
                    arch   => 'pacman -S unixodbc',
                    alpine => 'apk add unixodbc-dev',
                    suse   => 'zypper install unixODBC-devel' ),
    ),
;

# Linux 发行版族：把 $*DISTRO.name / desc 里的关键词归到包管理器族。
# 因为 apt / dnf / pacman / apk / zypper 的包名各不相同，给错命令等于没给。
my %FAMILY =
    debian => ('debian', 'ubuntu', 'mint', 'raspbian', 'pop', 'elementary',
               'kali', 'devuan'),
    rhel   => ('rhel', 'centos', 'fedora', 'rocky', 'almalinux', 'amzn',
               'redhat', 'amazon'),
    arch   => ('arch', 'manjaro', 'endeavouros', 'artix', 'garuda'),
    alpine => ('alpine',),
    suse   => ('suse', 'opensuse', 'sled'),
;

# ============ 系统识别 ============

# os / distro 可强制指定（默认自动探测）。
# 用途有二：一是让三套规则在同一台机器上都能被测试覆盖，
# 二是 `raku-pm native foo --os=linux` 能查另一台机器该装什么。
has Str $.os     = '';
has Str $.distro = '';

# 'win32' | 'darwin' | 'linux'（其余 Unix 也归到 linux 这一支，规则一致）
method os-key(--> Str) {
    $!os && $!os.lc ne 'auto' ?? $!os.lc !! self!detect-os
}

method !detect-os(--> Str) {
    return 'win32'  if $*DISTRO.is-win;
    my $n = ($*DISTRO.name // '').lc;
    return 'darwin' if $n.contains('macos') || $n.contains('darwin') || $n.contains('osx');
    'linux'
}

method os-label(--> Str) {
    given self.os-key {
        when 'win32'  { 'Windows' }
        when 'darwin' { 'macOS'   }
        default       { 'Linux/Unix' }
    }
}

# Linux 发行版族（debian/rhel/arch/alpine/suse），认不出来就给泛用 'linux'。
# 只在 Linux 上有意义；Windows/macOS 请直接用 package-key。
method !linux-family(--> Str) {
    return 'linux' unless self.os-key eq 'linux';
    my $n = ($!distro || $*DISTRO.name // '').lc;
    # 强制指定 distro 时不再参考 desc，避免真实机器的描述串干扰测试结果
    my $d = $!distro.chars ?? '' !! ($*DISTRO.desc // '').lc;
    for %FAMILY.kv -> $fam, @names {
        return $fam if @names.first({ $n.contains($_) || $d.contains($_) });
    }
    'linux'
}

# 决定用哪套安装命令的键：
#   Windows → 'win32'，macOS → 'darwin'，Linux → 发行版族（debian/rhel/arch…）
method package-key(--> Str) {
    self.os-key eq 'linux' ?? self!linux-family !! self.os-key
}

# ============ 文件名解析 ============

# 逻辑名 → 本系统上的候选文件名（按可能性从高到低）
method candidates(Str $lib --> List) {
    my $key = $lib.trim;
    return () unless $key.chars;

    # 已经带了扩展名的（有人直接写 libfoo.so），原样用，别再加前缀后缀
    return ($key,) if $key ~~ /\.(so|dll|dylib)($|\.\d)/;

    my $t = %LIBS{$key};
    if $t && $t<files>{self.os-key} -> @known {
        return @known.List;
    }

    # 未知库：走通用命名规则。注意 Windows 是「不需要 lib 前缀」的那一支。
    given self.os-key {
        when 'win32'  { ("$key.dll", "lib$key.dll") }
        when 'darwin' { ("lib$key.dylib", "$key.dylib") }
        default       { ("lib$key.so", "$key.so") }
    }
}

# ============ 搜索路径 ============

# 本系统的库搜索路径（按可能性排序）
method search-paths(--> List) {
    my @raw = do given self.os-key {
        when 'win32' {
            # Windows 找 DLL 的顺序：① 可执行文件所在目录 ② 系统目录 ③ PATH …
            # ① 正是【rakudo 的 bin 目录】（raku.exe 就在那儿）——
            #    zef / 各发行版常把配套的 DLL 直接放在 <rakudo>/bin 下
            #    （本机实测就有 moar.dll / readline.dll / libwinpthread-1.dll …），
            #    NativeCall 加载时也能找到，但 raku-pm 的检查原先只看 PATH 与
            #    系统目录，于是把一个【明明可用】的库报成「未找到」。
            #    所以这一项必须放进来，且优先于 PATH。
            ( self!rakudo-bin-dirs,
              'C:/Windows/System32', 'C:/Windows/SysWOW64',
              self!env-dirs('PATH', ';'),
              'C:/vcpkg/installed/x64-windows/bin',
              'C:/vcpkg/installed/x86-windows/bin',
            ).flat
        }
        when 'darwin' {
            ( self!env-dirs('DYLD_LIBRARY_PATH', ':'),
              self!env-dirs('DYLD_FALLBACK_LIBRARY_PATH', ':'),
              '/opt/homebrew/lib',      # Apple Silicon 的 Homebrew
              '/usr/local/lib',         # Intel Mac 的 Homebrew
              '/opt/local/lib',         # MacPorts
              '/usr/lib',
            ).flat
        }
        default {
            ( self!env-dirs('LD_LIBRARY_PATH', ':'),
              '/usr/local/lib', '/usr/lib', '/lib',
              '/usr/lib64', '/lib64',
              self!multiarch-dirs,
            ).flat
        }
    };

    # 去掉结尾的分隔符，避免拼出双斜杠。Windows 的 PATH 条目常以【反斜杠】结尾
    # （C:\foo\），原先只处理了正斜杠，反斜杠会漏掉。
    @raw.grep({ .defined && .chars > 1 })    # 过滤 PATH 里的垃圾条目（如单独的 "C"）
        .map({ .subst(/ <[\\/]> $ /, '') })
        .unique
        .List
}

# rakudo 的 bin 目录（raku.exe 所在目录）。
# Windows 的 DLL 搜索顺序第一条就是【可执行文件所在目录】，所以放在
# <rakudo>/bin 下的 DLL（moar.dll、readline.dll，以及各发行版自己拷进去的
# sqlite3.dll 之类）NativeCall 加载得到 —— 检查路径必须包含它。
# 取不到就返回空，不影响其它搜索路径。
method !rakudo-bin-dirs(--> List) {
    my @out;
    try {
        my $bin = $*EXECUTABLE.absolute.IO.parent;
        @out.push($bin.absolute) if $bin.defined && $bin.d;
    }
    @out.unique.List
}

# 读环境变量里的目录列表（Windows 用分号分隔，Unix 用冒号）
method !env-dirs(Str $name, Str $sep --> List) {
    my $v = %*ENV{$name};
    return () unless $v.defined && $v.chars;
    $v.split($sep).grep(*.chars).List
}

# Debian/Ubuntu 的多架构目录（x86_64-linux-gnu、aarch64-linux-gnu 等）。
# 现代 Debian 系把库全挪到了这里，只搜 /usr/lib 会漏掉。
method !multiarch-dirs(--> List) {
    my @archs = 'x86_64-linux-gnu', 'aarch64-linux-gnu', 'arm-linux-gnueabihf',
                'i386-linux-gnu', 'riscv64-linux-gnu';
    my @out;
    for '/usr/lib', '/lib' -> $base {
        @out.append(@archs.map({ "$base/$_" }));
    }
    # 机器上真实存在的架构目录优先（用 dir 反查，避免猜错）
    my $ul = '/usr/lib'.IO;
    if $ul.d {
        @out.append($ul.dir.grep({ .d && .basename.ends-with('-linux-gnu') })
                          .map(*.Str));
    }
    @out.List
}

# ============ 探测 ============

# 在本系统里找这个库，找到返回路径，找不到返回未定义的 IO::Path
method find(Str $lib --> IO::Path) {
    my @names = self.candidates($lib);
    for self.search-paths -> $dir {
        my $d = $dir.IO;
        next unless $d.d;
        for @names -> $n {
            my $p = $d.add($n);
            return $p if $p.e && !$p.d;
        }
        # Linux 的 .so 带版本号（libsqlite3.so.0、libssl.so.3），穷举不完，
        # 这里按前缀匹配一次。
        if self.os-key eq 'linux' {
            for @names.grep(*.ends-with('.so')) -> $n {
                my $hit = self!prefix-match($d, $n ~ '.');
                return $hit if $hit.defined;
            }
        }
    }
    IO::Path
}

# 在目录里找以 $prefix 开头的第一个普通文件（如 libsqlite3.so. → .so.0）
method !prefix-match(IO::Path $dir, Str $prefix --> IO::Path) {
    my @hits;
    # 权限不足的目录（/lib 下有些子目录）会抛异常，忽略即可
    try {
        @hits = $dir.dir.grep({ !.d && .basename.starts-with($prefix) }).sort;
    }
    @hits ?? @hits[0] !! IO::Path
}

method installed(Str $lib --> Bool) { self.find($lib).defined }

# ============ 提示信息 ============

# 本系统的安装命令；表里没有的库给一句通用提示
method install-hint(Str $lib --> Str) {
    my $key = $lib.trim;
    my $t   = %LIBS{$key};
    if $t && $t<pkgs> -> %pkgs {
        my $k = self.package-key;
        return %pkgs{$k} if %pkgs{$k}:exists;

        # 认不出具体发行版（package-key 就是泛用的 'linux'）时，把各家族的命令
        # 全列出来。绝不能退到 %pkgs.values[0]——那可能正好是 Windows 的命令，
        # 给 Linux 用户看 vcpkg 纯属误导。
        if $k eq 'linux' {
            my @cmds = <debian rhel arch alpine suse>
                         .grep({ %pkgs{$_}:exists })
                         .map({ %pkgs{$_} });
            return @cmds.join('    |    ') if @cmds;
        }

        return %pkgs<linux>  if %pkgs<linux>:exists;
        return %pkgs.values[0] if %pkgs.elems;
    }
    # 表里没收录的库，不瞎猜包名。文件名由调用方（describe / check）负责展示，
    # 这里只说清楚「得自己去查」，避免同一句话里重复一遍文件名。
    "未在已知库表中收录，请查阅该库的官方安装说明"
}

# 单行摘要，供 CLI 与安装流程直接打印
method describe(Str $lib --> Str) {
    my $key  = $lib.trim;
    my $path = self.find($key);
    my $out  = $path.defined
        ?? "✓ $key  →  {$path}"
        !! "✗ $key  →  未找到（本系统需要 {self.candidates($key).join(' 或 ')}）";
    $out ~= "\n      安装：{self.install-hint($key)}" unless $path.defined;
    $out
}

# 批量检查，返回每项 %( name, found, path, files, hint )
method check(@libs --> List) {
    @libs.unique.map({
        my $p = self.find($_);
        %( name  => $_,
           found => $p.defined,
           path  => $p.defined ?? $p.Str !! '',
           files => self.candidates($_).join(' / '),
           hint  => self.install-hint($_) )
    }).List
}

# 已知库表里的全部逻辑名（供文档/自测用）
method known-libs(--> List) { %LIBS.keys.sort.List }

# 扫描包的源码目录，找出【运行时】通过 NativeCall 直接加载的本地库逻辑名
# （`is native('foo')` / `is native("foo")`）。
#
# 为什么需要这个：META6 的 `:from<native>` 只覆盖「显式声明」的本地库依赖；
# 但很多包（典型如 Duckie 的 libduckdb）是**运行时**用 `is native('duckdb')`
# 加载的，META6 里【不写】`:from<native>`，上面那种静态检查完全看不到它，
# 只能等测试阶段加载库失败才暴露（还附一大段调用栈）。这里在安装前（取到
# 源码后、跑测试前）把名字挖出来，交给 check 探测，缺失即 abort。
#
# 收哪些、不收哪些：
#   · `is native('foo')` / `is native("foo")` → 收 'foo'（静态可确定的名字）
#   · `is native`        （无参，默认用模块名）→ 不收（名字在编译期才定）
#   · `is native($var)`  （变量，如 `constant $L = 'foo'; is native($L)`）→ 不收
#     （动态，静态扫不出来；这类极少，漏掉也只退回「测试阶段才暴露」的旧行为）
# 只看生产代码（lib/、bin/），不扫 t/（测试辅助库不该阻断安装）。
method runtime-native-libs(IO::Path $source --> List) {
    return () unless $source.defined && $source.d;
    # 遍历走 RakuPM::Fs.walk-files：它【急切收集】目录条目（惰性 `for $d.dir`
    # 会在整个递归期间持住目录句柄，Windows 上调用方随后 rmdir 会因「目录在
    # 使用中」失败 —— 这里曾因此残留空目录），并按绝对路径稳定排序；
    # 默认还跳过 .precomp/.git 这类派生目录（预编译产物里不会有真实依赖声明）。
    my @files = walk-files($source);

    my @names;
    for @files -> $f {
        next unless $f.f
                 && $f.extension.lc eq 'rakumod' | 'pm6' | 'pm';
        # 逐行读：避免一次性把大文件吃进内存。
        #
        # 要跳过三类【不是可执行代码】的内容，否则里面的 `is native('...')`
        # 会被当成真实依赖（raku-pm 自己就因文档里的样例被误报缺
        # duckdb/foo/... 而 self-upgrade 失败）：
        #   1) # 行注释 —— 剥 `#` 到行尾；
        #   2) heredoc / 多行字符串 —— 整段是【字符串内容】。正文里以 `=` 开头的行
        #      （内嵌 Markdown / 配置片段很常见）不是 POD 指令；识别不出来就会
        #      被误判成 POD 缩写块，进而把紧随其后的真实声明一起吞掉（漏报）。
        #   3) Raku POD 文档块 —— 且 **POD 指令必须顶格**（Raku 规定指令是行首
        #      第一个字符）。顶格要求本身也是一道防线：缩进字符串里的 `=` 行
        #      不再触发 POD 模式。`=begin`…`=end` 是定界块；`=head/=item/=for`
        #      等缩写块按 Raku 规则到【空行】为止。
        my $heredoc-end      = '';      # 非空 = 正处在 heredoc 里
        my $in-delimited-pod = False;   # =begin … =end 定界块
        my $in-abbrev-pod    = False;   # =head/=item/… 缩写块（到空行结束）
        for $f.lines -> $raw {
            # ① heredoc 内：只找结束行（允许缩进——Raku 的 :to 会按调用处对齐）
            if $heredoc-end.chars {
                $heredoc-end = '' if $raw.trim eq $heredoc-end;
                next;
            }
            # ② POD 定界块内：=end（或 =cut）回到代码
            if $in-delimited-pod {
                $in-delimited-pod = False if $raw ~~ /^ '=end' | ^ '=cut' /;
                next;
            }
            # ③ POD 缩写块内：空行（或 =cut）结束
            if $in-abbrev-pod {
                $in-abbrev-pod = False if $raw ~~ /^ \s* $ | ^ '=cut' /;
                next;
            }
            # ④ 先剥掉行注释再判 heredoc 起始 —— 免得注释里出现 `to/END/`
            #    这种字样就被当成进了 heredoc（那会把后面整段代码吞掉）。
            my $code = $raw.subst(/ '#' .* $ /, '');
            my $hd   = heredoc-delim($code);
            if $hd.chars {
                $heredoc-end = $hd;
                next;
            }
            # ⑤ POD 指令：必须【顶格】（Raku 的 POD 指令是行首第一个字符）
            if $raw ~~ /^ '=' / {
                if    $raw ~~ /^ '=begin' / { $in-delimited-pod = True }
                elsif $raw ~~ /^ '=end'   / { }                 # 收尾（无续行）
                elsif $raw ~~ /^ '=cut'   / { }                 # 回到代码（无续行）
                else                        { $in-abbrev-pod = True }
                next;
            }
            for $code.match(
                / 'is' \s+ 'native' \s* '(' \s* <["']>
                  $<lib>=[ <-["'()\s]>+ ]
                  <["']> \s* ')' /, :g) -> $m {
                @names.push(~$m<lib>);
            }
        }
    }
    @names.unique.List
}
