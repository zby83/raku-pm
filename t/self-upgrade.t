use Test;
use RakuPM::Client;

# 临时 target：模拟「已装 RakuPM 0.25.0，安装时对应提交 abc1234」
my $tmp = $*TMPDIR.add('rakupm-self-upgrade-' ~ $*PID);
$tmp.mkdir;
$tmp.add('installed.json').spurt: q:to/JSON/;
    [
      {
        "name": "RakuPM",
        "version": "0.25.0",
        "versions": ["0.25.0"],
        "auth": "gitee:skyter10086",
        "git-shas": { "0.25.0": "abc1234" }
      }
    ]
    JSON

my $client = RakuPM::Client.new(:target($tmp), :repos([]));

# 未安装过包的空 target（用来测「本地没装过 → 必装」）
my $tmp2 = $*TMPDIR.add('rakupm-self-upgrade-empty-' ~ $*PID);
$tmp2.mkdir;
my $client2 = RakuPM::Client.new(:target($tmp2), :repos([]));

plan 6;

# 1) 远端版本更新 → 升级
ok $client.upgrade-needed('RakuPM', '0.26.0', 'def5678'),
   '远端版本更新（0.25.0 → 0.26.0）→ 需要升级';

# 2) 版本相同 + 提交号相同 → 跳过（这正是「已是最新还要重装」的修复点）
nok $client.upgrade-needed('RakuPM', '0.25.0', 'abc1234'),
   '版本相同且提交号一致 → 跳过（已是最新，不重复下载安装）';

# 3) 版本相同 + 提交号不同（上游被强推 / 改写历史）→ 升级
ok $client.upgrade-needed('RakuPM', '0.25.0', 'zzz9999'),
   '版本相同但提交号不同（强推）→ 需要重装';

# 4) 显式 --force → 即便最新也升级
ok $client.upgrade-needed('RakuPM', '0.25.0', 'abc1234', :force),
   '显式 --force → 强制升级';

# 5) 本地比远端还新 → 跳过（避免降级）
nok $client.upgrade-needed('RakuPM', '0.24.0', 'old0000'),
   '本地版本比远端新 → 跳过（避免降级）';

# 6) 本地没装过 → 升级
ok $client2.upgrade-needed('RakuPM', '0.25.0', 'abc1234'),
   '本地从未安装过 → 需要升级';

done-testing;
