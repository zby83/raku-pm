use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;

# `raku-pm version` 子命令：版本号单一来源是 META6.json。
# 开发模式（脚本旁两级有 META6.json）与 zef 安装模式（脚本在 site/bin，
# 从仓库链上已装的 RakuPM 元数据读）都要能报出 semver 版本号。

my $bin = $*PROGRAM.parent(2).add('bin').add('raku-pm.raku');
ok $bin.e, 'bin/raku-pm.raku 存在';

my $proc = run('raku', $bin.absolute.Str, 'version', :out, :err);
is $proc.exitcode, 0, 'version 命令退出码 0';

my $out = $proc.out.slurp(:close);
like $out, /'raku-pm v' \d+ '.' \d+ '.' \d+/, "报出版本号：{$out.lines[0]}";
like $out, /'raku' \s+ \S+/, '附带 raku 版本（排查环境问题用）';

done-testing;
