# RakuPM::Client — 编排器
#
# 仿 zef 的 Zef::Client：自己不干活，只把 Resolver / Store / Installer / Lock
# 按顺序编排起来。完整安装流程现在是：
#
#   解析(resolve) → 入存储(store) → 激活(install) → 写锁(lock)

use RakuPM::Repository::Local;
use RakuPM::Repository::Ecosystem;
use RakuPM::Resolver;
use RakuPM::Store;
use RakuPM::Installer;
use RakuPM::Lock;
use RakuPM::Distribution;
use RakuPM::Version;

unit class RakuPM::Client;

has RakuPM::Repository @.repos;
has IO::Path  $.target is required;   # 安装根目录，如 ~/.raku-pm
has IO::Path  $.store-root;           # 包存储目录
has IO::Path  $.lock-path;            # 锁文件路径
has RakuPM::Store     $.store;
has RakuPM::Installer $.installer;
has RakuPM::Lock      $.lock;

submethod TWEAK(:$repo-root) {
    @!repos = [ RakuPM::Repository::Local.new(:root(($repo-root // '.').IO)) ] unless @!repos;

    # 默认布局：target 下分 store/ 存包，锁文件放 target/raku-pm.lock
    $!store-root //= $!target.add('store');
    $!lock-path  //= $!target.add('raku-pm.lock');

    $!store     = RakuPM::Store.new(:root($!store-root));
    $!installer = RakuPM::Installer.new(:target($!target), :store($!store));
    $!lock      = RakuPM::Lock.new(:path($!lock-path));
}

# ============ 安装 ============

# 安装一个模块及其依赖
# :version   精确指定版本（如 "1.2.0"）
# :locked    lock 与解析结果不符时直接报错（CI 用）
# :dry       只解析不落地
method install(Str $module, Str $constraint = '',
               Str :$version, Bool :$locked = False, Bool :$dry = False --> Nil) {

    # 精确版本优先级高于范围约束
    my $effective = $version.defined ?? "= $version" !! $constraint;

    my @order = self!resolve($module, $effective);

    if @order.elems == 0 {
        note "没有需要安装的内容";
        return;
    }

    # 严格模式：lock 与解析结果必须一致
    $!lock.enforce(@order) if $locked && $!lock.exists;

    say "将安装 {@order.elems} 个发行版：";
    for @order -> $dist {
        say "  · {$dist.identity()}";
    }

    if $dry {
        say "--dry：仅解析，未落盘";
        return;
    }

    # 阶段一：入 store（相当于下载缓存）
    for @order -> $dist {
        if $!store.has($dist.name, $dist.version) {
            say "==> 已在存储中：{$dist.name} {$dist.version}";
        }
        else {
            my $source = self!source-dir-for($dist);
            my $digest = $!store.put($dist, $source);
            say "==> 存入存储：{$dist.name} {$dist.version} ({$digest.substr(0,8)})";
        }
    }

    # 阶段二：从 store 激活到 lib
    for @order -> $dist {
        $!installer.install($dist);
        say "==> 已激活 {$dist.name} {$dist.version}";
    }

    # 阶段三：写锁文件
    $!lock.write(@order, :store($!store));
    say "✓ 完成。锁文件已更新：{$!lock-path}";
}

# 升级：把已安装的包升到仓库中满足约束的最高版本
method upgrade(Str $name, Bool :$dry = False --> Nil) {
    my $current = $!installer.installed-version($name);
    die "$name 尚未安装" unless $current.defined;

    # 找到能提供该模块的所有版本，取最高
    my @versions;
    for self!dist-names-for-module($name) -> $dn {
        for @!repos -> $repo {
            @versions.append(|$repo.available-versions($dn));
        }
    }
    @versions = @versions.unique;

    my $latest = RakuPM::Version.new.pick-best('', @versions);
    die "无法解析 $name 的可用版本" unless $latest;

    if $latest eq $current {
        say "$name 已是最新版本 $current";
        return;
    }

    my $cmp = RakuPM::Version.from-string($latest).cmp(RakuPM::Version.from-string($current));
    if $cmp == Less {
        say "$name 当前 $current 高于仓库最高版本 $latest，无需升级";
        return;
    }

    say "升级 $name: {$current} -> {$latest}";
    self.install($name, :version($latest), :$dry);
}

# ============ 查询 ============

# 展示 store 中缓存了哪些包
method show-store(--> Nil) {
    my @names = $!store.all-names;
    if @names.elems == 0 {
        say "存储为空（{$!store-root}）";
        return;
    }
    say "本地存储 {$!store-root}：";
    for @names -> $name {
        my @vs = $!store.cached-versions($name);
        my $active = $!installer.installed-version($name);
        for @vs.sort -> $v {
            my $mark = ($active.defined && $active eq $v) ?? '*' !! ' ';
            my $ok = $!store.verify($name, $v) ?? '' !! '  [校验失败]';
            say "  {$mark} {$name} {$v}{$ok}";
        }
    }
    say "（* 表示当前激活版本）";
}

method list-installed(--> Nil) {
    my @list = $!installer.list-installed;
    if @list.elems == 0 {
        say "尚未安装任何包。";
        return;
    }
    say "已安装：";
    for @list -> $r {
        say "  · {$r<name>} {$r<version>}" ~
            (($r<digest> // '') ?? "  digest={$r<digest>.substr(0,8)}" !! '');
    }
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

method uninstall(Str $name --> Nil) {
    $!installer.uninstall($name);
    $!lock.remove($name);
    say "已卸载 $name";
}

# ============ 内部 ============

method !resolve(Str $module, Str $constraint --> List) {
    my $resolver = RakuPM::Resolver.new(:repos(@!repos));
    $resolver.resolve($module, $constraint);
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

# 找到能提供某模块名的发行版名字
method !dist-names-for-module(Str $module --> List) {
    my @out;
    for @!repos -> $repo {
        @out.append(|$repo.find-providers($module));
    }
    @out.unique.List
}
