# RakuPM::Repository — 仓库抽象
#
# 仿 zef 的「可插拔后端」思想：把「从哪里找包」抽象成一个角色 (role)。
# 任何实现了这个角色的类，都能作为包源被 Client 使用。
# 这就是 zef 里 Zef::Repository::Ecosystems / LocalCache 的简化版。

use RakuPM::Distribution;

unit role RakuPM::Repository;

# 核心接口：给定模块名，返回「能提供这个模块」的所有发行版（名字列表）
method find-providers(Str $module --> List) { ... }

# 列出这个仓库里的全部发行版名字
method all-distributions(--> List) { ... }

# 获取某个发行版的所有可用版本（字符串列表）
method available-versions(Str $name --> List) { ... }

# 把一个发行版「物化」成 Distribution 对象（可能需要下载/解包）
method fetch-distribution(Str $name, Str $version --> RakuPM::Distribution) { ... }

# 某版本源码所在的本地目录（仅本地仓库可真正提供；远程仓库返回未定义）
method source-dir-for(Str $name, Str $version --> IO::Path) { ... }

# 仓库的唯一标识，用于日志
method id(--> Str) { ... }
