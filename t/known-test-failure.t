# 回归测试：Windows 平台「已知上游测试失败」识别（Log::Async 12-context）
#
# raku-pm 在 Windows 上会把这个已知上游 bug 自动软通过（见 Tester.!run-tests），
# 不让它阻断安装。这里验证识别函数本身够窄、不会误伤：
#   · 只认具体「包名 + 测试文件 + 失败特征 + Windows」
#   · 非 Windows 平台恒为 False（识别函数内部已按 $*DISTRO.is-win 门控）
#   · 通用失败（语法错误等）永不被识别

use RakuPM::Client::Tester;
use Test;

# 构造 Log::Async 0.0.17 在 Windows 上 t/12-context.rakutest 的典型失败输出
my $la-output = q:to/OUT/;
# expected: $["file t\12-context.rakutest, line 18, message yàsu"]
#      got: $["file C:\Users\Admin\.raku-pm\cache\dist\zef\Log-Async\0.0.17\Log-Async-0.0.17\lib\Log\Async.rakumod (Log::Async), line 81, message yàsu"]
OUT

# 在 Windows 上识别为已知失败；其它平台恒 False（sub 内部已 gate）
is is-known-windows-test-failure('Log::Async', '12-context.rakutest', $la-output),
   $*DISTRO.is-win,
   'Log::Async 12-context 的 Windows 失败特征被正确识别（仅 Windows）';

# 不匹配的测试文件 → 永远 False
is is-known-windows-test-failure('Log::Async', '99-meta.rakutest', $la-output),
   False,
   '非 12-context 测试文件不识别';

# 不匹配的包名 → 永远 False
is is-known-windows-test-failure('Foo::Bar', '12-context.rakutest', $la-output),
   False,
   '非 Log::Async 包不识别';

# 通用失败（语法错误）→ 永远 False（不会被静默掩盖）
is is-known-windows-test-failure('Log::Async', '12-context.rakutest',
   "===SORRY=== Error while compiling: syntax error"),
   False,
   '通用语法错误不识别为已知失败';

done-testing;
