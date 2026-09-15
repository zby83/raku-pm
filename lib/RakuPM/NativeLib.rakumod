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
    # 显式递归收集文件：本机 Rakudo 的 .dir(:recurse) 不下降进子目录，
    # 只回顶层条目，会漏掉 lib/ 下的模块。
    my @files;
    sub walk(IO::Path $d) {
        try {
            # 先强制迭代完 $d.dir（急切收集），及时释放目录句柄：
            # 否则 Windows 上惰性迭代器在整个递归期间一直开着目录句柄，
            # 函数结束后句柄要等 GC 才关，会导致调用方随后 rmdir 该目录
            # 因「目录在使用中」失败（测试中 rm-tree 清理因此残留空目录）。
            my @entries = $d.dir;
            for @entries -> $e {
                if $e.d { walk($e) }
                else    { @files.push($e) }
            }
        }
    }
    walk($source);

    my @names;
    for @files -> $f {
        next unless $f.f
                 && $f.extension.lc eq 'rakumod' | 'pm6' | 'pm';
        # 逐行读：避免一次性把大文件吃进内存。
        # 跳过两类「文档」内容，否则会被当成真实依赖：
        #   1) # 行注释（剥 # 到行尾）；
        #   2) Raku POD 文档块：行首（去前导空白后）以 `=` 起头即进入 POD。
        #      · =begin … =end 定界块：从 =begin 到配对 =end 整段跳过；
        #      · =head/=item/=for/=comment/=pod/=table 等缩写块：从 `=` 行
        #        起到【空行】或 =cut 整段跳过（缩写块以空行结束）；
        #      · =cut 直接回到代码（无续行）；孤立 =end 也是收尾、无续行。
        # 模块自身的文档注释 / POD 里常有 `is native('foo')` 这样的【样例】，
        # 它们不是真实依赖；raku-pm 自己就因这种样例被旧扫描器误报缺
        # duckdb/foo/... 而 self-upgrade 失败 —— 故必须整段跳过。
        my $in-delimited-pod = False;   # =begin … =end 定界块
        my $in-abbrev-pod    = False;   # =head/=item/… 缩写块（到空行结束）
        for $f.lines -> $raw {
            if $in-delimited-pod {
                $in-delimited-pod = False if $raw ~~ /^ \s* '=end' /;
                next;
            }
            if $in-abbrev-pod {
                if $raw ~~ /^ \s* $ / { $in-abbrev-pod = False }  # 空行结束缩写块
                next;
            }
            if $raw ~~ /^ \s* '=' / {
                if    $raw ~~ /^ \s* '=begin' / { $in-delimited-pod = True }
                elsif $raw ~~ /^ \s* '=end'   / { }                 # 收尾（无续行）
                elsif $raw ~~ /^ \s* '=cut'   / { }                 # 回到代码（无续行）
                else                          { $in-abbrev-pod = True }
                next;
            }
            my $line = $raw.subst(/ '#' .* $ /, '');
            for $line.match(
                / 'is' \s+ 'native' \s* '(' \s* <["']>
                  $<lib>=[ <-["'()\s]>+ ]
                  <["']> \s* ')' /, :g) -> $m {
                @names.push(~$m<lib>);
            }
        }
    }
    @names.unique.List
}
