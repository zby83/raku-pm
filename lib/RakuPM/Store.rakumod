# RakuPM::Store — 包的本地存储（"下载下来存哪"的答案）
#
# 目录布局（仿 cargo 的 registry/cache，并借鉴 nix 的内容寻址做校验）：
#
#   ~/.raku-pm/store/
#     └── <发行版名>/
#           └── <版本>/
#                 ├── META.json     原始元数据
#                 ├── lib/          源码
#                 └── .sha1         内容指纹，用于完整性校验
#
# 关键设计：多版本共存。store 里可以同时有 JSON/1.0.0 和 JSON/2.0.0，
# 安装时决定"激活"哪个版本到 lib/。这就是版本管理的物理基础。

use RakuPM::Distribution;
use JSON::Fast;
use Digest::MD5;

unit class RakuPM::Store;

has IO::Path $.root is required;

# 把发行版名转成安全的目录段。
# Windows 上 `:` 是保留字符，所以 `File::Temp` 必须用 `File-Temp` 这种形式。
# 反向还原靠每个目录里的 META.json（那里仍存真名）。
method !safe-name(Str $name --> Str) {
    $name.subst('::', '-', :g)
}

# 某个发行版某版本在 store 中的目录
method path-for(Str $name, Str $version --> IO::Path) {
    $!root.add(self!safe-name($name)).add($version)
}

# 该版本是否已在 store 中
method has(Str $name, Str $version --> Bool) {
    self.path-for($name, $version).add('META.json').e
}

# store 中某个发行版的所有已缓存版本（读 META.json 拿到真名匹配）
method cached-versions(Str $name --> List) {
    my $dir = $!root.add(self!safe-name($name));
    return () unless $dir.d;
    my @vs;
    for $dir.dir.grep(*.d) -> $sub {
        my $meta = $sub.add('META.json');
        next unless $meta.e;
        my $dist = RakuPM::Distribution.from-meta-file($meta);
        @vs.push($dist.version) if $dist.name eq $name;
    }
    @vs.List
}

# store 中所有发行版（读 META.json 取真名，去重）
method all-names(--> List) {
    return () unless $!root.d;
    my %seen;
    for $!root.dir.grep(*.d) -> $sub {
        for $sub.dir.grep(*.d) -> $ver-dir {
            my $meta = $ver-dir.add('META.json');
            next unless $meta.e;
            my $dist = RakuPM::Distribution.from-meta-file($meta);
            %seen{$dist.name}++;
        }
    }
    %seen.keys.List
}

# 物化：把一个源码目录收进 store（相当于"下载并解包"后的落盘）
# 返回内容指纹
method put(RakuPM::Distribution $dist, IO::Path $source --> Str) {
    my $dest = self.path-for($dist.name, $dist.version);
    $dest.mkdir;

    # 写入标准 META.json（规范化，保证之后能独立读取）
    $dest.add('META.json').spurt($dist.to-meta-json);

    # 复制 lib/
    my $src-lib = $source.add('lib');
    die "发行版 {$dist.name} 缺少 lib/ 目录" unless $src-lib.d;
    my $dest-lib = $dest.add('lib');
    $dest-lib.mkdir;
    self!copy-tree($src-lib, $dest-lib);

    # 计算并写入内容指纹
    my $digest = self!fingerprint($dest);
    $dest.add('.digest').spurt($digest);
    $digest
}

# 从 store 读出一个 Distribution
method get(Str $name, Str $version --> RakuPM::Distribution) {
    die "store 中没有 $name $version" unless self.has($name, $version);
    RakuPM::Distribution.from-meta-file(self.path-for($name, $version).add('META.json'))
}

# 校验某个已缓存包的内容是否被篡改
method verify(Str $name, Str $version --> Bool) {
    my $dir = self.path-for($name, $version);
    my $digest-file = $dir.add('.digest');
    return False unless $digest-file.e;
    self!fingerprint($dir) eq $digest-file.slurp.trim
}

# 读取已记录的内容指纹
method digest-of(Str $name, Str $version --> Str) {
    my $f = self.path-for($name, $version).add('.digest');
    $f.e ?? $f.slurp.trim !! ''
}

# 从 store 移除某个版本（清理缓存）
method remove(Str $name, Str $version --> Nil) {
    my $dir = self.path-for($name, $version);
    self!rm-tree($dir) if $dir.d;
    # 该发行版已无任何版本时，清掉空目录
    my $parent = $!root.add(self!safe-name($name));
    $parent.rmdir if $parent.d && !$parent.dir.elems;
}

# 内容指纹：对 META.json + 所有 lib 下文件做 MD5
# 借鉴 nix 的「内容寻址」思想：内容变了指纹就变，可用于防篡改与缓存失效
method !fingerprint(IO::Path $dir --> Str) {
    my @files = self!collect-files($dir).map({ .relative($dir).Str }).sort;
    my @parts;
    for @files -> $rel {
        @parts.push($rel);
        @parts.push(md5-hex($dir.add($rel).slurp(:bin)));
    }
    md5-hex(@parts.join("\0").encode('utf-8'))
}

# 递归收集所有文件（跳过 .digest 自身，避免自指）
method !collect-files(IO::Path $dir --> List) {
    my @out;
    for $dir.dir -> $entry {
        next if $entry.basename eq '.digest';
        $entry.d ?? @out.append(self!collect-files($entry)) !! @out.push($entry);
    }
    @out.List
}

# Buf/Blob -> hex 字符串
sub md5-hex($data --> Str) {
    md5($data).list.map({ .fmt('%02x') }).join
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
