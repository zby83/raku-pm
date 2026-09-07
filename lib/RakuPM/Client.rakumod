# RakuPM::Client — 编排器
#
# 仿 zef 的 Zef::Client：自己不干活，只把 Builder / Resolver / Store / Installer / Lock
# 按顺序编排起来。完整安装流程现在是：
#
#   解析(resolve) → 构建(build) → 入存储(store) → 测试(test) → 激活(install) → 写锁(lock)

use RakuPM::Repository::Local;
use RakuPM::Repository::Ecosystem;
use RakuPM::Repositories;
use RakuPM::Resolver;
use RakuPM::Store;
use RakuPM::Installer;
use RakuPM::Builder;
use RakuPM::Lock;
use RakuPM::NativeLib;
use RakuPM::MD5;
use RakuPM::Distribution;
use RakuPM::Version;

unit class RakuPM::Client;

has RakuPM::Repository @.repos;
has RakuPM::Repositories $.repositories;
has IO::Path  $.target is required;   # 安装根目录，如 ~/.raku-pm
has IO::Path  $.store-root;           # 包存储目录
has IO::Path  $.lock-path;            # 锁文件路径
has RakuPM::Store     $.store;
has RakuPM::Installer $.installer;
has RakuPM::Builder   $.builder;
has RakuPM::Lock      $.lock;
# 装完把 bin wrapper 也复制进 rakudo site/bin（zef 同款：装完即用）。
# 默认 False（库调用方/测试不该动系统目录）；CLI（bin/raku-pm.raku）显式开。
has Bool $.promote-bin = False;
# 自装 raku-pm 时的 RAKULIB 遮蔽警告：每个进程只提示一次，避免重复刷屏
# 同时让测试可以断言「确实出了警告」而不是 grep stderr。
# 标记、提示方法都是 public，便于测试访问；项目本身只在自己内部调用。
has Bool $.did-self-shadow-warn = False;

# 把 Git Bash / MSYS 风格的路径（/c/Users/foo）转成 Windows 原生路径（C:\Users\foo）。
# 否则 Raku 会把 /c/Users/foo 当字面相对路径，写到 C:\c\Users\foo 这种鬼位置。
# PowerShell/CMD 直接传 C:\... 时不会触发。
our sub normalize-path(Str $p --> IO::Path) {
    # 用 \x5C = 反斜杠，\x2F = 正斜杠（避免 Raku 把 / 当 regex 分界符）
    my $BS = "\x5C";
    my $SL = "\x2F";

    # MSYS / Git Bash 风格：/c/Users/foo
    if $p ~~ m{^ '/' (<[a..z]>) '/'} {
        my $drive = $0.uc;
        my $rest  = $p.substr(3).comb.map({ $_ eq $SL ?? $BS !! $_ }).join('');
        return IO::Path.new: $drive ~ ':' ~ $BS ~ $rest;
    }
    # 已经是 Windows 路径：c:\foo 或 C:\foo（也容忍 forward slash）
    if $p ~~ m{^ (<[a..z A..Z]>) ':' <[\\ \x2F]>} {
        my $clean = $p.substr(2).comb.map({ $_ eq $SL ?? $BS !! $_ }).join('');
        return IO::Path.new: $0.uc ~ ':' ~ $clean;
    }
    # 纯相对路径：交给 IO 抽象层
    IO::Path.new($p)
}

submethod TWEAK(:$repo-root) {
    # 修正 Git Bash / MSYS 路径
    $!target = normalize-path($!target.Str);
    my $rr     = normalize-path(($repo-root // '.').Str);

    # 仓库是【数组】：可同时挂多个生态索引（zef / rea / cpan…）+ 本地目录。
    # 来源优先级：repositories.json > RAKUPM_ECOSYSTEM（可逗号分隔多个）> 默认 zef。
    # 解析时各索引的候选会合并，取满足约束的最高版本。
    unless @!repos.elems {
        $!repositories //= RakuPM::Repositories.new(
            :config-file(self!repos-config-file),
            :cache-root($!target.add('cache')),
            :repo-root($rr.Str),
        );
        $!repositories.load;
        @!repos = $!repositories.build;
    }

    # 默认布局：target 下分 store/ 存包，锁文件放 target/raku-pm.lock
    $!store-root //= $!target.add('store');
    $!lock-path  //= $!target.add('raku-pm.lock');

    $!store     = RakuPM::Store.new(:root($!store-root));
    $!installer = RakuPM::Installer.new(:target($!target), :store($!store),
                                        :promote-bin($!promote-bin));
    $!builder   = RakuPM::Builder.new;
    $!lock      = RakuPM::Lock.new(:path($!lock-path));
}

method !repos-config-file(--> IO::Path) {
    %*ENV<RAKUPM_REPOS_FILE>.defined
        ?? normalize-path(%*ENV<RAKUPM_REPOS_FILE>)
        !! $!target.add('repositories.json')
}

# ============ 仓库管理 ============

method list-repos(--> Nil) {
    if $!repositories.defined {
        say $!repositories.describe;
        return;
    }
    for @!repos.kv -> $i, $r {
        say "  [$i] {$r.id}";
    }
}

# :$name 仅对本地目录仓库有意义（目录名不好看时可以自己起一个）。
method add-repo(Str $spec, Str :$name = '' --> Nil) {
    self!ensure-configurable;
    say $!repositories.add($spec, :$name);
}

method remove-repo(Str $spec --> Nil) {
    self!ensure-configurable;
    say $!repositories.remove($spec);
}

# 强制刷新生态索引缓存（zef update 同款）。$spec 空 → 全部，否则指定名字/URL。
method update-repos(Str $spec = '' --> Nil) {
    self!ensure-configurable;
    $!repositories.update($spec);
}

# repos add/remove 需要能落盘，若 Client 是被外部直接注入 repos 构造的就没有配置对象
method !ensure-configurable(--> Nil) {
    unless $!repositories.defined {
        die "当前 Client 未使用配置文件管理仓库（repos 是通过参数注入的）";
    }
}

# ============ 安装 ============

# 安装一个模块及其依赖（自底向上：依赖先于被依赖者）
# :version   精确指定版本（如 "1.2.0"）
# :locked    lock 与解析结果不符时直接报错（CI 用）
# :dry       只解析不落地
# :no-test           跳过测试阶段（默认会跑 t/ 下的测试，失败则中止）
# :no-build          跳过构建阶段（Build.pm / META6 builder）
# :no-native-check   跳过本地库（:from<native>）探测（CI 里可能不想看到系统级告警）
# :force             强制重装：已安装的照常重走构建/测试/安装，不跳过
method install(Str $module, Str $constraint = '',
               Str :$version, Str :$auth, Bool :$locked = False, Bool :$dry = False,
               Bool :$no-test = False, Bool :$no-build = False,
               Bool :$no-native-check = False, Bool :$force = False --> Nil) {

    # --locked 要求锁文件已存在（对齐 Cargo 语义）：没有锁直接报错，而不是静默放行。
    self!assert-lock-exists($locked);

    # 精确版本优先级高于范围约束
    my $effective = $version.defined ?? "= $version" !! $constraint;

    # 目标已装且满足约束 → 不折腾（对齐 zef 的「All candidates are
    # currently installed」）。放在 resolve 之前：自装的本地包不在任何
    # 仓库里，先 resolve 会直接死。
    if !$force && !$dry && self!dep-satisfied($module, $effective) {
        say "==> 已安装：{$module}（满足约束，跳过；--force 强制重装）";
        return;
    }

    my @order = self!resolve($module, $effective, $auth);

    if @order.elems == 0 {
        note "没有需要安装的内容";
        return;
    }

    # 严格模式：lock 与解析结果必须一致（锁存在性已在 !assert-lock-exists 兜住）
    $!lock.enforce(@order) if $locked;

    say "将安装 {@order.elems} 个发行版（自底向上，依赖优先）：";
    for @order -> $dist {
        say "  · {$dist.identity()}";
    }

    # :from<native> 不是 Raku 包，只是系统级本地库，逐个探测后按需提示
    self!check-native-libs(@order) unless $no-native-check;

    if $dry {
        say "--dry：仅解析，未落盘";
        return;
    }

    # 逐包：构建 → 入 store → 跑测试 → 激活到 site
    self!install-chain(@order, {}, :$no-test, :$no-build, :$force);

    # 写锁文件
    $!lock.write(@order, :store($!store));
    say "✓ 完成。锁文件已更新：{$!lock-path}";
}

# --locked 要求锁文件已存在：没有锁就报错，而不是静默放行。
# 之前是 `if $locked && $!lock.exists` 才 enforce —— 锁不存在时整段检查被跳过，
# CI 里锁漏提交、--locked 照样装出非预期版本，等于没有保护。对齐 Cargo 语义：
# 要求 --locked 却没有锁 = 报错。
method !assert-lock-exists(Bool $locked --> Nil) {
    return unless $locked;
    return if $!lock.exists;
    die "--locked 要求锁文件已存在，但没有找到：{$!lock-path}\n"
      ~ "提示：先不带 --locked 跑一次 install 生成锁，并把它提交进版本库。";
}

# 自底向上把一批发行版落地：构建 → 入 store → 跑测试 → 激活到 site。
# 仓库安装与 git 安装共用这一段，保证两条路径行为一致。
#
# %source-override 用于「源码目录不在任何仓库里」的包 —— 也就是 git 模式的目标包，
# 它的源码就是 clone 出来的那份。键是 "<name>\0<version>"，值是源码目录；
# 其余包仍由各自的仓库回答（Client 不该猜仓库内部布局）。
#
# %build-guard 是重入护栏：某发行版的 build-depends 会先被递归安装，可能与
# 主链重叠，也可能自己又带 build-depends —— 用它防重复安装与递归环。
#
# 跳过规则（都可用 --force 关掉）：
#   1. 该版本已安装（raku-pm 自己装的，或 zef 装的）→ 整个跳过；
#   2. 该版本已在 store 里 → 跳过构建与测试（入库时已经做过），直接激活；
#   3. store 里有该版本但是老格式（缺标准 META6.json）→ 自动重新入库。
method !install-chain(@order, %source-override, %build-guard = %(),
                      Bool :$no-test = False, Bool :$no-build = False,
                      Bool :$force = False) {
    for @order -> $dist {
        my $key = "{$dist.name}\0{$dist.version}";
        next if %build-guard{$key};
        %build-guard{$key} = True;

        # 自装 raku-pm 本身时的遮蔽警告：raku-pm 装出来的副本会进 site/ 并
        # 在 RAKULIB 上排第一，把之后 `zef install . --force-install` 装进去
        # 的新版盖住。所以默认推荐升级走 zef；自装的副本用户自己清理。
        # 用户的旧场景：~/.raku-pm/site/ 里残留旧版 RakuPM，git pull + 重装都没用，
        # 因为 RAKULIB 第一位永远是那个旧版。
        if $dist.name eq 'RakuPM' {
            self.warn-self-shadow($dist.version);
        }

        # ---- 跳过规则 1：已安装（自己的账本 + zef 的 site/home/vendor）----
        # zef 装过的包我们再装一遍纯属浪费：同样的下载、同样的测试。
        # 但注意只按「精确版本」判断 —— 解析挑的是满足约束的最高版本，
        # 若已装版本不同则照常装（多版本本来就是支持的）。
        my $chain = $*REPO.repo-chain;
        if !$force && self.is-installed($dist, :$chain) {
            # 已装但账本缺记（历史版本格式差异 / 安装中断 / `raku-pm installed`
            # 自愈没跑过）→ 在被跳过时顺手补记，否则 `raku-pm installed` 会
            # 看不到它。用户的 Grammar::DSN 案例：旧代码版本装的、账本从未记到。
            self.maybe-adopt($dist, :$chain);
            # 已装跳过也要把条目补进锁：否则锁长期缺这个包（虽然它已装）。
            self!record-installed-to-lock($dist);
            say "==> 已安装：{$dist.name} {$dist.version}（跳过，--force 强制重装）";
            next;
        }

        my $source = %source-override{$key} // self!source-dir-for($dist);

        # 早失败并说清楚是哪个包，别等到 store.put 里再抛个不相干的错误
        unless $source.defined && $source.d {
            die "找不到 {$dist.name} {$dist.version} 的源码目录" ~
                "（已配置的仓库：{@!repos.map(*.id).join(', ')}）";
        }

        # ---- 跳过规则 3：store 里需要重新入库 → 重新入库 ----
        # 两类：老格式（0.2.x 之前缺标准 META6.json / 资源声明过时），
        # 以及内容被篡改（!needs-readmit 里的 verify 不通过）。后者之前
        # 会「跳过入库 → Installer 完整性校验直接 die」，用户除了手删整个
        # store 没别的办法；现在自动重新入库，从干净源码恢复。
        my $readmit = !$force && self!needs-readmit($dist);
        if $readmit {
            say "==> 存储条目需要重新入库：{$dist.name} {$dist.version}"
              ~ "（老格式或内容校验未通过，自动恢复）";
        }

        # ---- 跳过规则 2：store 里已有完整条目 → 跳过构建与测试 ----
        # 入库的前提就是构建和测试都通过了，再来一遍纯属浪费时间。
        # （--force 时照常全跑，用于「我就是想重验一遍」。）
        if $readmit || !$force && $!store.has($dist.name, $dist.version) {
            # 老格式重新入库前也要先构建：老条目入库时可能还没支持 Build 阶段，
            # 生成的资源文件在源码目录上，重新入库才能把它们复制进去。
            if !$no-build && $!builder.needs-build($source, $dist) {
                self!ensure-build-deps($dist, %build-guard, :$no-test, :$no-build, :$force);
                unless $!builder.run($dist, $source,
                                     :repo-spec($!installer.raku-lib-spec)) {
                    die "构建失败：{$dist.name} {$dist.version}"
                      ~ "（--no-build 可跳过构建阶段）";
                }
            }
            if $readmit {
                my $digest = $!store.put($dist, $source);
                say "==> 重新入库完成：{$dist.name} {$dist.version} ({$digest.substr(0,8)})";
            }
            else {
                say "==> 已在存储中：{$dist.name} {$dist.version}"
                  ~ "（跳过构建与测试，--force 强制重跑）";
            }
        }
        else {
            # 构建阶段（zef 的顺序：build 在 test 之前 —— 测试可能要用构建产物）。
            # 必须在 store.put 之前：Build 生成的 resources 才会被复制进 store。
            if !$no-build && $!builder.needs-build($source, $dist) {
                self!ensure-build-deps($dist, %build-guard, :$no-test, :$no-build, :$force);
                unless $!builder.run($dist, $source,
                                     :repo-spec($!installer.raku-lib-spec)) {
                    die "构建失败：{$dist.name} {$dist.version}"
                      ~ "（--no-build 可跳过构建阶段）";
                }
            }

            my $digest = $!store.put($dist, $source);
            say "==> 存入存储：{$dist.name} {$dist.version} ({$digest.substr(0,8)})";

            # 测试：在源码目录上跑 t/（依赖从 CUR::Installation 里加载）
            self!run-tests($dist, $source) unless $no-test;
        }

        # 激活：交给 CUR::Installation 装进 target/site。
        # 它 install 时默认 :precompile，预编译由 Rakudo 自己管，
        # 不需要我们再跑一次 `raku -M<mod>`（那是平铺 lib/ 时代的土办法）。
        $!installer.install($dist, :source($source.absolute));
        say "==> 已激活 {$dist.name} {$dist.version}";
    }
}

# store 里的条目是否需要重新入库（在「已入 store → 跳过」之前判定）。
# 两类需要：
#   1. 老格式：Store.needs-readmit（缺标准 META6.json / 资源声明过时）；
#   2. 内容被篡改：store 有条目但 verify 不通过（.digest 对不上）—— 之前这种
#      条目会被「跳过入库」，紧接着 Installer 的完整性校验直接 die，用户除了
#      手删整个 store 没别的办法。现在自动重新入库，从干净源码恢复。
method !needs-readmit(RakuPM::Distribution $dist --> Bool) {
    return True if $!store.needs-readmit($dist.name, $dist.version, :$dist);
    return True if $!store.has($dist.name, $dist.version)
                 && !$!store.verify($dist.name, $dist.version);
    False
}

# 「已装跳过」路径也要把条目补进锁：否则锁长期缺这个包（虽然它已装）。
# ensure-entry 只在锁里没有同名条目时补记，绝不覆盖已有记录。
method !record-installed-to-lock(RakuPM::Distribution $dist --> Nil) {
    $!lock.ensure-entry($dist, :store($!store));
}

# 这个发行版这个版本是否已经装好 —— 两处账本：
#   1. raku-pm 自己的 installed.json（我们装进 target/site 的）；
#   2. 进程的仓库链（$*REPO.repo-chain）里的所有 Installation 仓库 ——
#      zef 装的包在 site/home/vendor 里，默认就在链上，直接读它的发行版清单。
# :$chain 可注入（测试用），生产路径不传。
method is-installed(RakuPM::Distribution $dist,
                    :$chain = $*REPO.repo-chain --> Bool) {
    # 自己装的
    return True if $dist.version (elem) $!installer.installed-versions($dist.name);

    # zef 装的：遍历所有 Installation 仓库的已装清单
    for @$chain -> $repo {
        next unless $repo.defined && $repo ~~ CompUnit::Repository::Installation;
        for $repo.installed -> $d {
            my $n = $d.meta<name>  // '';
            my $v = $d.meta<version> // $d.meta<ver> // '';
            return True if $n eq $dist.name && $v eq $dist.version;
        }
    }
    False
}

# 构建依赖（build-depends）先行安装。
# 典型场景：META6 写 "builder": "Distribution::Builder::MakeFromJSON" 的包，
# builder 类本身是生态里的一个包，通常声明在 build-depends 里。
# 自底向上原则同样适用：构建依赖必须在构建开始前可用。
method !ensure-build-deps(RakuPM::Distribution $dist, %build-guard,
                          Bool :$no-test, Bool :$no-build, Bool :$force --> Nil) {
    my %bd = $dist.build-depends;
    return unless %bd.elems;

    my @specs;
    for %bd.kv -> $module, $constraint {
        # 自己提供的模块不算外部依赖（与 resolve-deps-of 同一规则）
        next if $dist.provides-module($module);
        @specs.push(%( module => $module, constraint => $constraint ));
    }
    return unless @specs;

    my $resolver = RakuPM::Resolver.new(:repos(@!repos));
    my @order = $resolver.resolve-all(@specs);
    self!report-cycles($resolver.cycles);
    # 已被主链处理过（或正在处理）的跳过，防重复
    @order = @order.grep({ !%build-guard{"{.name}\0{.version}"} });
    return unless @order.elems;

    say "  · 先装构建依赖：{@order.map(*.name).join(', ')}";
    self!install-chain(@order, %(), %build-guard, :$no-test, :$no-build, :$force);
}

# 在「已安装跳过」路径上顺手把账本补齐。
# is-installed 只回答「有没有」，不保证 raku-pm 自己的账本里有该条目。
# 这种「site 有、账本没有」的状态来源有几种：
#   · 用早期 raku-pm（0.11 之前）装的，install 没有 !record 这一步；
#   · 安装中断（用 --force-install 这种 zef 命令人为中断）；
#   · 直接 cp -r 把 store 目录搬过来，没经过 raku-pm 装入逻辑。
# 不补的话 `raku-pm installed` 看不到它，依赖判定也少一份数据。
# 「自家 site」用 prefix 比对，只补自管的发行版；zef 侧的不归我们账本管。
# 公开方法：! 前缀会让外部调用编译报错，所以这里去掉 ! 让测试方便。
method maybe-adopt(RakuPM::Distribution $dist,
                   :$chain = $*REPO.repo-chain --> Nil) {
    # 账本已记 → nothing（避免无谓写）
    return if $dist.version (elem) $!installer.installed-versions($dist.name);

    my $own-prefix = $!installer.repo-prefix.absolute;
    for @$chain -> $repo {
        next unless $repo.defined && $repo ~~ CompUnit::Repository::Installation;
        # 只在自己 site 里找 —— 装进 zef 站的发行版不该出现在我们账本里
        my $prefix = (try { $repo.prefix.absolute }) // '';
        next unless $prefix && $prefix eq $own-prefix;
        for $repo.installed -> $d {
            next unless ($d.meta<name> // '') eq $dist.name;
            my $v = ($d.meta<version> // $d.meta<ver> // '').Str;
            next unless $v eq $dist.version;
            my %prov = $d.meta<provides> // {};
            my @p = %prov ~~ Hash ?? %prov.keys !! @(%prov);
            say "==> 账本缺记，已从自家 site 补记：{$dist.name} {$dist.version}";
            my $rd = RakuPM::Distribution.new(
                :name($dist.name), :version($v),
                :auth(($d.meta<auth> // '').Str),
                :provides(@p), :depends({}));
            $!installer.record-entry($rd);
            return;
        }
    }
}

# 自装 raku-pm 自身时的 RAKULIB 遮蔽警告（每进程一次）。
# 抽出独立方法是为了测试可断言（看 $.did-self-shadow-warn），不必抓 stderr。
method warn-self-shadow(Str $version --> Nil) {
    return if $!did-self-shadow-warn;
    $!did-self-shadow-warn = True;
    note "";
    note "⚠  你正在自装 raku-pm 自身（'RakuPM' {$version}）。";
    note "   自装的 RakuPM 会进 site/ 并占据 RAKULIB 首位，";
    note "   遮蔽后续 `zef install . --force-install` 装进去的更新版。";
    note "   推荐升级方式：";
    note "       zef install <raku-pm 仓库路径> --force-install";
    note "   升级后请清理 ~/.raku-pm/site/ 里旧版 RakuPM 残留，避免再次被遮蔽。";
    note "";
}

# ============ 本地库（:from<native>）检查 ============

# 汇总一批发行版声明的本地库，逐个探测（返回详细信息供 CLI 展示）
method check-native-libs(@dists --> List) {
    my @libs = @dists.map(*.native-libs).flat.unique;
    return () unless @libs;
    RakuPM::NativeLib.new.check(@libs)
}

# 安装流程里的检查 + 打印。
# 已装的不啰嗦（一行 ✓），缺的才展开说明并给本系统的安装命令。
method !check-native-libs(@order --> Nil) {
    return unless @order;
    my @got = self.check-native-libs(@order);
    return unless @got;

    my $nl = RakuPM::NativeLib.new;
    say "";
    say "本地库依赖检查（{$nl.os-label}，raku-pm 不打包系统库）：";
    for @got -> $r {
        if $r<found> {
            say "    ✓ {$r<name>}  已在 {$r<path>}";
        }
        else {
            say "    ✗ {$r<name>}  未找到 —— 本系统需要 {$r<files>}";
            say "                  安装：{$r<hint>}";
        }
    }

    my @missing = @got.grep({ !$_<found> }).map(*<name>);
    if @missing {
        note "";
        note "⚠  {$nl.os-label} 上缺少 {@missing.elems} 个本地库：{@missing.join(', ')}";
        note "   Raku 代码照常会装好，但运行时加载这些库会失败，请先按上面的命令装好。";
        note "   （`raku-pm native <名字>` 可单独查询；--no-native-check 可跳过本检查）";
    }
    else {
        say "    → 全部就绪。";
    }
}

# 在源码目录上运行 t/ 下的测试（用 raku -I 同时加载源码 lib 与已装依赖）。
# 任一测试失败即中止安装（除非调用方已传 :no-test 跳过）。
method !run-tests(RakuPM::Distribution $dist, IO::Path $source --> Nil) {
    my $t = $source.add('t');
    return unless $t.d;
    # 两种扩展名都要收：老包用 t/foo.t，新包（zef 生态主流）用 t/foo.rakutest
    my @tests = $t.dir.grep({ .extension.lc eq 't' || .extension.lc eq 'rakutest' })
                      .sort;
    return unless @tests.elems;

    say "  · 运行测试：{$dist.name} {$dist.version}";
    my $lib       = $source.add('lib');
    # 依赖从 CUR::Installation 里加载（inst# 前缀不可省，否则读不到多版本元数据）
    my $repo-spec = $!installer.raku-lib-spec;

    # 测试辅助模块（如 HTTP::Tiny 的 HTTP::Tiny::Test）放在 t/lib 下，
    # 不在 lib/ 里。显式挂上，别指望 Rakudo 的隐式行为 —— 它是按【CWD】
    # 去找 t/lib 的，CWD 不对就会找到别处去（详见下面 :cwd）。
    my @inc = '-I', $lib.Str;
    @inc.push('-I', $source.add('t/lib').Str) if $source.add('t/lib').d;
    @inc.push('-I', $repo-spec);

    my $fail = 0;
    for @tests -> $test {
        if self!run-one-test($test, @inc, $source) {
            say "    ✓ {$test.basename}";
            next;
        }

        # 失败了 —— 但先别急着判死：并发/时序敏感的测试会【偶发】失败
        # （典型如 stress.rakutest）。实测 Concurrent::Stack 1.3 的
        # stress.rakutest 连跑 10 次要挂 3 次，那是上游的竞态（push 丢数据
        # 导致 pop 空栈），不是 raku-pm 的问题 —— 可也不该让用户为一个概率
        # 装不上包。所以重试一次：只重跑这一个文件，重试再挂才算真失败。
        note "    ✗ {$test.basename}";
        say "    ↻ {$test.basename} 失败，重试一次（并发/时序敏感的用例会偶发失败）";
        if self!run-one-test($test, @inc, $source) {
            say "    ✓ {$test.basename}（重试通过 —— 这个用例本身不稳定）";
        }
        else {
            note "    ✗ {$test.basename}（重试仍失败）";
            $fail++;
        }
    }
    if $fail {
        die "测试失败：{$dist.name} 有 $fail 个用例未通过（已自动重试过一次；"
          ~ "仍要用 --no-test 跳过）";
    }
}

# 计算测试文件的【调用路径】（相对发行版根目录，zef 语义）。
# 公开方法（无 !）：让回归测试能直接钉死这个契约，不依赖真去跑一个子进程
# （Windows 的 Rakudo 会把 $?FILE 无条件规范化成绝对路径，夹具在 Windows
# 上验不出相对形态，但路径计算本身在哪都能验）。
method test-invocation-rel-path(IO::Path $test, IO::Path $source --> Str) {
    # 注意：这版 Rakudo 没有 relative-to，只有 IO::Path.relative($base)；
    # absolute+relative 是为了不依赖 $test/$source 原本是不是相对形式。
    $test.absolute.IO.relative($source.absolute.IO).Str
}

# 跑单个测试文件，返回是否通过。失败时把 stdout/stderr 打出来便于排查。
method !run-one-test(IO::Path $test, @inc, IO::Path $source --> Bool) {
    # 【关键一】用【相对路径】调用测试文件（zef 语义）。zef 是在发行版根目录下
    # 跑 `raku t/foo.rakutest` 的，不少上游测试会把 $?FILE / callframe 的 file
    # 写进断言（实测 Log::Async 0.0.17 的 12-context.rakutest 期望
    # "file t/12-context.rakutest, line 18"）—— 传绝对路径的话编译器记录的
    # 就是绝对路径，这类用例【必然】失败，且重试也没用（不是偶发，是路径形态）。
    my $rel  = self.test-invocation-rel-path($test, $source);
    my @cmd  = 'raku', |@inc, $rel;
    # 【关键二】必须把工作目录切到包自己的源码目录。理由见调用处的注释，
    # 不设 :cwd 会让相对路径与 t/lib 全部错位 —— 那是「zef 能装、raku-pm
    # 装不了」的主因之一（zef 是在发行版根目录跑测试的）。
    my $proc = run(|@cmd, :cwd($source.Str), :out, :err);
    return True if $proc.exitcode == 0;
    note $proc.out.slurp(:close) if $proc.out;
    note $proc.err.slurp(:close) if $proc.err;
    False
}

# 升级：把已安装的包升到仓库中满足约束的最高版本
method upgrade(Str $name, Str :$version = '', Bool :$only = False, Bool :$dry = False --> Bool) {
    my $current = $!installer.installed-version($name);
    die "$name 尚未安装" unless $current.defined;

    my $target = $version.trim.chars ?? $version.trim !! self!latest-version-of($name);
    my $cmp = RakuPM::Version.from-string($target).cmp(RakuPM::Version.from-string($current));

    if $cmp == Same {
        say "$name 已是版本 $current";
        return False;
    }

    my @higher = self!installed-higher-than($name, $target);

    # ---- 降级：只有 --only 才会让 use 真的切到目标版本 ----
    if $cmp == Less && $only {
        if @higher {
            say "降级 $name：先卸载更高的版本 {@higher.join(', ')}";
            for @higher -> $v {
                $!installer.uninstall($name, :version($v)) unless $dry;
            }
        }
    }

    say ($cmp == Less ?? "降级" !! "升级") ~ " $name：{$current} -> {$target}"
      ~ ($cmp == Less && $only ?? "（--only：已清理更高版本）" !! "");
    self.install($name, :$version($target), :$dry);

    # 没清掉更高的版本 → use Foo 仍会加载最高的那个，必须说清楚，
    # 不能装完就撒手让用户以为降级生效了。
    if $cmp == Less && !$only && @higher {
        my $top = @higher[*-1];
        say "";
        say "⚠  注意：$name 仍装有更高的版本 {@higher.join(', ')}。";
        say "   Raku 的 `use $name`（不带版本约束）永远加载最高版本 ——";
        say "   这是 Rakudo 的行为，raku-pm 改不了（t/multi-version.t 已钉死）。";
        say "   所以现在实际生效的仍是 $top，不是刚装的 $target。";
        say "   要让 $target 生效：";
        say "     · 加 --only 重装（会先卸载更高的版本）；或";
        # 这里必须用拼接：写成 "use $name:ver<$target>" 会让 Raku 把
        # :ver<...> 当成变量 $name 的 adverb，整段被解析成一个未声明的变量名。
        say '     · 代码里显式写 use ' ~ $name ~ ':ver<' ~ $target ~ '>';
    }
    True
}

# 更新【所有】已装包 —— `raku-pm upgrade` 不带包名时的行为，
# 与 zef upgrade / apt upgrade / npm update 的惯例一致。
# 单个包失败不中断其余（记下来最后汇总），因为一批包里有一个装不上
# 不该连累别的。
method upgrade-all(Bool :$dry = False --> Nil) {
    self.reconcile-installed;
    my @entries = $!installer.list-installed;
    my @names   = @entries.map({ $_<name> }).unique.sort;

    unless @names.elems {
        say "还没有通过 raku-pm 安装任何包。";
        return;
    }

    say "检查 {@names.elems} 个已装包的新版本……";
    my (@upgraded, @skipped, @failed);
    for @names -> $n {
        # 本地目录 / git 装的包不在任何仓库里，无从判断"最新版" —— 跳过并说明
        my $e = @entries.first({ $_<name> eq $n });
        if $e && ($e<source> // '').chars {
            say "  · $n：源码安装（{$e<source>}），跳过";
            @skipped.push($n);
            next;
        }
        if try { self.upgrade($n, :$dry); True } // False {
            @upgraded.push($n);
        }
        else {
            my $why = ($!.defined && $!.Str.chars) ?? $!.Str.lines[0] !! '原因未知';
            note "  ! $n 升级失败：$why";
            @failed.push($n);
        }
    }

    say "";
    say "已更新 {@upgraded.elems} 个" ~ (@upgraded.elems ?? "：{@upgraded.join(', ')}" !! "");
    say "跳过 {@skipped.elems} 个（源码安装）" if @skipped.elems;
    if @failed.elems {
        say "失败 {@failed.elems} 个：{@failed.join(', ')}（上面的错误里有原因）";
    }
}

# 该包已装的、比 $version 更高的版本（降级时要处理的对象）
method !installed-higher-than(Str $name, Str $version --> List) {
    my $t = RakuPM::Version.from-string($version);
    $!installer.installed-versions($name).grep({
        RakuPM::Version.from-string($_).cmp($t) == More
    }).List
}

# 仓库里能提供的最高版本
method !latest-version-of(Str $name --> Str) {
    my @versions;
    for self!dist-names-for-module($name) -> $dn {
        for @!repos -> $repo {
            @versions.append(|$repo.available-versions($dn));
        }
    }
    @versions = @versions.unique;
    my $latest = RakuPM::Version.new.pick-best('', @versions);
    die "无法解析 $name 的可用版本" unless $latest;
    $latest
}

# ============ 对 raku-pm 自己的操作 ============

# raku-pm 的默认上游 git 仓库。self-upgrade 不依赖是否把 RakuPM 发布到
# 生态索引（目前没发布），统一从 git 远端拉源码重装；这个地址就是缺省来源。
my constant DEFAULT-UPSTREAM = 'https://gitee.com/skyter10086/raku-pm.git';

# 升级 raku-pm 自己。
#
# 为什么单独给个命令、而不是让用户敲 `upgrade RakuPM`：
#   · raku-pm 很可能是 zef 装的，那样它并【不在我们自己的账本里】，
#     而 `upgrade` 一上来就按自家账本查 installed-version，会直接 die
#     "尚未安装" —— 需要一个不依赖账本是否已记录的入口；
#   · 语义更明确：一眼看出这是在动工具本身，而不是某个普通的包。
#   · raku-pm 没发布到任何生态索引，所以不再走仓库查找（那是之前
#     "在所有已配置的仓库里都找不到 RakuPM" 报错的根因）。
#
# 来源优先级：
#   1. 显式 --from <url>：从指定 git 远端拉取并升级（覆盖一切）；
#   2. 当前这份来自某个 git 仓库（$source，开发者自装/自跑）→ pull 该仓库 + 重装；
#   3. 否则从默认上游（gitee）拉取升级。
#
# :$current 由 CLI 传入（raku-pm-version()），仅用于信息展示，不影响升级动作
# （git HEAD 即权威版本，不与已装版本号做比较）。
method self-upgrade(Str :$current = '', Bool :$dry = False,
                    Str :$source = '', Str :$from = '',
                    Bool :$force = False --> Nil) {
    # 1) 显式 --from：从指定 git 远端升级（最高优先级，覆盖一切）
    if $from.trim.chars {
        self!upgrade-from-remote($from.trim, :$dry, :$force);
        return;
    }
    # 2) 当前这份来自 git 仓库（开发者模式）：直接 pull 该仓库 + 本地重装
    if $source.trim.chars && self!in-git-repo($source.trim) {
        self!upgrade-from-git($source.trim, :$dry);
        return;
    }
    # 3) 默认：从上游 git 远端（gitee）拉取升级
    self!upgrade-from-remote(DEFAULT-UPSTREAM, :$dry, :$force);
}

# 判断某目录是否位于某个 git 仓库内（向上查找 .git）。
# 用于 self-upgrade 识别「当前这份 raku-pm 是从源码仓库跑的」。
method !in-git-repo(Str $dir --> Bool) {
    my $p = $dir.IO;
    for ^20 {
        return True if $p.add('.git').d || $p.add('.git').e;
        my $up = $p.parent;
        last if $up eq $p;
        $p = $up;
    }
    False
}

# 判断是否需要升级：比较「远端版本」与「本地已装版本」，版本相同时再校验内容。
# 返回 True = 需要装；False = 已提示并跳过。
#
# 版本相同时的内容校验，按可靠性从高到低三级：
#   1. 记录的 git 提交号 == 远端提交号 → 内容一致，跳过（0.27.0+ 装的都有记录）；
#   2. 记录的提交号 != 远端提交号 → 上游被强推/改写，重装；
#   3. 没记录过提交号（老版本装的）→ 【逐文件比对】远端源码与 store 里已装的
#      源码快照（:$remote-source），内容一致才跳过、不一致就重装 ——
#      不再依赖"装的时候有没有记账"，install . / 老版本 self-upgrade 装的都能校验。
# 公开方法（去 ! ）：要能从测试里直接调它做判定逻辑的回归。
method upgrade-needed(Str $name, Str $remote-ver, Str $remote-sha,
                      Bool :$force = False, IO::Path :$remote-source --> Bool) {
    my @have = $!installer.installed-versions($name);
    my $local-ver = @have.elems ?? @have[*-1] !! '';

    # 本地没装过 → 必装
    unless $local-ver.chars {
        return True;
    }

    my $cmp = RakuPM::Version.from-string($remote-ver).cmp(
                  RakuPM::Version.from-string($local-ver));

    if $cmp == Less {
        say "✓ 本地 {$name} {$local-ver} 比远端 {$remote-ver} 还新，跳过（避免降级）。";
        say "  要强制安装远端版本：raku-pm self-upgrade --force" if $name eq 'RakuPM';
        return False;
    }

    if $cmp == Same && !$force {
        my $rec = $!installer.recorded-git-sha($name, $local-ver);
        if $rec.chars && $rec eq $remote-sha {
            say "✓ 已是最新：{$name} {$local-ver}，远端提交 {$remote-sha} 与安装时一致，跳过。";
            return False;
        }
        if $rec.chars {   # 不一致：版本没动、内容动了（强推/改写历史）
            say "==> 版本相同（{$local-ver}）但内容已变：";
            say "    安装时提交 {$rec} → 远端现在 {$remote-sha}";
            say "    按远端内容重装。";
            return True;
        }
        # 没记录提交号（老版本装的）→ 别急着保守跳过：远端 clone 与 store 里的
        # 已装源码快照都在本地，逐文件比对即可（用户指出：不必依赖账本记录）。
        if $remote-source.defined {
            my $local-src = $!store.path-for($name, $local-ver);
            if $local-src.d {
                my ($same, $n) = self!content-diff($remote-source, $local-src);
                if $same {
                    say "✓ 已是最新：{$name} {$local-ver}，远端与已装源码 {$n} 个文件比对一致，跳过。";
                    return False;
                }
                say "==> 版本相同（{$local-ver}）但内容已变（远端与已装源码逐文件比对不一致），重装。";
                return True;
            }
            say "✓ 本地已是 {$local-ver}，与远端版本相同，跳过。";
            say "  （store 里没有该版本的源码快照，无法比对内容——如 zef 装的那份；";
            say "    要强制重装：raku-pm self-upgrade --force）";
            return False;
        }
        # 老路径：既没提交号、也没给远端源码可比
        say "✓ 本地已是 {$local-ver}，与远端版本相同，跳过。";
        say "  （该次安装未记录 git 提交号，无法校验内容是否一致；";
        say "    要强制重装：raku-pm self-upgrade --force）";
        return False;
    }

    say "==> 有新版本：{$local-ver} → {$remote-ver}" if $cmp == More;
    True
}

# 真正会装进 site 的源码内容（其余 t/README/.github/META6.json 不计入「代码是否变」）。
# store 的 META6.json 是依据 lib/ 反推重建的，与仓库原 META6.json 必然不同，
# 若把它算进比对，self-upgrade 会对任何包永远误报「内容已变」而重装。
my @SOURCE-ROOTS = 'lib', 'bin', 'resources';

# 逐文件比较两个发行版【源码内容】。返回 (是否一致, 文件数)。
# 只比 lib/bin/resources（见 @SOURCE-ROOTS）——其余文件（t/README/.github、
# META6.json、.git）要么 store 快照里就没有，要么 store 是重建的、与仓库原样不同，
# 都不代表「已装代码变没变」，算进去会让 MD5 兜底分支永远误判重装。
# 比对：文件集合 → 逐文件 MD5。RakuPM 源码量级小（几十文件 / 几百 KB），
# 纯 Raku MD5 的代价在 self-upgrade 场景可接受，且只在没有提交号记录时才走到。
method !content-diff(IO::Path $remote, IO::Path $local --> List) {
    my %r = self!content-map($remote, :roots(@SOURCE-ROOTS));
    my %l = self!content-map($local, :roots(@SOURCE-ROOTS));
    my $n = %r.elems;
    return (False, $n) unless $n == %l.elems;
    for %r.kv -> $rel, $sum {
        return (False, $n) unless %l{$rel}:exists && %l{$rel} eq $sum;
    }
    (True, $n)
}

# 目录内容清单：相对路径（统一 / 分隔）→ 文件内容 MD5。
# :roots 给定时只收这些顶层子树（源码内容比对用），否则收整个目录。
method !content-map(IO::Path $root, :@roots = () --> Hash) {
    my %out;
    return %out unless $root.d;
    if @roots {
        for @roots -> $r {
            my $d = $root.add($r);
            next unless $d.d;
            self!collect-content($d, $r, %out);
        }
    }
    else {
        self!collect-content($root, '', %out);
    }
    %out
}

method !collect-content(IO::Path $dir, Str $prefix, %out --> Nil) {
    for $dir.dir -> $e {
        my $rel = $prefix.chars ?? "$prefix/" ~ $e.basename !! $e.basename;
        # 跳过派生产物 / VCS 元数据：
        #   · 顶层与任意子目录里的 .git/.precomp/.digest 都排除
        #     （.precomp 可能出现在 lib/ 等任意子目录，不能只排顶层）。
        #   · .git 整段子树按前缀排除（clone 里有 .git，快照里没有）。
        next if $e.basename eq '.git' || $e.basename eq '.precomp'
             || $e.basename eq '.digest';
        next if $rel.starts-with('.git/') || $rel.starts-with('.precomp/');
        if $e.d {
            self!collect-content($e, $rel, %out);
        }
        else {
            %out{$rel} = md5-hex($e.slurp(:bin));
        }
    }
}

# 从指定 git 远端（URL 或本地仓库路径）升级 raku-pm 自己：
# clone/pull 到本地缓存 + 从源码重装。
#
# 先做升级检查（版本 + 提交号内容比对），已是最新就不下载不安装 ——
# git-cache 的 pull 是增量的，检查本身代价很小。
method !upgrade-from-remote(Str $url, Bool :$dry = False, Bool :$force = False --> Nil) {
    die "升级 raku-pm 需要 git，请先安装 Git 并加入 PATH"
        unless self!has-git;
    say "==> 从 git 远端升级 raku-pm：{$url}";

    # 升级检查：clone/pull 到 git-cache（增量），读远端 META6.json 的版本 +
    # 当前 HEAD 提交号。检查本身不装任何东西。
    my $cache = self!ensure-git-clone($url);
    my $remote-meta = $cache.add('META6.json');
    die "git 仓库 {$url} 缺少 META6.json（不是 Raku 发行版？）" unless $remote-meta.e;
    my $remote-ver  = RakuPM::Distribution.from-meta6-file($remote-meta).version;
    my $remote-sha  = self!git-short-sha($cache);

    # 升级检查：已是最新（版本一致且提交号一致，或无提交号记录时远端与已装
    # 源码逐文件比对一致）就跳过 —— upgrade-needed 内部已打印跳过原因。
    # :remote-source 把 clone 目录递过去供内容比对用（老安装没有提交号记录）。
    my $need = self.upgrade-needed('RakuPM', $remote-ver, $remote-sha,
                                   :$force, :remote-source($cache));
    return if !$need;

    # install-from-git 会复用 git-cache（代价小）并重装。
    # :force($force || $need) —— 「版本相同但内容已变」这个场景必须 force，
    # 否则 install-chain 的「已安装跳过」会把这次重装拦掉；用户显式 --force 同理。
    self.install-from-git($url, :$dry, :force($force || $need),
                          :preserve-version);
    say "";
    say "✓ raku-pm 已从 git 远端升级（{$url}）。";
    say "  跑 `raku-pm version` 确认 —— 若显示的还是旧版，";
    say "  多半是 PATH 里排在前面的那份没被换掉（见 `raku-pm env`）。";
}

# 从当前这份所在的 git 仓库升级 raku-pm 自己：git pull 最新 + 从本地源码重装。
# 这是开发者自装/自跑 raku-pm 时 self-upgrade 的优化路径（省一次 clone）。
method !upgrade-from-git(Str $repo-dir, Bool :$dry = False --> Nil) {
    # 1) 拉取最新（仅当装了 git、且非 --dry）。
    #    --ff-only：不会把本地提交和远端合并，避免误吞本地改动；
    #    若有未提交改动或分叉导致 pull 失败，降级为「用当前本地源码重装」并提示。
    my $did-pull = False;
    if $dry {
        say "（--dry）不执行 git pull，仅用当前本地源码重装";
    }
    elsif !self!has-git {
        note "未检测到 git 命令，将直接用当前本地源码重装（不拉取最新）";
    }
    else {
        my $proc = run('git', '-C', $repo-dir, 'pull', '--ff-only', :out, :err);
        if $proc.exitcode == 0 {
            say "==> git pull 完成：{$repo-dir}";
            $did-pull = True;
        }
        else {
            note "git pull 失败（可能本地有未提交改动或分叉），将用当前本地源码重装：\n"
               ~ ($proc.err.slurp(:close) // '');
        }
    }

    # 2) 从本地源码重装（:force 保证覆盖，即便版本号未变也同步最新代码）。
    self.install-from-dir($repo-dir.IO, :$dry, :force);
    say "";
    say "✓ raku-pm 已从本地仓库升级（{ $did-pull ?? '已 git pull 最新' !! '使用当前本地源码' }）。";
    say "  跑 `raku-pm version` 确认 —— 若显示的还是旧版，";
    say "  多半是 PATH 里排在前面的那份没被换掉（见 `raku-pm env`）。";
}

# 卸载 raku-pm 自己。
#
# 与 `uninstall RakuPM` 的区别：那个只是从 CUR::Installation 摘掉发行版，
# 这个还会清掉 raku-pm 自己在磁盘上留下的东西：
#   · store/RakuPM/（各版本的源码快照，往往占大头）
#   · target/bin/ 下的 wrapper（raku-pm / raku-pm.bat）
#   · 账本与锁文件里的条目
# 另外必须提醒：zef 装的那份不在我们管理范围内 ——
# 卸完 `raku-pm` 命令可能仍然存在（会跑 zef 装的那份）。
method self-remove(Bool :$dry = False --> Nil) {
    my @versions = $!installer.installed-versions('RakuPM');

    # 1) CUR::Installation + 自家账本 + 锁文件
    unless $dry {
        $!installer.uninstall('RakuPM');
        try { $!lock.remove('RakuPM') };
    }

    # 2) store 里的源码快照
    my $snap = $!store.root.add('RakuPM');
    if $snap.d {
        say "  清理存储快照：{$snap.absolute}";
        self!rm-tree($snap) unless $dry;
    }

    # 3) target/bin 下的 wrapper
    for 'raku-pm', 'raku-pm.bat' -> $name {
        my $w = $!target.add('bin').add($name);
        next unless $w.e;
        say "  删除 wrapper：{$w.absolute}";
        try { $w.unlink } unless $dry;
    }

    say "";
    say "已卸载 raku-pm"
      ~ (@versions.elems ?? "（原版本 {@versions.join(', ')}）" !! "")
      ~ ($dry ?? "（dry-run，未实际删除）" !! "") ~ "。";
    say "";
    say "注意：如果 zef 也曾装过 raku-pm，那份不在我们管理范围内 ——";
    say "      `raku-pm` 命令可能仍然存在（会跑 zef 装的那份）。";
    say "      要一并清掉：zef uninstall RakuPM";
}

# 递归删目录（Raku 的 IO::Path 没有 rmtree）
method !rm-tree(IO::Path $dir --> Nil) {
    return unless $dir.d;
    for $dir.dir -> $e {
        $e.d ?? self!rm-tree($e) !! (try { $e.unlink });
    }
    try { $dir.rmdir }
}

# ============ 查询 ============

# 展示 store 中缓存了哪些包。
# :$name 可选 —— 给模块名时只看那一个（展示它的全部缓存版本与各自的完整路径）；
# 不给则列全部。行内星号 = 当前激活版本。
#
# :$verify 默认 False —— 这是个「列目录」命令，不该顺手把每个版本的全部文件
# 读一遍算 MD5。纯 Raku 的 MD5 只有 ~0.2MB/s，store 里存了多份 RakuPM 时
# （每份含 lib + bin）光哈希就要几十秒，看起来像卡死。
# 真要校验内容完整性请用 --verify，或用专门的 `raku-pm verify`。
method show-store(Str $name = '', Bool :$verify = False --> Nil) {
    my @names = $name.chars ?? $!store.all-names.grep(* eq $name) !! $!store.all-names;

    if @names.elems == 0 {
        say $name.chars
            ?? "store 里没有 {$name}（试试 `raku-pm store` 看缓存了哪些包）"
            !! "存储为空（{$!store-root}）";
        return;
    }

    my $store-root = $!store-root.Str;
    say $name.chars
        ?? "{$name} 的缓存版本（{$store-root}）："
        !! "本地存储 {$store-root}：";

    for @names.sort -> $n {
        my @vs = $!store.cached-versions($n);
        my $active = $!installer.installed-version($n);
        # 版本目录按 semver 升序（与 installed-versions 同规则，不用字典序）
        @vs = RakuPM::Version.new.sort-versions(@vs);
        for @vs -> $v {
            my $mark = ($active.defined && $active eq $v) ?? '*' !! ' ';
            # 默认不校验（见方法头注释）：只标出「有没有记过指纹」，O(1) 不读文件内容。
            my $ok = $verify
                ?? ($!store.verify($n, $v) ?? '' !! '  [校验失败]')
                !! ($!store.digest-of($n, $v).chars ?? '' !! '  [无指纹]');
            # 完整路径 = store 的真实磁盘目录（名称里的 :: 已换成 -，path-for 给出真相）
            my $path = $!store.path-for($n, $v).absolute;
            say "  {$mark} {$n} {$v}{$ok}";
            say "       {$path}";
        }
    }
    say "";
    if $verify {
        say "（* = 当前激活版本；[校验失败] = 内容指纹对不上，可能被改动过）";
    }
    else {
        say "（* = 当前激活版本；路径是 store 里该版本源码缓存的完整位置，重装不需要再下载）";
        say "（默认不重算内容指纹——那要把每个版本的文件全读一遍，很慢；";
        say "  要校验完整性请加 --verify，或用 `raku-pm verify`）";
    }
}

# 对账自愈：site/（自己的安装仓库）里有、账本却缺记的包 → 补记。
# 历史版本格式差异、安装中断都可能造成这种不一致；不补记的话
# installed 看不到它，用户会以为 raku-pm 把自己装的包弄丢了。
# :$chain 可注入（测试用），生产路径默认走进程仓库链。
method reconcile-installed(:$chain = $*REPO.repo-chain --> Nil) {
    my %have = $!installer.list-installed.map({; $_<name> => True });
    for @$chain -> $repo {
        next unless $repo.defined && $repo ~~ CompUnit::Repository::Installation;
        # 只补记自己 site 里的包；zef 侧的包在 installed 里单独展示
        my $prefix = try { $repo.prefix.absolute } // '';
        next unless $prefix && $prefix eq $!installer.repo-prefix.absolute;
        for $repo.installed -> $d {
            my $n = $d.meta<name> // '';
            next if %have{$n};
            my %prov = $d.meta<provides> // {};
            my @p = %prov ~~ Hash ?? %prov.keys !! @(%prov);
            my $v = ($d.meta<version> // $d.meta<ver> // '0.0.0').Str;
            my $rd = RakuPM::Distribution.new(
                :name($n), :version($v),
                :auth(($d.meta<auth> // '').Str),
                :provides(@p), :depends({}));
            say "  · 账本缺记，从 site 补记：{$n} {$v}";
            $!installer.record-entry($rd);
            %have{$n} = True;
        }
    }
}

# 列出已安装。
# :$name 可选 —— 给模块名时只看那一个（它的全部版本、激活标记与来源）；
# 不给则列全部（own + zef 侧）。
# 版本字符串列表按 semver 升序（去重 + 去空）。
# 走 RakuPM::Version.sort-versions 统一入口——字典序会把 0.9.2 误判成
# 高于 0.13.0，显示与「取最高版本」都会错。
method !sort-versions(@v --> List) {
    RakuPM::Version.new.sort-versions(@v)
}

method list-installed(Str :$name = '' --> Nil) {
    self.reconcile-installed;

    # 数据源 1：raku-pm 账本
    my @list = $!installer.list-installed;
    @list = @list.grep({ $_<name> eq $name }) if $name.chars;

    # 数据源 2：zef 侧（仓库链上、不由 raku-pm 管理，但依赖解析会认）
    my %own = @list.map({; $_<name> => True });
    my %zef;
    for $*REPO.repo-chain -> $repo {
        next unless $repo.defined && $repo ~~ CompUnit::Repository::Installation;
        for $repo.installed -> $d {
            my $n = $d.meta<name> // '';
            next if %own{$n};
            next if !$n.chars;
            next if $name.chars && $n ne $name;
            my $v = ($d.meta<version> // $d.meta<ver> // '').Str;
            next unless $v.chars;
            %zef{$n}.push($v);
        }
    }

    if $name.chars && @list.elems == 0 && %zef.elems == 0 {
        say "{$name} 未安装（raku-pm 与 zef 的仓库里都没有）。";
        say "试试：raku-pm install {$name}";
        return;
    }
    if !$name.chars && @list.elems == 0 && %zef.elems == 0 {
        say "尚未安装任何包。";
        return;
    }

    if @list.elems {
        say $name.chars ?? "已安装（raku-pm）：{$name}" !! "已安装（raku-pm）：";
        for @list -> $r {
            # 多版本共存：同一个包可能装了几个版本，都列出来，最高的那个标 *
            my @vs = $!installer.installed-versions($r<name>);
            my $top = $!installer.installed-version($r<name>);
            for @vs -> $v {
                my $mark = ($v eq $top) ?? '*' !! ' ';
                say "  {$mark} {$r<name>} {$v}";
            }
            # 自装/克隆的包显示来源目录 —— 重装或改代码时知道去哪找
            say "      源：{$r<source>}" if $r<source>.defined && $r<source>.chars;
        }
        say "";
        say "（* = 不指定版本时 `use` 会拿到的那个；`use <模块>:ver<x.y.z>` 可精确选版本）";
        say "（要让 raku 找得到这些包：{$!installer.raku-lib-spec}）";
    }

    if %zef.elems {
        say "" unless $name.chars;
        if $name.chars {
            my $vs = self!sort-versions(%zef{$name}).join(', ');
            say "zef 侧已装（不由 raku-pm 管理，但依赖解析会认）：{$name} $vs";
        }
        else {
            say "zef 侧已装（不由 raku-pm 管理，但依赖解析会认）：";
            for %zef.keys.sort -> $n {
                my $vs = self!sort-versions(%zef{$n}).join(', ');
                say "    {$n} $vs";
            }
        }
    }
}

# 打印让 raku 能找到已装包所需的环境变量设置。
# 多版本解析依赖 CUR::Installation 的元数据，所以必须用 `inst#` 前缀——
# 少了它，Rakudo 会把目录当普通文件仓库，`:ver<>` 约束就形同虚设。
method show-env(--> Nil) {
    my $spec     = $!installer.raku-lib-spec;
    my $bin-path = $!target.add('bin').absolute;
    say "# bash / zsh / Git Bash：";
    say "export RAKULIB=\"$spec\"";
    say "# 重要：要把 \$bin-path 放到 PATH 最前（在 rakudo site/bin 之前）——";
    say "# 否则 zef 装的旧 raku-pm wrapper（断链/过期）会排在前面让你敲错版本。";
    say "export PATH=\"$bin-path:\$PATH\"";
    say "";
    say "# PowerShell：";
    say "\$env:RAKULIB = \"$spec\"";
    say "\$env:PATH = \"$bin-path;\$env:PATH\"";
    say "";
    say "# cmd.exe：";
    my $w = $spec.subst('\\', '\\\\', :g);
    my $b = $bin-path.subst('\\', '\\\\', :g);
    say "set RAKULIB=$w";
    say "set PATH=$b;%PATH%";
    say "";
    say "# 或者每次运行临时指定：";
    say "raku -I\"$spec\" your-script.raku";
    say "";
    say "# bin/ 里是装包时自动放进去的可执行脚本 wrapper（如 raku-pm）——";
    say "# 加到 PATH 后就能直接敲命令名运行。Windows cmd/PowerShell 上";
    say "# 如果 PATH 找不到，看看 `$bin-path` 下是不是有 wrapper 文件。";
    say "";

    # 扫 PATH 中所有 raku-pm 候选：用户装了多个版本后最容易踩这个坑
    self!show-rakupm-on-path();
}

# 列出 PATH 中所有 raku-pm 候选位置 + 状态。
# 这是「装了多个版本后哪个 raku-pm 会被敲到」的真相来源 —— 如果最前面
# 那个不是 $!target/bin/raku-pm，用户敲 raku-pm 跑的就是别的副本。
method !show-rakupm-on-path(--> Nil) {
    my @cands = self.detect-bin-on-path('raku-pm');
    return unless @cands;
    say "PATH 中的 raku-pm 候选（按命中顺序，第一个就是 `raku-pm` 实际跑的那份）：";
    for @cands.kv -> $i, $c {
        my $tag = $c<ours> ?? '  ← 自装的（本次）' !! '';
        # Raku 的 Str **没有 .pad 方法**（那是别的语言的 API）——
        # 写成 .pad 会直接 "No such method 'pad' for string" 崩掉，
        # 用户跑 `raku-pm env` 时当场炸。左对齐要用 .fmt('%-Ns')。
        # 单独存变量：插值里塞引号+格式化串很容易踩转义坑（踩过多次）。
        my $state = $c<status>.Str.fmt('%-18s');
        say "  [$i] $state {$c<path>}$tag";
    }
    if @cands.first({ !.<ours> && .<status> ~~ any('broken-symlink', 'missing') }) {
        say "";
        say "⚠  有断链 / 不存在的旧 wrapper，请手动删除。";
    }
}

# 通用 PATH 候选扫描（按命令名）。简化版：只走 which/where，不碰 cygpath。
# 返回 List of Hash: path / status / ours。
#   status = real-file | symlink-ok | broken-symlink | missing
#   ours   = True 当且仅当 path 解析后等于 $!target/bin/<name>
# 公开（去掉 !）：测试要直接调，私有方法外部调不到。
method detect-bin-on-path(Str $name --> List) {
    my @out;
    my %seen;
    my $own-bin = $!target.add('bin').absolute;

    # which -a (Unix) / where (Windows) 列出所有候选。
    # 不依赖 cygpath —— Windows 用 where（返回 Windows 原生路径），
    # Unix/Linux/WSL 用 which（返回原生路径），Raku 都能直接处理。
    # Windows 的 where 只搜标准可执行扩展名（.exe/.bat/.cmd），
    # 所以额外搜 <name>.bat 以覆盖 bash wrapper 对应的 .bat 文件。
    my @cands;
    if $*DISTRO.is-win {
        for $name, $name ~ '.bat' -> $query {
            my $proc = run('where', $query, :out, :err);
            @cands.append($proc.out.slurp(:close).lines.map(*.trim).grep(*.chars))
                if $proc.exitcode == 0;
        }
    }
    else {
        my $proc = run('which', '-a', $name, :out, :err);
        @cands = $proc.out.slurp(:close).lines.map(*.trim).grep(*.chars)
            if $proc.exitcode == 0;
    }

    for @cands -> $p {
        next if %seen{$p}++;
        my $io = $p.IO;
        my $status = 'missing';
        if $io.l {
            my $target = try { $io.resolve.Str } // '';
            $status = (!$target.chars || !$target.IO.e) ?? 'broken-symlink' !! 'symlink-ok';
        }
        elsif $io.e {
            $status = 'real-file';
        }
        my $ours = $p.starts-with($own-bin);
        @out.push: %( path => $p, status => $status, ours => $ours );
    }
    @out
}

method list-available(--> Nil) {
    say "仓库中的发行版：";
    my %seen;
    for @!repos -> $repo {
        for $repo.all-distributions -> $name {
            next if %seen{$name}++;
            say "  · $name";
        }
    }
}

# 在生态里按名字/描述搜索发行版（同名只显示最新版本）。
#
# 已安装的包（raku-pm 账本 + zef 侧仓库链）也纳入结果：
# search 的真实意图往往是「这东西在哪 / 我装没装」，而不只是「仓库里有没有」。
# RakuPM 自己就是典型——它不在任何索引里，但已装在 site/（self-upgrade 装的），
# 过去 search 永远扑空，用户会误以为要把它塞进某个仓库才搜得到。
method search(Str $q --> Nil) {
    my @found;
    for @!repos -> $repo {
        next unless $repo.can('search-rows');
        @found.append($repo.search-rows($q));
    }

    my %installed = self!installed-matching($q);

    my %best;
    for @found -> %r {
        my $name = %r<name>;
        # 注意用 cmp 而不是 > ：RakuPM::Version 只实现了 cmp，
        # 用 > 会去找 Real/Numeric 而报 "Cannot resolve caller Real(...)"。
        unless %best{$name}:exists
            && RakuPM::Version.from-string(%best{$name}<version>).cmp(
                   RakuPM::Version.from-string(%r<version>)) != Less {
            %best{$name} = %r;
        }
    }
    # 只装了、仓库里没有的（RakuPM 自己、纯本地开发的包……）
    my @only-installed = %installed.keys.grep({ %best{$_}:!exists }).sort;

    if %best.elems == 0 && @only-installed.elems == 0 {
        say "未找到匹配 '$q' 的发行版（仓库与已装包里都没有）";
        return;
    }

    say "匹配到 {%best.elems + @only-installed.elems} 个发行版：";
    for %best.values.sort(*<name>) -> %r {
        # 注意：字符串里 `$tag{...}` 会被 Raku 当成对 $tag 的关联下标访问
        # （"Type Str does not support associative indexing"），
        # 所以这里必须用 `{$tag}` 显式插值块。
        my $tag = %r<repo> ?? "[{%r<repo>}] " !! '';
        # 仓库里有、且本地也装了 → 标注已装版本。装了很多个时只报最高 + 数量，
        # 否则一行能拖出十几屏（自装的 RakuPM 就是重灾区）。
        my @iv = @(%installed{%r<name>} // []);
        my $have = @iv.elems
            ?? "  （已装 " ~ (@iv.elems > 1
                                ?? "{@iv[*-1]} 等 {@iv.elems} 个版本"
                                !! @iv[0]) ~ "）"
            !! '';
        say "  · {$tag}{%r<name>} {%r<version>}  ({%r<auth> // '?'}){$have}";
        say "    {%r<description> // ''}" if %r<description>;
    }
    for @only-installed -> $n {
        my @iv = @(%installed{$n});
        my $vs = @iv.elems > 1 ?? "{@iv[*-1]} 等 {@iv.elems} 个版本" !! (@iv[0] // '');
        say "  · [已装] $n $vs";
    }
    say "\n（[方括号] 为发行版来自哪个仓库；同名只显示最高版本；";
    say "  [已装] = 本地已安装但不在任何仓库索引里）";
}

# 收集本地已安装、且匹配关键词的包：name => 版本列表。
# 数据源两路：raku-pm 账本（含 self-upgrade 装的 RakuPM 自己）+
# 仓库链上 zef 装的（跳过自己的 site/，那份已在账本里）。
# 匹配范围：发行版名 + provides（装了的包常只记得模块名）。
method !installed-matching(Str $q --> Hash) {
    my $lc = $q.lc;
    my %out;

    for $!installer.list-installed -> $e {
        my $n = $e<name> // '';
        next unless $n.chars;
        my @prov = @($e<provides> // []);
        next unless $n.lc.contains($lc) || @prov.first({ .lc.contains($lc) }).defined;
        # 外层括号必须加：slurpy 展开会让 sort-versions 收到多个独立参数而报错
        my @v = RakuPM::Version.new.sort-versions(
            (|@($e<versions> // []), ($e<version> // '')));
        %out{$n} = @v if @v.elems;
    }

    my $own = $!installer.repo-prefix.absolute;
    for $*REPO.repo-chain -> $repo {
        next unless $repo.defined && $repo ~~ CompUnit::Repository::Installation;
        next if (try $repo.prefix.absolute) eq $own;
        for $repo.installed -> $d {
            my $n = $d.meta<name> // '';
            next unless $n.chars;
            my %prov = $d.meta<provides> // %%;
            my @names = %prov ~~ Hash ?? %prov.keys !! @(%prov);
            next unless $n.lc.contains($lc) || @names.first({ .lc.contains($lc) }).defined;
            my $v = ($d.meta<version> // $d.meta<ver> // '').Str;
            next unless $v.chars;
            %out{$n} = [] unless %out{$n}:exists;
            %out{$n}.push($v) unless $v (elem) @(%out{$n});
        }
    }
    %out
}

# 展示锁文件内容
method show-lock(--> Nil) {
    print $!lock.describe;
}

# 校验所有已安装包的内容完整性
method verify-all(--> Nil) {
    my @list = $!installer.list-installed;
    my $bad = 0;
    for @list -> $r {
        my $ok = $!store.verify($r<name>, $r<version>);
        say "  {$r<name>} {$r<version>}: {$ok ?? '正常' !! '已被修改'}";
        $bad++ unless $ok;
    }
    say $bad == 0 ?? "✓ 全部 {@list.elems} 个包校验通过" !! "✗ {$bad} 个包校验失败";
}

# :$version 为空 → 整包卸载（所有版本）；指定 → 只卸那一个版本，其余保留。
method uninstall(Str $name, Str :$version = '' --> Nil) {
    my $ver = $version.trim;
    $!installer.uninstall($name, :$ver);
    # 锁文件按【包】记录：只卸单个版本时这个包还在用，锁条目要留着
    $!lock.remove($name) unless $ver.chars;
    say $ver.chars ?? "已卸载 $name $ver" !! "已卸载 $name";
}

# ============ 源码目录安装（git clone / 本地目录）============
#
# 这两种情况本质相同：目标包【不在任何仓库里】，Resolver 看不见它，
# 只能由我们把它接到依赖链的最后。区别只是它的源码目录从哪来。

# 从 git URL 安装一个发行版【及其全部依赖】。
#
# 流程与仓库安装完全一致：clone → 解析 META6.json → 递归解析依赖
# → 自底向上 入 store / 跑测试 / 装进 site/ → 写锁。
method install-from-git(Str $url,
                        Bool :$locked = False, Bool :$dry = False,
                        Bool :$no-test = False, Bool :$no-build = False,
                        Bool :$no-native-check = False, Bool :$force = False,
                        Bool :$preserve-version = False --> Nil) {
    die "找不到 git 命令，请先安装 Git 并加入 PATH" unless self!has-git;

    # clone（或复用已有 clone）并读出 META6.json
    my $cache-dir = self!ensure-git-clone($url);
    my $dist      = self!distribution-from-git($url, $cache-dir, :$preserve-version);

    self!install-local-dist($dist, $cache-dir, "   ← git: $url",
                            :$locked, :$dry, :$no-test, :$no-build,
                            :$no-native-check, :$force);

    # 记录安装时对应的 git 提交号：self-upgrade 的「同版本不同内容」检测靠它
    # 判断「版本号没变但上游被强推 / 改写历史」—— 此时版本相同、内容已不同。
    # --dry 不落盘，不记录；安装失败（Installer 抛错）也走不到这里。
    unless $dry {
        my $sha = self!git-short-sha($cache-dir);
        $!installer.set-git-sha($dist.name, $dist.version, $sha);
    }
}

# 从本地目录安装一个发行版【及其全部依赖】—— 对应 zef 的 `zef install .`。
#
# 注意：不能靠 `RAKUPM_REPO=<发行版根目录>` 来做这件事。Local 仓库的布局是
# 「一个仓库目录下挂多个发行版子目录」（repo/DistA/META6.json），它只扫子目录；
# 而一个发行版的 META6.json 就在自己的根目录上，扫不到。
method install-from-dir(IO::Path $dir,
                        Bool :$locked = False, Bool :$dry = False,
                        Bool :$no-test = False, Bool :$no-build = False,
                        Bool :$no-native-check = False, Bool :$force = False --> Nil) {
    my $path = $dir.absolute.IO;
    die "目录不存在：{$path}" unless $path.d;

    my $meta = self!find-meta-file($path);
    die "{$path} 里找不到 META6.json / META.json，无法识别为一个发行版"
        unless $meta.defined;

    my $dist = RakuPM::Distribution.from-meta-file($meta);
    self!install-local-dist($dist, $path, "   ← 本地目录: {$path}",
                            :$locked, :$dry, :$no-test, :$no-build,
                            :$no-native-check, :$force);

    # 本地目录若是 git 工作树（开发者 `install .` 自装），记录 HEAD 提交号。
    # 这样 self-upgrade 能走「提交号一致即跳过」的快路径，而不是退化成
    # 逐文件比对——store 快照只含 lib/bin/resources/META，不含 t/README，
    # 与整仓 clone 逐文件比对永远判「内容已变」而误重装（见下面 #2）。
    # 非 git 目录不记录（!in-git-repo 返回 False），不影响普通本地安装。
    unless $dry {
        if self!in-git-repo($path.Str) {
            my $sha = self!git-short-sha($path);
            $!installer.set-git-sha($dist.name, $dist.version, $sha) if $sha.chars;
        }
    }
}

# 在一个目录里找元数据文件，优先 Raku 标准的 META6.json
method !find-meta-file(IO::Path $dir --> IO::Path) {
    for 'META6.json', 'META.json' -> $name {
        my $f = $dir.add($name);
        return $f if $f.e;
    }
    IO::Path
}

# git / 本地目录两条安装路径的公共部分。
# $dist 是目标包，$source 是它的源码目录（clone 目录或本地目录），
# $tag 只是打印时标注一下来源。
method !install-local-dist(RakuPM::Distribution $dist, IO::Path $source, Str $tag,
                           Bool :$locked = False, Bool :$dry = False,
                           Bool :$no-test = False, Bool :$no-build = False,
                           Bool :$no-native-check = False, Bool :$force = False --> Nil) {
    # --locked 要求锁文件已存在：没有锁直接报错（git / 本地目录安装同样受保护）。
    self!assert-lock-exists($locked);

    # 递归解析依赖：与仓库安装同一套 Resolver，各索引候选合并后取满足约束的最高版本
    my @deps  = self.resolve-deps-of($dist);
    # 目标包接在最后 —— 它不在仓库里，Resolver 看不见它
    my @order = (|@deps, $dist);

    $!lock.enforce(@order) if $locked;

    say "将安装 {@order.elems} 个发行版（自底向上，依赖优先）：";
    for @order -> $d {
        my $t = $d === $dist ?? $tag !! '';
        say "  · {$d.identity()}{$t}";
    }

    # 本地库检查覆盖整条链：依赖包同样可能依赖系统库
    self!check-native-libs(@order) unless $no-native-check;

    if $dry {
        say "--dry：仅解析，未落盘";
        return;
    }

    # 目标包的源码目录不在仓库里，用调用方给的这份
    my %override = "{ $dist.name }\0{ $dist.version }" => $source;
    self!install-chain(@order, %override, :$no-test, :$no-build, :$force);

    $!lock.write(@order, :store($!store));
    say "✓ 完成。锁文件已更新：{$!lock-path}";
}

# 递归解析一个发行版的依赖，返回【不含它自己】的自底向上安装顺序。
#
# 用于 git 安装：目标包不在任何仓库里，Resolver 只能看见它的依赖，
# 由调用方把目标包拼到最后。公开出来是为了可测，也方便外部拿到
# 「某个发行版的完整依赖闭包」。
# 依赖是否已被已安装的包满足。对齐 zef 的「只装缺失的依赖」：
# 依赖模块若已安装（raku-pm 账本或 zef 的仓库链上都有）且版本满足约束，
# 就不必再从仓库解析 —— 这也是本地自装包能被其他本地包当依赖的前提
# （它们不在任何生态索引里，纯靠仓库解析必死）。
# 模块名按 provides 匹配（提供者的发行版名可能不同于模块名）。
method !dep-satisfied(Str $module, Str $constraint --> Bool) {
    # 数据源 1：raku-pm 自己的账本。
    # 依赖名也可能按【发行版名】声明（fez:ver<38+> 这种，provides 里没有小写 fez），
    # 所以发行版名相同同样算满足。
    my $ledger = $!installer.list-installed
        .first({ $module (elem) @($_<provides> // []) || $_<name> eq $module });
    if $ledger.defined {
        my @vs = |@($ledger<versions> // []), ($ledger<version> // '');
        for @vs.grep(*.chars).unique -> $v {
            return True if RakuPM::Version.from-string($v).satisfies($constraint);
        }
    }
    # 数据源 2：进程仓库链上的 Installation 仓库（zef 装的）
    for $*REPO.repo-chain -> $repo {
        next unless $repo.defined && $repo ~~ CompUnit::Repository::Installation;
        for $repo.installed -> $d {
            my %prov = $d.meta<provides> // {};
            my @names = %prov ~~ Hash ?? %prov.keys !! @(%prov);
            next unless $module (elem) @names || ($d.meta<name> // '') eq $module;
            my $v = ($d.meta<version> // $d.meta<ver> // '').Str;
            return True if $v.chars
                && RakuPM::Version.from-string($v).satisfies($constraint);
        }
    }
    False
}

method resolve-deps-of(RakuPM::Distribution $dist --> List) {
    my @specs;
    for $dist.depends.kv -> $module, $constraint {
        # 自己提供的模块不算外部依赖（有些包的 META6 会把自己提供的模块也写进 depends）
        next if $dist.provides-module($module);
        # 已被已安装的包满足（raku-pm 或 zef 装的）→ 不再要求仓库里有。
        # 对齐 zef 的「只装缺失的依赖」—— 你自装的本地包（Grammar::DSN 这类
        # 生态索引里没有的）因此可以被其他本地包当依赖使用。
        next if self!dep-satisfied($module, $constraint);
        @specs.push(%( module => $module, constraint => $constraint ));
    }
    return () unless @specs;

    my $resolver = RakuPM::Resolver.new(:repos(@!repos));
    my @order = $resolver.resolve-all(@specs);
    self!report-cycles($resolver.cycles);

    # 目标包自己也提供某些模块。若依赖树里出现了另一个「提供同一模块」的发行版，
    # 以目标包为准 —— 用户明确指定要装 git 上的这一份。
    @order.grep({
        !$_.provides.first({ $dist.provides-module($_) })
    }).List
}

# 查某个模块的已装版本与激活版本（raku-pm version <模块名>）。
# 数据源两处：raku-pm 自己的账本（target/site），以及进程仓库链上的
# Installation 仓库（zef 装的 site/home/vendor）。激活 = `use <模块>` 时
# 实际加载的那份：raku-pm site 在 RAKULIB 上排最前，有就取其中最高版本；
# 否则取仓库链上第一个命中的版本。
method module-version(Str $name --> Nil) {
    my @own = $!installer.installed-versions($name);

    my @chain;
    for $*REPO.repo-chain -> $repo {
        next unless $repo.defined && $repo ~~ CompUnit::Repository::Installation;
        for $repo.installed -> $d {
            next unless ($d.meta<name> // '') eq $name;
            my $v = ($d.meta<version> // $d.meta<ver> // '').Str;
            next unless $v.chars;
            # raku-pm site 里已列过的版本不再重复（RAKULIB 设了时自己的 site 也在链上）
            next if $v (elem) @own;
            my $prefix = try { $repo.prefix.absolute } // '';
            @chain.push(%( version => $v, source => $prefix ));
        }
    }

    unless @own.elems || @chain.elems {
        say "{$name} 未安装（raku-pm 与 zef 的仓库里都没找到）。";
        say "试试：raku-pm install {$name}";
        return;
    }

    say "{$name} 的已安装版本：";
    my $active = @own.elems ?? $!installer.installed-version($name) !! @chain[0]<version>;
    for @own -> $v {
        my $mark = ($v eq $active) ?? '   ← 激活（raku-pm site）' !! '';
        say "  {$v}{$mark}";
    }
    for @chain -> $r {
        my $mark = (!@own.elems && $r<version> eq $active)
            ?? '   ← 激活（仓库链第一个命中）' !! '';
        say "  {$r<version>}   （{$r<source>}）{$mark}";
    }
    say "";
    say "激活 = 不指定版本时 `use {$name}` 实际加载的那份；";
    say "多版本精确选：`use {$name}:ver<x.y.z>`（RAKULIB：{$!installer.raku-lib-spec}）。";
}

# 检测 git 是否可用
method !has-git(--> Bool) {
    # 测试钩子：置 RAKUPM_NO_GIT 可强制「无 git」分支（避免真的去连网络）。
    return False if %*ENV<RAKUPM_NO_GIT>;
    try { run('git', '--version', :out); True } // False
}

# 把 git URL 规整成一个本地 cache 目录，已存在则 pull，否则 clone。
method !ensure-git-clone(Str $url --> IO::Path) {
    my $cache-root = $!target.add('git-cache');
    my $key        = self!git-cache-key($url);
    my $cache-dir  = $cache-root.add($key);

    if $cache-dir.d {
        say "==> 更新本地缓存：$cache-dir";
        my $proc = run('git', '-C', $cache-dir.Str, 'pull', '--ff-only',
                       :out, :err);
        if $proc.exitcode != 0 {
            note "git pull 失败，尝试复用本地缓存";
        }
    }
    else {
        $cache-root.mkdir;
        say "==> 克隆到本地缓存：$cache-dir";
        my $proc = run('git', 'clone', '--depth', '1', $url, $cache-dir.Str,
                       :out, :err);
        die "git clone 失败（exit={$proc.exitcode}）" if $proc.exitcode != 0;
    }

    $cache-dir
}

# 把 URL 规整成文件系统安全的相对路径：
#   https://github.com/raku-community-modules/File-Temp.git
#   → github.com/raku-community-modules/File-Temp.git
#   git@github.com:foo/bar.git
#   → github.com/foo/bar.git
method !git-cache-key(Str $url --> Str) {
    my $u = $url;

    if $u.starts-with('git@') {
        # git@host:path → host/path（去掉 git@ 前缀，冒号换斜杠）
        $u = $u.substr(4);
        $u = $u.subst(':', '/');
    }
    elsif $u.starts-with('https://') {
        $u = $u.substr('https://'.chars);
    }
    elsif $u.starts-with('http://') {
        $u = $u.substr('http://'.chars);
    }
    elsif $u.starts-with('git://') {
        $u = $u.substr('git://'.chars);
    }

    $u ~~ s/^ \/+ //;
    $u = $u.subst(/ <[\/\\]> /, '/', :g);
    $u
}

# 从 clone 出的目录读 META6.json 构造 Distribution。
# 普通 git 安装：版本号用 0.0.0-<git-sha7>，auth 用 git:<host>。
#   （HEAD 没有 tag 版本概念，不解析 tag 当版本。）
# :$preserve-version —— 升级 raku-pm 自己时传 True：META6.json 里的 version
#   才是权威（每次发版都 bump），必须用真版本，否则 `raku-pm version`
#   会显示 0.0.0-* 这种伪版本（Windows 下 wrapper 在 target/bin，
#   读不到仓库根 META6.json，只能回退到仓库链里装的那份 → 误导成 0.0.0）。
method !distribution-from-git(Str $url, IO::Path $cache-dir,
                              Bool :$preserve-version = False
                              --> RakuPM::Distribution) {
    my $meta6 = $cache-dir.add('META6.json');
    die "git 仓库 $url 缺少 META6.json（不是 Raku 发行版？）" unless $meta6.e;

    my $sha = self!git-short-sha($cache-dir);
    my $dist = RakuPM::Distribution.from-meta6-file($meta6);
    my $host = self!host-of($url);

    # 升级 raku-pm 自己：保留 META6.json 里的真版本与 auth
    # （name/provides/depends 同样来自 META6，避免丢掉）。
    if $preserve-version {
        return RakuPM::Distribution.new(
            :name($dist.name),
            :version($dist.version),
            :auth($dist.auth),
            :description($dist.description),
            :provides($dist.provides),
            :depends($dist.depends),
        );
    }

    # 强制覆盖 version 与 auth（git 仓库拿 HEAD，不读 tag 当版本）
    RakuPM::Distribution.new(
            :name($dist.name),
            :version("0.0.0-{$sha}"),
            :auth("git:{$host}"),
            :description($dist.description),
            :provides($dist.provides),
            :depends($dist.depends),
        )
}

method !git-short-sha(IO::Path $dir --> Str) {
    my $proc = run('git', '-C', $dir.Str, 'rev-parse', '--short=7', 'HEAD',
                   :out);
    $proc.out.slurp(:close).trim
}

method !host-of(Str $url --> Str) {
    if $url.starts-with('https://') {
        return $url.substr(8).split('/', 2)[0] // 'unknown';
    }
    if $url.starts-with('http://') {
        return $url.substr(7).split('/', 2)[0] // 'unknown';
    }
    if $url.starts-with('git@') {
        # git@host:path
        my $rest = $url.substr(4);
        return $rest.split(':', 2)[0] // 'unknown';
    }
    'unknown'
}

# ============ 内部 ============

method !resolve(Str $module, Str $constraint, Str $auth = '' --> List) {
    my $resolver = RakuPM::Resolver.new(:repos(@!repos));
    my @order = $resolver.resolve($module, $constraint, :auth($auth));
    self!report-cycles($resolver.cycles);
    @order.List
}

# 依赖环提示。生态索引里确实存在互相依赖的发行版数据，Resolver 已经把它们
# 排到末尾继续装了，这里只是告诉用户「顺序上我们做了妥协」。
method !report-cycles(@cycles --> Nil) {
    return unless @cycles.elems;
    note "";
    note "⚠  检测到依赖环（已按名字兜底排序，不影响安装，但顺序可能与作者预期不同）：";
    for @cycles.unique -> $c {
        note "    · $c";
    }
}

# 从仓库定位某发行版的源码目录。
# 关键：由仓库自己回答（它才知道内部布局），Client 不靠目录名猜测。
method !source-dir-for(RakuPM::Distribution $dist --> IO::Path) {
    for @!repos -> $repo {
        my $dir = $repo.source-dir-for($dist.name, $dist.version);
        return $dir if $dir.defined && $dir.d;
    }
    die "无法定位发行版 {$dist.name} {$dist.version} 的源码目录";
}

# 把某个发行版的源码取到指定目录 —— 只取源码，不安装、不解析依赖。
#
# 主要用途是填充「本地目录仓库」：
#   raku-pm fetch HTTP::Client --to=~/my-dists
#   raku-pm repos add ~/my-dists
# 之后这些包就能按名安装、能被依赖解析自动找到、也能被 search 搜到。
#
# 刻意不复用 !resolve：那边会把依赖一起解析，而 fetch 只想要目标这一份源码；
# 本地场景里依赖未必在任何仓库中，一 resolve 就死。
#
# :$version  精确版本；不给则取满足约束的最高版本（即最新）
# :$to       目标目录，默认当前目录。会在其下建 <发行版名>/ 子目录。
method fetch(Str $spec, Str :$to = '.', Str :$version = '' --> Nil) {
    my $constraint = $version.trim.chars ?? "= {$version.trim}" !! '';

    # 既能按模块名（provides）也能按发行版名取
    my @names = |self!dist-names-for-module($spec);
    @names.push($spec) unless @names.elems;

    my ($name, $ver) = ('', '');
    for @names.unique -> $n {
        my @vs;
        for @!repos -> $r { @vs.append(|$r.available-versions($n)) }
        @vs = @vs.grep(*.chars).unique;
        next unless @vs.elems;
        my $best = RakuPM::Version.new.pick-best($constraint, @vs);
        next unless $best.chars;
        ($name, $ver) = ($n, $best);
        last;
    }

    unless $name.chars {
        die "在所有已配置的仓库里都找不到 {$spec}"
          ~ ($constraint.chars ?? "（版本约束 {$constraint}）" !! '')
          ~ "。\n已配置的仓库：{@!repos.map(*.id).join(', ')}";
    }

    my $dist;
    for @!repos -> $r {
        $dist = try $r.fetch-distribution($name, $ver);
        last if $dist.defined;
    }
    die "无法从仓库读取 {$name} {$ver} 的元数据" unless $dist.defined;

    # 生态仓库会在这一步下载 tar 包并解包（带缓存，重复取不重复下载）
    my $src = self!source-dir-for($dist);

    my $dest-root = $to.IO;
    $dest-root.mkdir;
    my $safe = $name.subst('::', '-', :g);
    my $dest = $dest-root.add($safe);
    # 同名不同版本并存：目录已存在就带上版本号，避免静默覆盖
    $dest = $dest-root.add("{$safe}-{$ver}") if $dest.d;

    self!copy-dir($src, $dest);

    say "==> 已取到源码：{$name} {$ver}";
    say "    源  ：{$src.absolute}";
    say "    目标：{$dest.absolute}";
    say "";
    say "把它加成仓库就能按名安装（依赖解析与 search 也认）：";
    say "    raku-pm repos add {$dest-root.absolute}";
}

# 递归复制目录树（fetch 用）。
# 跳过 .precomp：预编译字节码是派生产物，复制它只会白占空间、
# 并让后续内容指纹计算慢十几倍（见 Store.!copy-tree 的同款处理）。
method !copy-dir(IO::Path $src, IO::Path $dest --> Nil) {
    $dest.mkdir;
    for $src.dir -> $e {
        next if $e.basename eq '.precomp';
        my $d = $dest.add($e.basename);
        $e.d ?? self!copy-dir($e, $d) !! $e.copy($d);
    }
}

# 找到能提供某模块名的发行版名字
method !dist-names-for-module(Str $module --> List) {
    my @out;
    for @!repos -> $repo {
        @out.append(|$repo.find-providers($module));
    }
    @out.unique.List
}