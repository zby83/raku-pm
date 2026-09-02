# RakuPM::Installer — 把 store 里的包「激活」到目标目录
#
# 职责变化：早期版本直接从源码目录复制；现在改为「从 Store 安装」。
# 这样卸载后重装不需要再访问原始仓库，且同一份 store 内容可反复部署。
#
# 「安装」= 把 store/<name>/<version>/lib 复制进 target/lib。
# target/lib 是模块搜索路径，同一模块只保留一个激活版本（多版本共存由 store 保证）。

use RakuPM::Distribution;
use RakuPM::Store;
use JSON::Fast;

unit class RakuPM::Installer;

has IO::Path $.target is required;       # 安装根目录，如 ~/.raku-pm
has RakuPM::Store $.store is required;   # 包存储

# 从 store 激活某个包到 target
method install(RakuPM::Distribution $dist --> Nil) {
    # 校验 store 中确有该版本且内容完整
    die "store 中没有 {$dist.name} {$dist.version}" unless $!store.has($dist.name, $dist.version);
    unless $!store.verify($dist.name, $dist.version) {
        die "完整性校验失败：{$dist.name} {$dist.version} 内容已被修改";
    }

    my $target-lib = $!target.add('lib');
    $target-lib.mkdir;

    # 若此前装过别的版本，先移除其提供的模块文件（避免新旧混杂）
    self!deactivate($dist.name);

    # 复制本版本的 lib 内容
    my $src-lib = $!store.path-for($dist.name, $dist.version).add('lib');
    for $src-lib.dir -> $entry {
        my $dest = $target-lib.add($entry.basename);
        $entry.d ?? self!copy-tree($entry, $dest) !! $entry.copy($dest);
    }

    self!record($dist);
}

# 卸载：从记录中移除，并清理它提供的模块文件
method uninstall(Str $name --> Nil) {
    my $installed = $!target.add('installed.json');
    return unless $installed.e;
    my $record = from-json($installed.slurp).first({ $_<name> eq $name });
    self!deactivate($name);
    my @remaining = from-json($installed.slurp).grep({ $_<name> ne $name });
    $installed.spurt(to-json(@remaining, :sorted-keys));
}

# 列出已安装（每包一条，含版本与指纹）
method list-installed(--> List) {
    my $installed = $!target.add('installed.json');
    return () unless $installed.e;
    from-json($installed.slurp).List
}

# 查某个包当前激活的版本
method installed-version(Str $name --> Str) {
    my $r = self.list-installed.first({ $_<name> eq $name });
    $r.defined ?? $r<version> !! Str
}

# ============ 内部实现 ============

# 记录安装信息。关键修复：同名包只保留一条（早期版本会 push 出重复条目）
method !record(RakuPM::Distribution $dist --> Nil) {
    my $installed = $!target.add('installed.json');
    my @list = $installed.e ?? from-json($installed.slurp) !! ();

    my $entry = %(
        name         => $dist.name,
        version      => $dist.version,
        auth         => $dist.auth,
        provides     => $dist.provides.List,
        digest       => $!store.digest-of($dist.name, $dist.version),
        installed-at => DateTime.now.Str,
    );

    # 已存在则替换，否则追加
    my $idx = @list.first({ $_<name> eq $dist.name }, :k);
    $idx.defined ?? (@list[$idx] = $entry) !! @list.push($entry);

    $installed.spurt(to-json(@list, :sorted-keys));
}

# 停用某个包：把它「提供」的模块文件从 target/lib 中移除
method !deactivate(Str $name --> Nil) {
    my $installed = $!target.add('installed.json');
    return unless $installed.e;
    my $record = from-json($installed.slurp).first({ $_<name> eq $name });
    return unless $record.defined;

    my $target-lib = $!target.add('lib');
    for @($record<provides> // []) -> $mod {
        # 模块名 Foo::Bar -> lib/Foo/Bar.rakumod 或 lib/Foo/Bar/ 目录
        my @parts = $mod.split('::');
        my $base  = $target-lib.add(@parts[0..*-2].join('/')).add(@parts[*-1]);
        for ($base ~ '.rakumod', $base ~ '.pm6', $base ~ '.rakudoc', $base) -> $p {
            my $io = $p.IO;
            $io.d ?? self!rm-tree($io) !! $io.unlink if $io.e;
        }
        # 清理留下的空目录（如 lib/HTTP/）
        self!prune-empty-dirs($target-lib.add(@parts[0..*-2].join('/'))) if @parts.elems > 1;
    }
}

# 递归复制目录树
method !copy-tree(IO::Path $src, IO::Path $dest --> Nil) {
    $dest.mkdir;
    for $src.dir -> $entry {
        my $d = $dest.add($entry.basename);
        $entry.d ?? self!copy-tree($entry, $d) !! $entry.copy($d);
    }
}

# 递归删除目录树
method !rm-tree(IO::Path $dir --> Nil) {
    for $dir.dir -> $entry {
        $entry.d ?? self!rm-tree($entry) !! $entry.unlink;
    }
    $dir.rmdir;
}

# 删除空的中间目录（自底向上）
method !prune-empty-dirs(IO::Path $dir --> Nil) {
    return unless $dir.d && $dir.absolute.contains('lib');
    return if $dir.dir.elems > 0;
    $dir.rmdir;
}
