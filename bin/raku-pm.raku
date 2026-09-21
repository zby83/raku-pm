#!/usr/bin/env raku
# raku-pm — 一个教学用 Raku 包管理器
#
# 命令：
#   install <模块> [约束] [--version=X] [--locked] [--no-test] [--no-build] [--no-test-deps] [--no-native-check] [--dry]
#                                                               安装模块及依赖
#   install <git-url> [--locked] [--no-test] [--no-build] [--no-test-deps] [--dry]  从 git 仓库安装（含依赖）
#   version                                                      显示版本号
#   version <模块>                                        查该模块已装/激活版本
#   native <本地库>…                                             检查系统本地库是否可用
#   upgrade [--dry]                                       升级所有已装包（不加名 = 全部）
#   upgrade <模块名> [--version=X] [--only] [--dry]         升级/降级；不给 --version 就取最新
#   uninstall <模块名> [--version=X] [--keep-store]         卸载；不给 --version 就卸所有版本
#                                                         （默认连 store 源码快照一起清，不用再 clean；
#                                                          --keep-store 才保留快照供秒级离线重装；
#                                                          还有包依赖它时会拒绝；--recursive 一并卸、--force 强卸）
#   rdepends <包或模块名>                                  反查谁依赖了它
#   depends <模块>                                         显示完整依赖树（rdepends 的反面）
#   test [路径]                                            只跑测试、不安装
#   build [路径]                                           只跑构建、不安装
#   look <模块> [--shell]                                  取源码进目录看
#   autoremove                                            回收不再被依赖的包
#   self-upgrade [--from=<git-url>] [--from-dir=<目录>] [--dry]
#                                                          升级 raku-pm 自身（默认 gitee 上游；
#                                                          两阶段自举：取到源码后由新版代码执行安装）
#   self-remove [--dry]                                   卸载 raku-pm 自身（含快照与 wrapper）
#
#   卸载 raku-pm 时注意：如果 zef 也曾装过，那份不在我们管理范围内，
#   卸完 `raku-pm` 命令可能仍然存在（会跑 zef 装的那份）。
#
#   降级的坑：Raku 的 `use Foo`（不带版本约束）永远加载**最高**版本，
#   所以装一个更旧的版本默认不会让 use 切过去，只会多一份并存。
#   要让旧版真的生效，加 --only（先卸掉更高的版本），
#   或在代码里写 use Foo:ver<旧版>。
#   list                                                         仓库可安装的包
#   installed [模块名]                                           已安装（多版本全列出，可只看一个）
#   env                                                          打印 RAKULIB 该怎么设（含 wrapper 体检）
#   which [模块名]                                               查这个包实际从哪个仓库加载 / 跨仓库冲突总览
#   store [模块名]                                                查看本地存储（可只看一个，附完整路径）
#   lock                                                         查看锁文件
#   verify [--content] [--fix]                                    校验：内容完整性 + 安装一致性
#   generations                                                  列出安装世代（原子安装留下的可回滚快照）
#   rollback [世代号]                                             退回上一世代（不给 = 上一个，给 = 指定那个）
#   outdated                                                      列出可升级的已装包（只读）
#   doctor                                                        一次性体检（RAKULIB / PATH / 残留暂存 / 一致性 / 版本）
#   completions <bash|zsh|fish|pwsh>                              生成 shell 补全脚本
#
# 目录布局：
#   $RAKUPM_TARGET/
#     ├── store/<name>/<version>/    包存储（多版本共存）
#     ├── site/                      ★ 模块搜索路径：CompUnit::Repository::Installation
#     │                                多版本并存，use Foo:ver<1.2.3> 由 Rakudo 自己解析
#     ├── git-cache/                 git 安装的 clone 缓存
#     ├── log/<name>/<version>/      测试输出日志（每个测试文件一份，重装覆盖）
#     ├── installed.json             已安装清单
#     └── raku-pm.lock               锁文件（注：CLI 默认把锁写在当前工作目录，见下方「锁文件」段；
#                                    仅当直接以 target 为锁位置、且不经过 CLI 时落在这里）
#
# 注意：包装在 site/ 里，要让 raku 找得到必须设
#   RAKULIB="inst#$RAKUPM_TARGET/site"      ← 用 `raku-pm env` 生成
# `inst#` 前缀不能省，少了它 Rakudo 会把 site/ 当普通目录，版本元数据就读不出来了。
#
# 设计上仿 zef 的分层架构：
#   bin/raku-pm (CLI) → RakuPM::Client (编排) → Resolver + Store + Installer + Lock

use lib $*PROGRAM.parent.parent.add('lib').Str;
# RakuPM::Client 特意不在顶部 use —— 它会拖起整条模块图（Resolver / Store /
# Installer / Builder / Lock / …），冷编译要好几秒。`raku-pm version` / help
# 根本用不到它，却在每次调用都付这笔钱 —— 这正是 version 卡顿（每次升级后
# 新 store 快照目录的首跑都要冷编译）的主因。改为在 MAIN 里确定需要时 require
# （见 $client 构造点）；version / help 在那之前就 exit，一个模块都不编。
use RakuPM::NativeLib;
use RakuPM::Platform;  # --os 的取值校验（零依赖，冷启动无负担）
use RakuPM::Spec;      # 规格串解析（Foo:ver<1.2.3> / Foo@1.2.3）—— 零依赖，冷启动无负担
use RakuPM::Prefix;    # 前缀解析（--target / RAKUPM_TARGET / 默认）—— 零依赖，同上
use RakuPM::Net;       # 离线开关（--offline / RAKUPM_OFFLINE）—— 零依赖，同上
use RakuPM::CliCheck;   # H11 冷启动自检（RAKULIB 遮蔽）—— 零依赖，同上
use RakuPM::UI;         # 终端展示层（色彩 / 表格）—— 零依赖，冷启动无负担
use JSON::Fast;

# raku-pm 自己的版本号。单一事实来源是 META6.json：
#   · 开发模式：META6.json 就在脚本旁边两级（repo 根）；
#   · zef 安装模式：脚本在 site/bin，旁边没有 META6.json，
#     改从仓库链上已装的 RakuPM 发行版元数据里读（site/home/vendor 都在链上）。
sub raku-pm-version(--> Str) {
    my $meta = $*PROGRAM.parent(2).add('META6.json');
    if $meta.e {
        my $m = try from-json($meta.slurp);
        return $m<version>.Str if $m ~~ Associative && $m<version>;
    }
    for $*REPO.repo-chain -> $repo {
        next unless $repo.defined && $repo ~~ CompUnit::Repository::Installation;
        for $repo.installed -> $d {
            # 必须先 // '' 再比较：`eq` 是【字符串】比较，会对左操作数调 .Str；
            # 某些已装发行版的 meta 里没有 name 字段，遍历到它就喷
            # "Use of Nil in string context"（Linux 上实测，每次 `raku-pm version`
            # 都多一行警告）。用 // '' 兜住 undefined，语义不变、输出干净。
            next unless (($d.meta<name> // '') eq 'RakuPM');
            return ($d.meta<version> // $d.meta<ver> // 'unknown');
        }
    }
    'unknown'
}

# raku-pm 当前这份是否来自某个 git 仓库？返回仓库根目录（绝对路径），否则 ''。
# 开发者自装/自跑 raku-pm 时 self-upgrade 会走这条路径（git pull + 本地重装），
# 而不依赖是否已把 RakuPM 发布到生态仓库。
sub raku-pm-git-root(--> Str) {
    my $p = $*PROGRAM.parent;
    for ^12 {
        return $p.absolute if $p.add('.git').d || $p.add('.git').e;
        my $up = $p.parent;
        last if $up eq $p;
        $p = $up;
    }
    ''
}

# 判断一个 install 参数是「本地路径」还是「模块名」。
# 模块名永远不会以 . / ~ 开头、也不会是已存在的目录，所以这几条判据是安全的。
# Windows 的 C:\... 靠最后的 .IO.d 兜住（try 包一下，防模块名里的 :: 惹事）。
sub looks-like-path(Str $s --> Bool) {
    return True if $s.starts-with('.') || $s.starts-with('/') || $s.starts-with('~');
    return True if try { $s.IO.d };
    False
}

# 命令 → 命名选项白名单（唯一事实来源）。allowed-flags 与 completions 都读它，
# 新增命令/选项时只改这里一处，补全脚本与旗标校验自动同步。
# `target` / `no-lock` / `promote-bin` / `offline` 是所有命令的公共项（见 allowed-flags）。
my %CMD_FLAGS =
    # 安装三入口共用同一组（git / 本地目录没有 --version，但多给一个不报错）
    'install'      => < locked dry no-test no-build no-test-deps no-native-check
                        force allow-test-failure test-jobs test-timeout version
                        lock-file pin >,
        'upgrade'      => < dry version only >,
        'fetch'        => < to version >,
        'repos'        => < name >,
        'update'       => (),   # 顶层别名：刷新仓库索引（= repos update；无参刷新全部）
        'uninstall'    => < version force recursive keep-store >,
        'reinstall'    => < version force recursive dry no-test no-build
                            no-test-deps no-native-check allow-test-failure
                            test-jobs test-timeout pin >,
        'autoremove'   => < dry >,
        'self-upgrade' => < from from-dir dry force no-test lock-file >,
        'self-remove'  => < dry >,
        'clean'        => < all yes force older-than name >,
        'gc'           => < all yes force older-than name >,
        'flush'        => < yes force >,
        'native'       => < os distro installed paths >,
        'store'        => < verify >,
        'verify'       => < content fix >,
        'rollback'     => (),
        'version'      => (),
        'search'       => (),
        'rdepends'     => (),
        'rdeps'        => (),
        'depends'      => (),
        'info'         => (),
        'browse'       => (),
        'locate'       => (),
        'smoke'        => < allow-test-failure test-jobs test-timeout >,
        'list'         => (),
        'installed'    => (),
        'env'          => (),
        'shell'        => < shell >,
        'which'        => (),
        'lock'         => (),
        'generations'  => (),
        'gens'         => (),
        'outdated'     => (),
        'doctor'       => (),
        'completions'  => < shell >,
        'help'         => (),
        # 本地发行版的单阶段执行（只读：不装、不改账本、不写锁）
        'test'         => < allow-test-failure test-jobs test-timeout >,
        'build'        => (),
        # 取源码进目录
        'look'         => < version shell >,
        # 作者侧（面向一个发行版目录）
        'refresh'      => < dry >,
        'new'          => < into auth version with-readme bin force dry >,
        'check'        => < remote >,
        'dist'         => < to no-build dry >,
        'bump'         => < to major minor date dry >,
        'publish'      => < to from no-build force dry remote quiet >,
        'login'        => < api-key username password quiet >,
        'logout'       => (),
    ;

# 命令简写别名 → 规范命令名（唯一事实来源）。
# 设计意图：长命令（install / uninstall / upgrade …）在交互里敲着累，
# 给一套短别名（仿 git/shell 习惯：i / un / up / ls / rm / doc …）。
# 别名只在此表登记一处，派发时一次性归一化成规范名（见 MAIN 的 `$cmd = %CMD_ALIASES{$cmd} // $cmd`），
# 之后 help / version / allowed-flags / given 派发全部只看规范名 —— 别名不会让任何分支重复。
# 注意：别名不得与规范命令名或彼此冲突（如 rm 专指 uninstall，不与任何命令前缀撞车）。
my %CMD_ALIASES =
    'i'    => 'install',
    'un'   => 'uninstall',
    'rm'   => 'uninstall',
    'up'   => 'upgrade',
    'upd'  => 'update',
    'ri'   => 'reinstall',
    'ls'   => 'list',
    'li'   => 'installed',
    'inf'  => 'info',
    'dep'  => 'depends',
    'rdep' => 'rdepends',
    's'    => 'search',
    't'    => 'test',
    'b'    => 'build',
    'f'    => 'fetch',
    'doc'  => 'doctor',
    'out'  => 'outdated',
    'gen'  => 'generations',
    'rb'   => 'rollback',
    'ar'   => 'autoremove',
    'nat'  => 'native',
    'vfy'  => 'verify',
    'st'   => 'store',
    'w'    => 'which',
    'e'    => 'env',
    'sh'   => 'shell',
    'loc'  => 'locate',
    'br'   => 'browse',
    'su'   => 'self-upgrade',
    'sr'   => 'self-remove',
    'repo' => 'repos',
    'lk'   => 'lock',
    'sm'   => 'smoke',
    ;

# 每个命令允许的命名选项。选项是「开放式」接收的（任何 --key 都进 %opts），
# 所以必须有一份白名单来挡拼错的旗标 —— 见 MAIN 里的校验。
# `target` / `no-lock` / `promote-bin` 是所有命令的公共项；`offline` 也是公共项
# （它只改变「允不允许出网」，不改变命令语义，见下方 @base）。
sub allowed-flags(Str $cmd --> SetHash) {
    # `offline` 是所有命令的公共项：它只改变「允不允许出网」，不改变命令语义。
    # 放在 base 而不是逐命令登记，是因为「哪些命令会联网」是随时会变的事实，
    # 而漏登记一个的后果是「--offline 被当成拼错的旗标直接报错」—— 很吵但安全；
    # 反过来说，不允许某些命令离线也没有任何意义（离线只会让它更保守）。
    my @base = < target no-lock promote-bin no-promote-bin offline no-color >;
    my %per = %CMD_FLAGS;
    my %out;
    %out{$_} = True for @base;
    %out{$_} = True for (%per{$cmd} // ()).list;
    %out.SetHash
}

# 生成某 shell 的补全脚本（到 stdout，用户 source 即可）。
# 命令清单与旗标全部取自 %CMD_FLAGS（allowed-flags 的唯一事实来源），
# 新增命令/选项后无需改这里 —— 补全自动跟上。支持 bash / zsh / fish / pwsh。
sub completion-script(Str $shell --> Str) {
    # 公共旗标（每个命令都认）
    my @common = < target no-lock promote-bin no-promote-bin offline no-color >;
    # 补全清单同时列出规范命令名与简写别名（别名表是唯一事实来源）
    my @cmds   = (|%CMD_FLAGS.keys, |%CMD_ALIASES.keys).unique.sort;
    my &flag-str = -> $c {
        my $real = %CMD_ALIASES{$c} // $c;
        my @f = (|@common, |(%CMD_FLAGS{$real} // ()).list).unique;
        @f ?? (@f.map({ "--$_" }).join(' ')) !! ''
    };

    given $shell.lc {
        when 'fish' {
            my @lines;
            @lines.push: '# raku-pm fish 补全（自动生成，命令/旗标取自 %CMD_FLAGS）';
            @lines.push: "complete -c raku-pm -n '__fish_use_subcommand' -a '"
                       ~ @cmds.join(' ') ~ "'";
            for @cmds -> $c {
                my $f = flag-str($c);
                next unless $f.chars;
                @lines.push: "complete -c raku-pm -n '__fish_seen_subcommand_from $c' "
                           ~ "-a '$f'";
            }
            return @lines.join("\n") ~ "\n";
        }
        when 'pwsh' | 'powershell' {
            my $cmds-str = @cmds.map({ "'$_'" }).join(', ');
            my @switch;
            # 每条命令的补全行模板（q:to 不插值：PowerShell 的 $ / { } / [ ] 全字面）
            my $cmd-tmpl = q:to/CMD/;
        '__C__' { @(__F__) | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object { [System.Management.Automation.CompletionResult]::new($_) } }
CMD
            for @cmds -> $c {
                my $f = flag-str($c);
                next unless $f.chars;
                my $fq-str = $f.words.map({ "'$_'" }).join(', ');
                @switch.push: $cmd-tmpl.subst('__C__', $c).subst('__F__', $fq-str);
            }
            # q:to 不插值：PowerShell 脚本里的 $ / { } 全是字面量，避免被 Raku 当插值块
            my $script = q:to/PWSH/;
# raku-pm PowerShell 补全（自动生成，命令/旗标取自 %CMD_FLAGS）
Register-ArgumentCompleter -CommandName raku-pm -ScriptBlock {
    param($wordToComplete, $commandAst, $cursorPosition)
    $cmds = @(__CMDS__)
    $cmd = ($commandAst.CommandElements | Select-Object -Skip 1 | Select-Object -First 1).Extent.Text
    if (-not $cmd) {
        $cmds | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object { [System.Management.Automation.CompletionResult]::new($_) }
        return
    }
    switch ($cmd) {
__SWITCH__
    }
}
PWSH
            $script .= subst('__CMDS__', $cmds-str);
            $script .= subst('__SWITCH__', @switch.join("\n"));
            return $script;
        }
        default {  # bash / zsh（zsh 走 bashcompinit）
            my @lines;
            @lines.push: '# raku-pm bash/zsh 补全（自动生成，命令/旗标取自 %CMD_FLAGS）';
            @lines.push: '_raku_pm() {';
            @lines.push: '    local cur="${COMP_WORDS[COMP_CWORD]}"';
            @lines.push: '    local cmd="${COMP_WORDS[1]}"';
            @lines.push: '    local cmds="' ~ @cmds.join(' ') ~ '"';
            @lines.push: '    COMPREPLY=()';
            @lines.push: '    if [ "$COMP_CWORD" -eq 1 ]; then';
            @lines.push: '        COMPREPLY=( $(compgen -W "$cmds" -- "$cur") )';
            @lines.push: '        return';
            @lines.push: '    fi';
            @lines.push: '    case "$cmd" in';
            for @cmds -> $c {
                my $f = flag-str($c);   # 已含公共旗标（见 flag-str）
                @lines.push: "        $c) COMPREPLY=( \$(compgen -W \"$f\" -- \"\$cur\") ) ;;" if $f.chars;
            }
            @lines.push: '    esac';
            @lines.push: '}';
            if $shell.lc eq 'zsh' {
                @lines.push: 'autoload -U bashcompinit && bashcompinit';
                @lines.push: 'complete -F _raku_pm raku-pm';
            }
            else {
                @lines.push: 'complete -F _raku_pm raku-pm';
            }
            return @lines.join("\n") ~ "\n";
        }
    }
}

sub help-text() {
    q:to/HELP/;
用法：raku-pm <命令> [参数]

命令：
  version                                              显示 raku-pm 版本号
  version <模块>                                       查该模块已装版本与激活版本（可带：version 'Foo:ver<1.0>'）
  install <模块> [约束] [--version=X] [--pin=Mod@ver] [--locked] [--no-test] [--no-build] [--no-test-deps] [--no-native-check] [--dry] [--allow-test-failure] [--test-jobs=N] [--test-timeout=N] [--lock-file=路径]
                                                        安装模块及依赖（锁默认写到当前目录 raku-pm.lock，可提交）
  install <git-url> [--locked] [--no-test] [--no-build] [--no-test-deps] [--dry] [--allow-test-failure]   从 git 仓库安装（含依赖）
  install <路径>    [--locked] [--no-test] [--no-build] [--no-test-deps] [--dry] [--allow-test-failure]   从本地目录安装，如 install .
  native <本地库>…                                      检查系统本地库是否可用
  native --installed                                    扫描已装发行版声明的本地库
  fetch <模块> [--version=X] [--to=<目录>]                取源码到指定目录（不安装），用来搭本地仓库
  look <模块> [--version=X] [--shell]                     取源码并给出目录路径（--shell 才进交互 shell）
  depends <模块>                                          显示完整依赖树（已装 / 待装 / 找不到一眼看清）
  test [路径] [--allow-test-failure] [--test-jobs=N] [--test-timeout=N]
                                                        只跑测试、不安装（默认路径 = 当前目录）
  build [路径]                                            只跑构建、不安装（默认路径 = 当前目录）
  search  <关键词>                                      搜索发行版（仓库索引 + 本地已装的包）
                                                        关键词可带版本：search 'Foo:ver<1.0+>'
  repos                                                 列出已配置的仓库
  repos add <别名|URL|本地目录> [--name=名字]              添加索引或本地目录仓库（给目录=本地仓库）
  repos remove <名字|URL|本地目录>                        移除仓库
  repos update [名字|URL]                                刷新索引缓存（不加名 = 全部）
  upgrade [--dry]                                        升级所有已装包（不加名 = 全部，同 zef/apt）
  upgrade <模块名> [--version=X] [--only] [--dry]          升级/降级到 X（不加 --version = 最新）
  ※ upgrade 取【最新版】、不读锁文件（--locked 才会钉死）；要可复现请用 install --locked
  uninstall <模块名> [--version=X] [--keep-store]         卸载（不给 --version = 卸掉所有版本）
                                                        默认连 store 源码快照一起清，不用再 clean；--keep-store 才保留
                                                        还有包依赖它时会拒绝，--recursive 一并卸、--force 强卸
  reinstall <模块名> [--version=X] [--dry]                重装：卸掉再按完全相同版本装回（没装过=退化为 install）
                                                        --dry 只预览（不卸载）
  update [仓库名字|URL]                                   刷新仓库索引（= repos update；不加名=全部）
  rdepends <包或模块名>                                   反查谁依赖了它（反向依赖）
  info <包或模块名>                                      显示发行版详情（版本/描述/依赖/源码地址，仿 zef info）
  browse <包或模块名>                                    在浏览器打开主页 / 源码（仿 zef browse）
  locate <模块名>                                        定位模块在磁盘上的真实文件位置（仿 zef locate）
  smoke [包或模块名…] [--allow-test-failure] [--test-jobs=N] [--test-timeout=N]
                                                        冒烟测试：取源码并跑测试（不给规格 = 测全部已装，可能很慢）
  autoremove [--dry]                                      回收不再被依赖的包（当初作为依赖装进来的那些）
  self-upgrade [--from=<git-url>] [--from-dir=<目录>] [--dry] [--force] [--no-test]
                                                        升级 raku-pm 自身。源码来源：--from <git-url>（默认 gitee 上游）
                                                        / --from-dir <目录>（直接用本地源码）/ 在 git 仓库里跑则 pull 当前仓库
                                                        --force 强制重装；--no-test 升级时不跑测试
                                                        升级走【两阶段自举】：先把源码取到 git-cache 并判断是否需要升，
                                                        再用【取到的新版代码】执行安装 —— 这样即便新版改了安装链行为，
                                                        也不会出现「旧版装不动新版」的死循环；自举不可用时回退用当前版本装
                                                        默认跳过运行时本地库检查（raku-pm 是纯 Raku、无 native 依赖，且其文档样例会被旧扫描器误报）
  self-remove [--dry]                                     卸载 raku-pm 自身（含 store 快照与 bin wrapper）
  list                                                  列出仓库可安装的包
  installed [模块名]                                     列出已安装（多版本全列；给模块名只看它的版本）
                                                        模块名可带版本/作者：installed 'Foo:ver<1.0>'
  env                                                   打印 RAKULIB/PATH 该怎么设
                                                        （含：敲 raku-pm 实际会跑哪一份 wrapper）
  shell [--shell=bash|fish|pwsh|cmd]                    只打印可 eval 的环境赋值，灌进当前 shell（eval "$(raku-pm shell)"）
  which [模块名]                                        查「这个包到底从哪加载」：给模块名 = 实际命中的仓库
                                                        与版本（多份会全列出）；不给 = 跨仓库冲突总览
                                                        （zef 与 raku-pm 装了同名包时用它定位）
  store [模块名] [--verify]                              查看本地存储（给模块名只看它，附各版本完整路径）
                                                        模块名可带版本：store 'Foo@1.0'
                                                          --verify 才重算内容指纹（默认不校验：很慢）
  lock [--lock-file=路径]                               查看锁文件（默认当前目录的 raku-pm.lock）
  generations                                            列出安装世代（每次成功安装留一个，可回滚）
  rollback [世代号]                                       退回上一世代（不给世代号 = 上一个；给 = 指定那个）
  verify [--content] [--fix]                          校验：内容完整性 + 安装一致性
                                                      （账本 / CUR / store / resources 是否对得上）
  outdated                                              列出可升级的已装包（当前版本 → 生态最新版；只读）
  doctor                                                一次性体检：RAKULIB / PATH 顺序 / 残留暂存 /
                                                      账本↔CUR 一致性 / rakudo 版本，给修复建议
  completions <bash|zsh|fish|pwsh>                     生成对应 shell 的补全脚本（输出到 stdout，source 即可）

命令简写别名（少打字）：i=install  un/rm=uninstall  up=upgrade  upd=update
  ri=reinstall  ls=list  li=installed  inf=info  dep=depends  rdep/rdeps=rdepends
  s=search  t=test  b=build  f=fetch  doc=doctor  out=outdated  gen/gens=generations
  rb=rollback  ar=autoremove  nat=native  vfy=verify  st=store  w=which  e=env
  sh=shell  loc=locate  br=browse  su=self-upgrade  sr=self-remove  repo=repos
  lk=lock  sm=smoke
  clean [--all] [--yes] [--older-than=N] [--name=模块]     回收缓存（默认只试算，--yes 才真删）
  gc                                                    clean 的别名
  flush [--yes]                                         清空当前前缀（含 raku-pm 自己），回到
                                                        可重装状态。默认只试算，--yes 才真删

离线模式（--offline，对所有会联网的命令都生效）：
  --offline                                            等价于环境变量 RAKUPM_OFFLINE=1：本轮不联网，
                                                       只用本地缓存 / 已装内容 / 本地目录仓库。
                                                       索引与 git 缓存有就复用（可能不是最新），
                                                       没有就明确报错 —— 绝不会静默改成联网。
                                                       用途：网络受限环境、CI 要确定性、离线复现。
                                                       看当前状态：raku-pm env

输出样式（--no-color，对所有命令都生效）：
  --no-color                                           关闭彩色与表格，回到纯文本输出。
                                                       非 TTY（管道 / 重定向 / 测试捕获）时本就自动
                                                       降级为纯文本；也可用 NO_COLOR 环境变量（业界惯例）。
                                                       installed / list / info 已用表格 + 色彩展示。

装完之后：包在 <前缀>/site/ 里，要让 raku 找得到必须设 RAKULIB；
<前缀>/bin/ 里是 raku-pm 的自包含 wrapper，加到 PATH 就能直接敲 `raku-pm`：
  raku-pm env                      打印下面这两行（直接复制执行即可）
  export RAKULIB="inst#<前缀>/site"
  export PATH="<前缀>/bin:$PATH"
  # 嫌复制麻烦？直接灌进当前 shell（自动识别 shell 类型，可 eval）：
  raku-pm shell                    # → 打印 export RAKULIB=… / export PATH=…
  eval "$(raku-pm shell)"          # bash / zsh / Git Bash / sh 立刻生效
  raku-pm shell --shell=pwsh | Invoke-Expression   # PowerShell
  raku-pm shell --shell=fish | source              # fish
  # 提示：要把 <前缀>/bin 放到 PATH 最前，在 rakudo site/bin 之前 —— 否则旧版
  # zef 装的 raku-pm wrapper 可能排在前面让你敲到错的版本。
  # 这一条在 Windows 上同样是关键：跨目录是「PATH 顺序」说了算，只有同一个
  # 目录内部才轮到 PATHEXT 比扩展名 —— 所以 bin 排最前就能赢过 zef 目录里的
  # <命令名>.exe，不必去改别人的文件（早先的入口体检改名只是在补救）。
  # 另一条路是完全不写全局 site/bin（--no-promote-bin）：不在前缀外留任何
  # 文件，升级/重装 rakudo 也不会被清掉，代价是自己配一次 PATH。

  `inst#` 前缀不能省 —— 少了它 Rakudo 会把 site/ 当普通目录，
  多版本元数据就读不出来，use Foo:ver<1.2.3> 也就失效了。
  装了多个版本后可以用 `use Foo:ver<1.2.3>` 精确挑版本。

仓库（可配置多个，按优先级从上到下依次查找）：
  repos                     列出已配置的仓库
  repos add <别名|URL>      添加生态索引，别名支持：
                              zef   https://360.zef.pm                     当前版本，约 8k 个发行版
                              rea   …/Raku/REA/main/META.json              生态存档，约 15k，含历史版本
                              cpan  …/Perl6-ecosystems/master/cpan1.json   CPAN 上的 Perl6 模块
                              p6c   …/Perl6-ecosystems/master/p6c1.json    旧生态存档
  repos remove <名字|URL|本地目录>   移除仓库
  repos update [名字|URL]   强制刷新索引缓存（zef update 同款；不加名 = 全部）

本地目录仓库（不需要任何索引文件）：
  一个目录下挂多个「发行版子目录」，每个子目录里放 META6.json + lib/ 即被收录：
    ~/my-dists/
      ├── HTTP-Client/{META6.json, lib/...}
      └── Web-App/{META6.json, lib/...}
  配置它：raku-pm repos add ~/my-dists        （给的是目录 → 自动识别为本地仓库）
  填内容：raku-pm fetch HTTP::Client --to=~/my-dists   或自己把包目录放/软链进去
  之后：  install / search / 依赖解析 都会认这个仓库里的包。
  注意：本地仓库是【源码来源】，不是已安装的包 —— 已装的在 $RAKUPM_TARGET/site/。
  单个正在开发的包不必建仓库，直接 raku-pm install ./my-pkg 即可（会自动装依赖）。

安装位置（前缀）：
  --target=<路径> 指定安装前缀（优先于环境变量 RAKUPM_TARGET，默认 ~/.raku-pm）。
  RAKUPM_TARGET 是等价的环境变量写法。路径里的前导 `~` 会被展开。
  ★ 一个前缀就是一份独立的包环境：--target=<项目>/.raku-env 之后，装进来的
    东西只属于这个前缀，不跟别的项目或系统里的包串味（RAKULIB 指向它、
    <前缀>/bin 放在 PATH 最前即可）。
  ★ 前缀自洽：<前缀>/bin 里的 wrapper 会把前缀显式传给 CLI —— 敲哪个前缀的
    wrapper 就在哪个前缀里干活，跟 venv 的 <venv>/bin/python 同一语义。
    所以「用哪个环境」= 「用哪个 wrapper」/「PATH 里哪个 bin 排在前面」。

  --promote-bin / --no-promote-bin
      装完要不要把 wrapper 也复制进全局 site/bin（<rakudo>/share/perl6/site/bin，
      zef 用的那个目录，在 PATH 上）：
        默认前缀   → 复制（zef 同款：装完命令立即可用，不必改 PATH）
        自定义前缀 → 不复制（免得局部安装污染整机环境、多个前缀互相覆盖）
      想显式覆盖默认就加这两个旗标（互斥）。

锁文件（可提交，0.54.0 起默认落在项目目录）：
  raku-pm 解析依赖后把「精确版本」钉进锁文件 raku-pm.lock（格式仿 Cargo.lock）。
  默认位置 = 当前工作目录，所以它能随项目提交进版本库，实现可复现安装：
    仓库根目录放 raku-pm.lock → git add raku-pm.lock 提交 → 队友 raku-pm install --locked
    装出的版本与你完全一致（--locked 下锁缺失或与解析结果不符会直接报错）。
  --lock-file=<路径> 可改位置（CI 常用）；install / reinstall / self-upgrade / lock 都认。
  锁描述的是「项目的依赖闭包」，与安装位置（--target）无关 —— 即使把包装到
  .raku-env 这种独立前缀，锁仍写在项目根，提交的是锁、不是前缀。
  锁文件默认被 .gitignore 忽略（避免开发残留污染），要在项目里提交可复现锁请用
  `git add -f raku-pm.lock`（或在该项目 .gitignore 加 `!raku-pm.lock` 取消忽略）。

并发保护：
  install / uninstall / upgrade / fetch / self-upgrade / repos 等写命令会先拿一把
  跨进程文件锁（目标目录下的 .raku-pm.run.lock，flock 实现），别的 raku-pm 只能
  排队等 —— 两个进程同时写 store 与 installed.json 会互相覆盖，必须串行。
  默认最多等 600 秒（RAKUPM_LOCK_TIMEOUT 可调），超时会明确报错而不是无限等。
  确认无并发时可加 --no-lock（或 RAKUPM_NO_LOCK=1）跳过；进程被 kill 时锁由
  操作系统回收，不会留下卡死的陈旧锁。
  持锁期间会给子进程下一张随机凭证（RAKUPM_LOCK_TOKEN，锁旁的 .token 文件），
  让包的 Build.pm 里再调 raku-pm 时不至于等自己父进程的锁（自锁）；该凭证只在
  锁确实被占时才有效，父进程一放锁即作废，别的进程伪造不了。

缓存回收（store 只增不减，攒久了会有几百 MB）：
  raku-pm clean                     试算：列出可以回收什么（默认不删任何文件）
  raku-pm clean --yes               确认后真删
  raku-pm clean --all --yes         连索引缓存与 git 克隆缓存一并回收
  raku-pm clean --older-than=30     只回收 30 天没动过的
  raku-pm clean --name=RakuPM       只看某一个发行版

  回收四类：store 里的旧版本快照、入库中断的残骸、store 里的 .precomp
  预编译产物、cache/dist 下已下载的源码包与解压目录。
  --all 才追加索引缓存（cache/index-*.json）与 git 克隆缓存（git-cache/）——
  这两个重建要重新下载/克隆，默认留着。

  【安全边界】只删「没有被任何地方引用」的版本。受保护的有三类：
    · installed.json 账本里记的版本（多版本共存的全部版本）；
    · 自家 site/ 里真实装着的版本；
    · raku-pm.lock 锁定的版本。
  site/ 里已装的内容不受影响（它跟 store 是两份拷贝），删掉 store 条目
  最坏的结果是下次重装时重新下载，不会让已装好的包失效。

从零重来（flush）：
  clean 是**有保护**的回收（每条规则都是「什么不能删」）；要从零重来用 flush：
    raku-pm flush           试算：列出会删什么（默认不做任何删除）
    raku-pm flush --yes     真删
  它清掉前缀里 raku-pm 装过的一切（store/ site/ 缓存 日志 世代 账本 锁文件 bin/），
  以及【自装入口】—— 全局 site/bin 下 raku-pm 自己写的那几份 wrapper。
  两道保险：
    · 目录必须「看起来就是 raku-pm 前缀」（store/ 、site/ 、installed.json 至少有一个），
      且不是家目录本身、不是文件系统根 —— 否则拒绝执行（--target 打错时能兜住）；
    · 只删【认得的】条目名，前缀里别的东西一律不动（会列出来给你看）。
  它**不动**别的包管理器：zef 装的 RakuPM 不在本前缀内（要清就 `zef uninstall RakuPM`），
  也不删 `<名>.exe.zef-old`（那是 zef 入口的唯一备份）—— 都只提示，不动手。

说明：
  install 默认从已配置的仓库（可用 RAKUPM_ECOSYSTEM 覆盖，支持逗号分隔多个）
  按模块名解析、下载 tar 包、递归解析依赖，自底向上 构建→跑测试→入库→装进 site/。
  多个索引的候选会合并，取满足约束的最高版本。
  已安装过的包（raku-pm 或 zef 装的，版本完全一致）自动跳过；已在 store 的
  包跳过构建与测试。--force 强制全部重跑。
  依赖解析失败、构建失败或测试不通过会中止（--no-build / --no-test / --no-test-deps
                            可分别跳过；--allow-test-failure 允许测试失败但继续安装，详见 Tester.rakumod 注释）。
  测试默认【按 CPU 核数并行】执行（auto = 并行，上限 8；此前为躲预编译竞态而
  保守串行，浪费多核）。并发会让多个 raku 子进程同时首次编译同一份 lib/*.rakumod，
  偶发触发 rakudo 预编译缓存竞态、报 "===SORRY!=== Error while compiling" 假失败；
  现已由「跑前预热 precomp + 跑后失败串行复验」两道安全网吸收，故可默认并行。
  每个测试文件一个独立 raku 子进程，进程隔离；失败详情只在前台印首行，完整
  输出落 <目标>/log/<包名>/<版本>/<测试文件>.log（重装覆盖，无保留份数）。
  --test-jobs=N 指定并发数（默认 0 = 按 CPU 核数自动并行；设 1 则完全串行），--test-timeout=N 设
  单测试超时秒数（默认 300，超时杀子进程并判失败）。两参数也可用环境变量
  RAKUPM_TEST_JOBS / RAKUPM_TEST_TIMEOUT 设置；日志根目录默认随安装目标，设
  RAKUPM_TEST_LOG_DIR 可改到全局位置（如 ~/.raku-pm）集中查看。并行失败时
  会自动串行复验一次，确认不是偶发假失败（时序敏感用例常偶发）。
  构建阶段：包里有 Build.pm（约定 class Build 的 build 方法）或 META6 写了
  "builder" 字段（如 Distribution::Builder::MakeFromJSON）时会先执行构建，
  native 包常用它编译 C 源生成 resources/libraries/*.so。
  预编译由 CompUnit::Repository::Installation 负责（它就是 zef 装包用的那套）。

指定版本（三种写法等价，跟 zef 一致）：
  raku-pm install 'Foo:ver<1.2.3>'      精确 1.2.3
  raku-pm install 'Foo@1.2.3'           @ 简写，等价上面
  raku-pm install Foo --version=1.2.3   传统写法

  raku-pm install 'Foo:ver<1.2+>'      至少 1.2（zef 的 + 后缀，挑满足的最高版）
  raku-pm install 'Foo:ver<1.2.3>:auth<zef:someone>'
                                       再按作者过滤；auth 对不上会报错，
                                       不会偷偷给你装另一份
  raku-pm install 'Foo:ver<1.2.3>:auth<zef:x>:api<1>'
                                       版本 + 作者 + api

  优先级：--version > 规格串里的 :ver<> > 位置参数约束。

  这套规格写法不止 install 认 —— 查询/取源码命令同样支持：
  raku-pm search 'Foo:ver<1.2+>'        搜索时按版本筛（同名在满足约束的版本里取最高）
  raku-pm installed 'Foo:ver<1.0>'      已装列表只看满足约束的版本
  raku-pm store 'Foo@1.0'               store 缓存只看满足约束的版本
  raku-pm version 'Foo:ver<1.0>'        查询已装版本时按约束筛
  raku-pm fetch 'Foo:ver<1.2+>'         取源码时按约束挑版本（--version 仍为精确语义）

  <> 是 shell 重定向符，各平台怎么写：
  · bash / zsh —— 整串加引号即可：search 'Foo:ver<1.2+>'
  · Windows cmd —— 加引号也不够：.bat 会对 %* 二次解析，引号在传进来前
    就被剥掉了，照样报「命令语法不正确」。改用不带尖括号的 @ 写法，
    与 :ver<> 完全等价且任何 shell 都不用转义：
      raku-pm search Foo@1.2+
      raku-pm installed Foo@1.0

  install <本地路径> 装当前目录这个发行版（对应 zef 的 `zef install .`）：
  raku-pm install .                      装当前目录
  raku-pm install ./some-dist            装指定子目录
  raku-pm install /abs/path/to/dist      绝对路径也行

  它会读目录里的 META6.json 认出发行版，然后
  【递归解析依赖】→ 自底向上装依赖 → 最后装这个包。
  目录里没有 META6.json 会直接报错。

  ※ 不能用 `RAKUPM_REPO=<发行版根目录>` 来替代：Local 仓库的布局是
    「一个仓库目录下挂多个发行版子目录」（repo/DistA/META6.json），
    它只扫子目录，而发行版的 META6.json 就在自己根目录上，扫不到。

  install <git-url> 走同一套流程：clone → 读 META6.json → 用其 depends
  【递归解析依赖】→ 自底向上把依赖逐个装完 → 最后装 git 上的这个包。
  该包自己提供的模块不会被当成外部依赖，也不会再装一份。

本地库（:from<native>）——同一个逻辑名在不同系统上是不同的文件：
  native sqlite3              检查本机有没有（Windows 找 sqlite3.dll，
                              macOS 找 libsqlite3.dylib，Linux 找 libsqlite3.so）
  native ssl curl --paths     一次查多个，--paths 顺便打印搜索路径
  native --installed          扫锁文件，列出已装发行版声明的全部本地库
  native sqlite3 --os=linux --distro=ubuntu
                              不切机器也能查「另一台机器该装什么」

生产侧（作者侧）——直接作用于【当前这个发行版目录】，与安装目标无关：
  new <模块名> [--into=目录] [--auth=...] [--version=X] [--with-readme] [--bin=<x>] [--force] [--dry]
                       创建新发行版骨架（作者侧起点）：生成 META6.json +
                       lib/<模块>.rakumod + t/01-basic.rakutest + Changes + .gitignore；
                       --with-readme 再给 README.md、--bin=<x> 给 bin/<x>.raku。
                       目录名默认 模块名 ::→-（--into= 显式指定；. = 当前目录）。
                       auth 默认 RAKUPM_AUTHOR_AUTH 或 gitee:skyter10086、version 0.1.0。
  refresh [路径]       以磁盘为准重建 META6.json 的 provides（默认当前目录）
                       lib/ 下新增/改名的模块会加入；声明里有、磁盘上没有的
                       会剔除（写了也装不上）；其余字段原样保留
  refresh --dry        只预览将要发生的改动，不写文件
  check [路径]         发布前预检（上架前安全闸门，默认当前目录）
                       校验 META6 合法、name 合法模块名、version≠*、auth 与
                       RAKUPM_AUTHOR_AUTH 一致、provides 与磁盘 lib/ 一致、bin
                       文件存在、license/description/authors 齐全；任何硬错误都
                       以非零退出。加 --remote 再联网查同版本是否已发布
                       （同版本不可重传；离线或查不到只告警、不阻断）
  dist [路径] [--to=目录] [--no-build] [--dry]
                       打包 sdist（发布前必需，默认当前目录）：先跑 check 门禁
                       （有硬错误直接拒），再可选跑 Build.pm 构建阶段（--no-build
                       跳过），最后打成 <name>-<version>.tar.gz 源分发（排除
                       .git/blib/.precomp 等；自动排除自身）。是 publish 的输入物
  publish [路径] [--to=<repo-dir>] [--from=<tar.gz>] [--no-build] [--force] [--dry] [--remote] [--quiet]
                       部署到本地目录仓库（fez publish 的本地/教学等价物）：把 sdist
                       解包进 --to 指定的目录仓库（或 RAKUPM_PUBLISH_REPO），使其立
                       即可被 `raku-pm install` 解析。默认先跑 check + 打包（--from
                       复用现成包）；同版本目录已存在会被拦（先 bump，或 --force 覆盖）；
                       --remote 走真实生态上传（multipart PUT 到 42.zef.pm/upload，
                       需先 login 或设 RAKUPM_API_KEY），--dry 只预览不发网。落点
                       <repo>/<name>-<version>/（仅不带 --remote 时生效，--remote 只上传）。
  login [--api-key=<key>] [--username=<u> --password=<p>]
                       生产侧凭据管理：把生态 api-key 存到 ~/.raku-pm/credentials.json
                       （仅属主可读），供 publish --remote 自动读取。--api-key 直接导入
                       一把已有 key（与 fez 共用同一把）；--username/--password 真实联网
                       登录 42.zef.pm/login 换 key（密码不落盘）。也可不设凭据、直接
                       RAKUPM_API_KEY 环境变量读取。
  logout                                              注销：删除本地凭据文件（与 login 配对）。
                       本来就没凭据文件时只提示「没有已登录的会话」，不报错。
  bump [路径] [--to=X.Y.Z | --major | --minor] [--date=YYYY-MM-DD] [--dry]
                       版本编排：按 semver 递增 META6 version（默认 --patch，
                       或 --minor/--major/--to= 精确指定），并在 Changes 顶部加
                       ## X.Y.Z - DATE 版本头；位置参数像版本号时当 --to，否则当目录

  等价 mi6 的 `mi6 build`（重生成 provides）+ fez 的 `fez build` 拆出的「打包」半截；
  生产侧已覆盖 new / refresh / check / dist / publish / bump / login / logout；
  真实生态上传（publish --remote，multipart PUT 到 42.zef.pm/upload）已落地（0.57.0）。

环境变量：
  RAKUPM_ECOSYSTEM   生态索引地址，逗号/分号分隔多个      默认: https://360.zef.pm
  RAKUPM_REPO        本地仓库根（扫描其下 META6.json）    默认: 当前目录
                     ※ 调用级设置，会覆盖 repositories.json 里存的本地路径
  RAKUPM_TARGET      安装前缀（等价于 --target=）          默认: ~/.raku-pm
                     （store/ + site/ + bin/ + git-cache/ + 锁文件）

  RAKULIB            ★ 要让 raku 找得到装好的包，得把它设成
                     inst#<RAKUPM_TARGET>/site    （用 `raku-pm env` 生成）
  RAKUPM_API_KEY     真实生态上传用的 api-key（login 也可写入本地凭据文件）  默认: 空
                     ※ publish --remote 用它或 ~/.raku-pm/credentials.json 里的 key
HELP
}

sub MAIN(*@args, *%early) {
    # H11（2026-09-17）：冷启动第一件事 —— 加载链上若有多个不同版本的 RakuPM，
    # 提示用户（典型坑：RAKULIB / 多个 site 指向旧版，跑着旧版却以为新版）。
    # 纯警告，零代价，不拖 Client 模块图；必须在 `require RakuPM::Client` 之前跑。
    check-rakulib-shadowing();

    # 【为什么要 *%early】Raku 的 MAIN 会把【命令位之前】的 `--flag` 当成命名参数：
    #   · 不声明 *% 的话，`raku-pm --target=/x install Foo` 会被 Raku 判成 USAGE；
    #   · 更糟的是某些形态（`--help-`、任意未知长旗标）会直接抛一句莫名的内部错误
    #     "rindex search target requires a concrete string, but got null"，
    #     用户完全看不出是自己旗标写错了位置（v0.41.4 及以前一直如此）。
    # 用 *%early 接住它们，再合并进 %opts，于是「旗标写在命令前 / 后」等价，
    # 拼错也能被下面的白名单校验给出人话报错。
    unless @args {
        # `raku-pm` / `raku-pm --help` / `raku-pm -h` → 帮助；其它旗标要明确报错，
        # 不能静默打印帮助（那会让用户以为命令执行了）。
        # 注意 `-h` 会被 Raku MAIN 归成短选项 `h` 收进 %early。
        my @bad = %early.keys.grep({ $_ ne 'help' && $_ ne 'help-' && $_ ne 'h' }).sort;
        if @bad {
            note "未知选项：{@bad.map({ '--' ~ $_ }).join(', ')}";
            note "  完整帮助：raku-pm help";
            exit 1;
        }
        print help-text();
        exit 0;
    }

    my $cmd = @args.shift;

    # 简写别名归一化：让 `raku-pm i Foo` 等价于 `raku-pm install Foo`。
    # 别名表是唯一事实来源（见上方 %CMD_ALIASES）；在此处一次性归一化成规范名，
    # 之后 help / version / allowed-flags / given 派发全部只看规范命令名，
    # 别名绝不导致任何分支重复或漂移。
    $cmd = %CMD_ALIASES{$cmd} // $cmd;

    # 注：`--help` / `-h` 在 zef 生成的 wrapper 层会被 `*%` 命名参数吃掉（走 Raku
    # 默认 USAGE，传不进来）；直接跑本脚本时则由上面的 *%early 接住。所以这两种
    # 情形与 `help` 子命令都要走帮助。
    if $cmd eq 'help' | '?' | '--help-' | '--help' | '-h' {
        print help-text();
        exit 0;
    }

    if $cmd eq 'version' && !@args {
        say "raku-pm v{raku-pm-version()}";
        say "raku {$*RAKU.version()} on {$*VM.name}";
        exit 0;
    }

    my $repo-root = %*ENV<RAKUPM_REPO>   // '.';

    # 解析 --key 或 --key=value 形式的选项
    my (%opts, @positional);
    for @args -> $a {
        if $a.starts-with('--') {
            my ($k, $v) = $a.substr(2).split('=', 2);
            %opts{$k} = $v // True;
        }
        else {
            @positional.push($a);
        }
    }

    # 把命令位【之前】的旗标（Raku MAIN 收进 %early）并进来 —— 两个位置从此等价。
    # 命令位之后的写法优先（同名时以 %opts 为准）。
    for %early.kv -> $k, $v { %opts{$k} = $v unless %opts{$k}:exists }

    # 任何情况下都允许要帮助（zef 生成的 wrapper 用 `*%` 吃掉了 --help，
    # 所以约定用 `--help-` 绕过它 —— 见 help 文案）。
    # `-h` 会被 MAIN 归成短选项 h 收进 %early。
    if %opts<help> || %opts<help-> || %opts<h> {
        print help-text();
        exit 0;
    }

    # ---- 未知旗标必须报错，不能静默忽略 ----
    # 选项是开放式接收的（任何 --key 都进 %opts），原先从不校验。后果是
    # 拼错旗标完全无声：`raku-pm install Foo --no-tets` 会照常跑测试（用户以为
    # 跳过了）；`--verison=1.2` 被静默丢弃（用户以为装的是 1.2）。
    # 对包管理器这类工具，「参数拼错」的代价很高（装了不该装的、跑了不该跑的），
    # 而且这类错误事后极难联想。所以这里显式挡住，并把可用选项列出来。
    my %allowed = allowed-flags($cmd);
    my @unknown = %opts.keys.grep({ $_.chars && !%allowed{$_} }).sort;
    if @unknown {
        die "未知选项：{@unknown.map({ '--' ~ $_ }).join(', ')}\n"
          ~ "  `raku-pm {$cmd}` 可用选项："
          ~ (%allowed.keys.sort.map({ '--' ~ $_ }).join(', ') || '（本命令没有命名选项）') ~ "\n"
          ~ "  完整帮助：raku-pm help";
    }

    # ---- 色彩开关：--no-color 显式关闭 ----
    # 非 TTY（管道 / 重定向 / 测试捕获）与 NO_COLOR / RAKUPM_NO_COLOR 已由
    # RakuPM::UI 自动降级；这里只是给「在终端里也想临时关掉」的用户一个旗标。
    # 必须在任何 UI 输出之前调用。
    ui-set-rich(False) if %opts<no-color>;

    # ---- 生产侧（作者侧）命令：与安装目标无关，不构造 Client、不进写锁 ----
    # 刻意放在 Client 构造【之前】：它们只操作【当前这个发行版目录】，
    # 不该为了改一个 META6.json 去初始化整条消费侧模块图
    # （target / store / installer / 生态索引缓存）。
    if $cmd eq 'refresh' {
        my $path = (@positional[0] // '.').IO;
        (require RakuPM::Author).refresh($path, :dry(?%opts<dry>));
        exit 0;
    }

    if $cmd eq 'new' {
        die "请指定要创建的模块名，例如：raku-pm new Foo::Bar"
            unless @positional;
        my $name = @positional.shift;
        # 注意：--into/--auth/--version/--bin 未给时是 Any（非 Str），传类型对象/
        # 空 Str 让 scaffold 自己取默认值（--into 传 IO::Path 类型对象 = 未指定）。
        (require RakuPM::Author).scaffold(
            $name,
            :into(%opts<into> ~~ Str ?? %opts<into>.IO !! IO::Path),
            :auth(%opts<auth> ~~ Str ?? %opts<auth> !! Str),
            :version(%opts<version> ~~ Str ?? %opts<version> !! Str),
            :with-readme(?%opts<with-readme>),
            :bin(%opts<bin> ~~ Str ?? %opts<bin> !! Str),
            :force(?%opts<force>),
            :dry(?%opts<dry>),
        );
        exit 0;
    }

    if $cmd eq 'check' {
        my $path = (@positional[0] // '.').IO;
        my $r = (require RakuPM::Author).check($path, :remote(?%opts<remote>));
        exit $r<ok> ?? 0 !! 1;
    }

    if $cmd eq 'dist' {
        my $path = (@positional[0] // '.').IO;
        (require RakuPM::Author).dist($path,
            :to(%opts<to> ~~ Str ?? %opts<to> !! ''),
            :no-build(?%opts<no-build>),
            :dry(?%opts<dry>),
        );
        exit 0;
    }

    if $cmd eq 'bump' {
        # 位置参数：像版本号（v?N.N.N）就当 --to，否则当目录
        my $bump-dir = '.';
        my $bump-to  = '';
        if @positional {
            my $p = @positional[0];
            if $p ~~ /^ 'v'? <[0..9]>+ [ '.' <[0..9]>+ ]* $/ {
                $bump-to = $p;
            }
            else {
                $bump-dir = $p;
            }
        }
        (require RakuPM::Author).bump($bump-dir.IO,
            :to($bump-to),
            :major(?%opts<major>),
            :minor(?%opts<minor>),
            :date(%opts<date> ~~ Str ?? %opts<date> !! ''),
            :dry(?%opts<dry>),
        );
        exit 0;
    }

    if $cmd eq 'login' {
        # 生产侧凭据管理：与安装目标无关，不构造 Client、不进写锁。
        # 选项值是开放式接收的：--api-key=XYZ 收到 Str，裸 --api-key 收到 Bool(True)
        # （无值），后者按「未给」处理、交给 login 报错。
        my $r = (require RakuPM::Author).login(
            :api-key(%opts<api-key> ~~ Str ?? %opts<api-key> !! ''),
            :username(%opts<username> ~~ Str ?? %opts<username> !! ''),
            :password(%opts<password> ~~ Str ?? %opts<password> !! ''),
            :quiet(?%opts<quiet>),
        );
        exit $r<ok> ?? 0 !! 1;
    }

    if $cmd eq 'logout' {
        # 作者侧凭据管理：删掉本地保存的 api-key（与 login 配对）。
        # 与安装目标无关 —— 凭据文件由 RakuPM::Author.credentials-file 自己按
        # RAKUPM_TARGET / ~/.raku-pm 决定位置，不构造 Client、不进写锁。
        my $r = (require RakuPM::Author).logout();
        if $r<ok> {
            if $r<deleted> {
                say "==> 已注销：删除了本地凭据文件 {$r<path>}";
            }
            else {
                say "==> 本地本来就没有凭据文件（没有已登录的会话）";
            }
        }
        else {
            note "注销失败：{$r<error>}";
        }
        exit $r<ok> ?? 0 !! 1;
    }

    if $cmd eq 'publish' {
        # 作者侧部署：把 sdist 解包进本地目录仓库，使其可被 install 解析。
        # 与 new/refresh/check/dist/bump 同待遇——不构造 Client、不进写锁。
        my $path = (@positional[0] // '.').IO;
        my $r = (require RakuPM::Author).publish($path,
            :to(%opts<to> ~~ Str ?? %opts<to> !! ''),
            :from(%opts<from> ~~ Str ?? %opts<from> !! ''),
            :no-build(?%opts<no-build>),
            :force(?%opts<force>),
            :dry(?%opts<dry>),
            :remote(?%opts<remote>),
            :quiet(?%opts<quiet>),
        );
        exit $r<ok> ?? 0 !! 1;
    }

    if $cmd eq 'completions' {
        # 生成 shell 补全脚本（只读、不构造 Client、不进写锁）。
        # 命令清单与旗标全部取自 %CMD_FLAGS，与 allowed-flags 同一事实来源。
        # shell 可以是位置参数（completions bash）或 --shell=bash。
        my $sh = (@positional[0] // '').trim.lc
                    || (%opts<shell> ~~ Str ?? %opts<shell>.trim.lc !! '')
                    || 'bash';
        if $sh !~~ any(< bash zsh fish pwsh powershell >) {
            die "不支持的 shell：$sh（支持 bash / zsh / fish / pwsh）";
        }
        print completion-script($sh);
        exit 0;
    }

    # 安装前缀：--target= > 环境变量 RAKUPM_TARGET > 默认 ~/.raku-pm
    # （命令行显式指定优先于环境，两级都允许。）解析逻辑只有 RakuPM::Prefix.resolve
    # 一处实现，CLI 与库调用方共用一个事实来源；它还会展开前导 `~` —— **Rakudo
    # 自己不展开**（'~/.raku-pm'.IO.absolute 得到的是 <当前目录>/~/.raku-pm），
    # 不展开的话 `--target=~/myenv` 会静默装到当前目录下一个字面叫 `~` 的目录里。
    # 注意：--target= 写在命令【前】或【后】都可以（MAIN 用 *%early 接住命令位
    # 之前的旗标再并入 %opts）。早期版本必须写在命令后面，否则会被 Raku MAIN
    # 当成命名参数拦掉 —— 那个限制已消除。
    if %opts<target>:exists && !(%opts<target> ~~ Str && %opts<target>.trim.chars) {
        die "--target 要带路径，写成 --target=<目录>（现在给的是「{%opts<target>}」）";
    }
    # 注意：这里必须用 use 导进来的【词法名】resolve，不能写
    # `RakuPM::Prefix.resolve(...)` —— 那是方法调用语法，会报
    # "No such method 'resolve' for invocant of type 'RakuPM::Prefix'"。
    # （`is export` 的 sub 用全限定名同样不行，见 Platform 里的同类注释。）
    my $target = resolve(
        :flag(%opts<target> ~~ Str ?? %opts<target> !! ''),
        :env(%*ENV<RAKUPM_TARGET> // ''),
    );

    # ---- 锁文件路径（可提交锁文件，0.54.0）----
    # 默认把锁写到【当前工作目录】的 raku-pm.lock，这样它能随项目一起提交进版本库
    # （Cargo.lock 同款语义），实现「换台机器 / 换时间装出完全一样的版本」。
    # 之前锁写在 target/raku-pm.lock（默认全局前缀 ~/.raku-pm）—— 整机共享一份、
    # 没法按项目提交、也不能复现单个项目的依赖闭包。
    #   --lock-file=<路径> 可显式指定（CI 里常钉死到仓库固定位置）。
    # 锁描述的是「项目的依赖闭包」，与安装位置（--target）无关：即使把包装进
    # .raku-env 这种独立前缀，锁仍写在项目根，提交的是锁、不是前缀。
    my $lock-path = %opts<lock-file> ~~ Str && %opts<lock-file>.trim.chars
        ?? native-path(%opts<lock-file>.trim)
        !! $*CWD.add('raku-pm.lock');

    # ---- promote-bin：装完要不要把 wrapper 也复制进 rakudo site/bin ----
    # 那是 zef 用的目录（在 PATH 上，装完命令立即可用、不必改 PATH），但只适合
    # 【默认前缀】：全局 site/bin 是整机共享的，自定义前缀往里写等于让局部安装
    # 污染全局环境，而且多个前缀会互相覆盖 —— 最后 PATH 上那份指向哪个前缀只看
    # 装包顺序（0.47.0 开发时就这样被自己的临时 target 接管过一次）。
    # 所以默认值按前缀算（RakuPM::Prefix.default-promote-bin），两个旗标可显式覆盖。
    if %opts<promote-bin> && %opts<no-promote-bin> {
        die "--promote-bin 与 --no-promote-bin 互斥，只能给一个";
    }
    my $promote;
    if      %opts<promote-bin>    { $promote = True }
    elsif   %opts<no-promote-bin> { $promote = False }
    else                          { $promote = default-promote-bin($target) }

    # 自定义前缀时明确说清「这次不碰全局」，并给出该配什么 —— 否则用户以为
    # 装完敲不到命令是自己装错了。只对【会写前缀】的命令提示，读命令保持干净。
    my %prefix-writer = < install upgrade fetch look uninstall autoremove
                          self-upgrade self-remove repos clean gc rollback
                          flush >.SetHash;
    if %prefix-writer{$cmd} && !$promote && !%opts<no-promote-bin> {
        say "==> 前缀：{$target.absolute}（非默认）—— 装包只写入这里，不动全局 site/bin";
        say "    用之前把 {$target.add('bin').absolute} 放到 PATH 最前并设 RAKULIB"
          ~ "（`raku-pm env` 会打印这两行）";
        say "    想要 zef 那种「装完即用」：加 --promote-bin（会写入全局 site/bin）";
    }

    # ---- 离线模式：--offline 是 RAKUPM_OFFLINE=1 的等价写法 ----
    # 与 --target / RAKUPM_TARGET 同一套惯例：命令行旗标只是把环境变量固化下来。
    # 三处网络出口（HTTP 门面 / 生态索引 / git 子进程）读的都是 RakuPM::Net
    # 那一个来源 —— 所以「怎么进来的」在实现上不是两条路。
    # 【为什么写进 %*ENV 而不是传参数】git 是子进程、生态索引在别的对象里，
    # 没有一条能把参数递给所有出口的调用链；环境变量本来就是它们的共同上下文。
    %*ENV<RAKUPM_OFFLINE> = '1' if %opts<offline>;
    if offline() {
        # 只对**可能联网**的命令提示。读命令（version / installed / which /
        # env / lock …）本来就只碰本地，多一行提示纯属噪声。
        # 只列【会跑到这里、且靠软提示有意义】的联网命令。
        # 作者侧 refresh/check/publish/new/dist 在更早的 `if $cmd eq` 分支就 exit 0
        # （见 766/791/862 一带），永远不会到达本块 —— 列在这里是死配置，
        # 已移除，避免与真实分流脱节（离线 UX 逻辑集中在这一个来源）。
        my %net-cmd = < install upgrade update fetch look depends search list
                        repos self-upgrade
                        info browse smoke outdated >.SetHash;
        if %net-cmd{$cmd} {
            say "==> 离线模式：本轮不联网，只用本地缓存 / 已装内容 / 本地目录仓库";
            say "    要联网：去掉 --offline，或 unset RAKUPM_OFFLINE";
        }
    }

    # 惰性加载模块图：version / help 在更早处已 exit，永远不走这里。
    # require 是幂等的：同进程二次 require 只返回已加载的类型对象。
    my $client = (require RakuPM::Client).new(:repo-root($repo-root), :target($target),
                                              :promote-bin($promote), :lock-path($lock-path));

    # --pin=Mod@ver[,Mod2@ver2]：把钉版规格解析成 模块名 => 版本 的哈希，透传给
    # 解析器（见 RakuPM::Resolver 的 %!pins）。钉版会覆盖依赖方提出的任何约束，
    # 优先级最高；多个用逗号分隔，例如 --pin=JSON::Fast@0.10,URI@0.5。
    my %pins;
    if %opts<pin> ~~ Str && %opts<pin>.trim.chars {
        for %opts<pin>.split(',') -> $pair {
            my ($m, $v) = $pair.split('@', 2);
            unless $m.defined && $v.defined && $m.trim.chars && $v.trim.chars {
                die "无效的 --pin 写法「{$pair.trim}」：应为 Mod\@ver（多个用逗号分隔）";
            }
            %pins{$m.trim} = $v.trim;
        }
    }

    # 写命令统一包一层跨进程文件锁：两个 raku-pm 同时跑会互相踩 store 与
    # installed.json（详见 RakuPM::FileLock）。--no-lock 可跳过。
    sub guarded(Str $what, &block) {
        $client.with-write-lock(&block, :$what, :no-lock(?%opts<no-lock>));
    }

    given $cmd {
        when 'install' {
            die "请指定要安装的模块名、路径或 git URL" unless @positional;
            my $spec = @positional.shift;
            # git URL：clone 下来当源码目录装（会递归解析依赖）
            # git:// 开头也要认 —— 老式 Raku 生态习惯写 git://… 且未必带 .git
            if $spec ~~ /^ https? '://' / || $spec ~~ /^ 'git@' / || $spec ~~ /^ 'git://' /
               || ($spec ~~ /'.git' $/ && !$spec.IO.e) {
                guarded("install $spec", {
                $client.install-from-git(
                    $spec,
                    :locked(?%opts<locked>),
                    :dry(?%opts<dry>),
                    :no-test(?%opts<no-test>),
                    :no-build(?%opts<no-build>),
                    :no-test-deps(?%opts<no-test-deps>),
                    :no-native-check(?%opts<no-native-check>),
                    :force(?%opts<force>),
                    :allow-test-failure(?%opts<allow-test-failure>),
                    :test-jobs(%opts<test-jobs> ~~ Str ?? %opts<test-jobs>.Int !! 0),
                    :test-timeout(%opts<test-timeout> ~~ Str ?? %opts<test-timeout>.Int !! 0),
                    :%pins,
                );
                });
            }
            # 本地路径：对应 zef 的 `zef install .`
            elsif looks-like-path($spec) {
                guarded("install $spec", {
                $client.install-from-dir(
                    $spec.IO,
                    :locked(?%opts<locked>),
                    :dry(?%opts<dry>),
                    :no-test(?%opts<no-test>),
                    :no-build(?%opts<no-build>),
                    :no-test-deps(?%opts<no-test-deps>),
                    :no-native-check(?%opts<no-native-check>),
                    :force(?%opts<force>),
                    :allow-test-failure(?%opts<allow-test-failure>),
                    :test-jobs(%opts<test-jobs> ~~ Str ?? %opts<test-jobs>.Int !! 0),
                    :test-timeout(%opts<test-timeout> ~~ Str ?? %opts<test-timeout>.Int !! 0),
                    :%pins,
                );
                });
            }
            else {
                # 解析 zef 风格规格串：Foo:ver<1.2.3>:auth<x> 或 Foo@1.2.3
                # 解析器在 RakuPM::Spec（顶部已 use，零依赖不拖模块图）。
                # 以前这里用 require RakuPM::Distribution 再调它的 parse-spec ——
                # 现在 parse-spec 只是委托 RakuPM::Spec 的壳，直接用 Spec。
                my %s = RakuPM::Spec.parse($spec);
                my $module = %s<module>;
                # 约束来源优先级：规格里的 :ver<> > 命令行位置参数
                my $constraint = %s<ver>.chars
                    ?? %s<ver>
                    !! (@positional.elems ?? @positional.join(' ') !! '');
                guarded("install $module", {
                $client.install(
                    $module,
                    $constraint,
                    :version(%opts<version> ~~ Str ?? %opts<version> !! Str),
                    :auth(%s<auth>),
                    :locked(?%opts<locked>),
                    :dry(?%opts<dry>),
                    :no-test(?%opts<no-test>),
                    :no-build(?%opts<no-build>),
                    :no-test-deps(?%opts<no-test-deps>),
                    :no-native-check(?%opts<no-native-check>),
                    :force(?%opts<force>),
                    :allow-test-failure(?%opts<allow-test-failure>),
                    :test-jobs(%opts<test-jobs> ~~ Str ?? %opts<test-jobs>.Int !! 0),
                    :test-timeout(%opts<test-timeout> ~~ Str ?? %opts<test-timeout>.Int !! 0),
                    :%pins,
                );
                });
            }
        }
        when 'version' {
            die "请指定模块名，如：raku-pm version DB（查看 raku-pm 自身用 `raku-pm version`）"
                unless @positional;
            # 查询命令也认规格串：version 'Foo:ver<1.0>' 只看满足约束的版本
            my %s = RakuPM::Spec.parse(@positional[0]);
            $client.module-version(%s<module>, :constraint(%s<ver>));
        }
        when 'upgrade' {
            # 不带包名 = 更新所有已装包（zef upgrade / apt upgrade / npm update 的惯例）。
            # 只更新自己请显式写：raku-pm upgrade RakuPM
            unless @positional {
                # A2：升级全部偏激进（教学场景可能拉不兼容版本）。跑前给一句醒目提示，
                # 非阻塞（不要求输入，避免卡 CI / 脚本）；--dry 只试算不会真改，故不提示。
                unless %opts<dry> {
                    say "==> 注意：未指定包名，将升级【全部已装包】到最新版";
                    say "    · 可能引入不兼容变更；要可复现请用 install --locked 或锁文件";
                    say "    · 只升某个包请显式写：raku-pm upgrade <包名>";
                    say "    · 仅试跑（不改动）加 --dry";
                }
                guarded('upgrade-all', { $client.upgrade-all(:dry(?%opts<dry>)) });
                exit 0;
            }
            guarded("upgrade @positional[0]", {
            $client.upgrade(@positional[0],
                            :version(%opts<version> ~~ Str ?? %opts<version> !! ''),
                            :only(?%opts<only>),
                            :dry(?%opts<dry>));
            });
        }
        when 'fetch' {
            # 只取源码不安装。用于填充本地目录仓库：
            #   raku-pm fetch Foo --to=~/my-dists && raku-pm repos add ~/my-dists
            die "请指定要获取的模块名，例如：raku-pm fetch Foo --to=./my-dists"
                unless @positional;
            # fetch 也认规格串：fetch 'Foo:ver<1.2+>' / fetch 'Foo@1.2.3'
            # 精确度优先级与 install 一致：--version > 规格串里的 :ver<>
            my %s = RakuPM::Spec.parse(@positional[0]);
            guarded("fetch %s<module>", {
            $client.fetch(%s<module>,
                          :to(%opts<to> ~~ Str ?? %opts<to> !! '.'),
                          :version(%opts<version> ~~ Str ?? %opts<version> !! ''),
                          :constraint(%s<ver>));
            });
        }
        when 'search' {
            die "请指定搜索关键词" unless @positional;
            # search 内部先做规格串解析：'JSON::Fast:ver<1.0+>' 的名字部分当
            # 关键词、版本当筛选；不像规格串就整串当关键词（行为与旧版一致）
            $client.search(@positional.join(' '));
        }
        when 'uninstall' {
            # 不带包名绝不能"默认卸载自己" —— 少打一个参数就把包管理器删了，
            # 属于破坏性的隐式行为。要卸自己就显式写出名字。
            die "请指定要卸载的模块名，例如：raku-pm uninstall Foo\n"
              ~ "  只卸某个版本：raku-pm uninstall Foo --version=0.1\n"
              ~ "  卸一批（semver 范围）：raku-pm uninstall Foo --version='<1.0'\n"
              ~ "    （也支持区间 >=1.0,<2.0、通配 *、以及 npm 风格糖语法 ^1.0 / ~1.2）\n"
              ~ "  默认连 store 源码快照一起清（不用再 clean）；保留快照供秒级重装加 --keep-store\n"
              ~ "  卸载 raku-pm 自身：raku-pm uninstall RakuPM（需显式写出名字）"
              unless @positional;
            guarded("uninstall @positional[0]", {
            $client.uninstall(@positional[0],
                              :version(%opts<version> ~~ Str ?? %opts<version> !! ''),
                              :force(?%opts<force>),
                              :recursive(?%opts<recursive>),
                              :keep-store(?%opts<keep-store>));
            });
        }
        when 'reinstall' {
            # 重装已装的包（卸掉再按完全相同版本装回）。只认包名 / 它提供的模块名，
            # 不认 git URL / 本地路径（那种用 uninstall + install … 即可）。
            # 完全没装过则退化为一次普通 install。
            die "请指定要重装的包名，例如：raku-pm reinstall Foo\n"
              ~ "  只重装某个版本：raku-pm reinstall Foo --version=1.0.0"
                unless @positional;
            my %s = RakuPM::Spec.parse(@positional[0]);
            guarded("reinstall %s<module>", {
                $client.reinstall(%s<module>, %s<ver>,
                    :version(%opts<version> ~~ Str ?? %opts<version> !! ''),
                    :auth(%s<auth>),
                    :force(?%opts<force>),
                    :recursive(?%opts<recursive>),
                    :dry(?%opts<dry>),
                    :no-test(?%opts<no-test>),
                    :no-build(?%opts<no-build>),
                    :no-test-deps(?%opts<no-test-deps>),
                    :no-native-check(?%opts<no-native-check>),
                    :allow-test-failure(?%opts<allow-test-failure>),
                    :test-jobs(%opts<test-jobs> ~~ Str ?? %opts<test-jobs>.Int !! 0),
                    :test-timeout(%opts<test-timeout> ~~ Str ?? %opts<test-timeout>.Int !! 0),
                    :%pins);
            });
        }
        when 'rdepends' | 'rdeps' {
            die "请指定要反查的包（或模块）名，例如：raku-pm rdepends GDBM"
              unless @positional;
            $client.show-rdepends(@positional[0]);
        }
        when 'depends' {
            # 正向依赖树（rdepends 的反面）。也认规格串：depends 'Foo:ver<1.0>'
            die "请指定要查的模块或包名，例如：raku-pm depends GDBM\n"
              ~ "  （它只查仓库里的发行版；本地已装的包用 installed / rdepends 看）"
              unless @positional;
            my %s = RakuPM::Spec.parse(@positional[0]);
            $client.show-depends(%s<module>, :constraint(%s<ver>));
        }
        when 'test' {
            # 只跑测试、不安装（对应 zef test .）。默认路径 = 当前目录，
            # 与 zef 需要显式给 `.` 不同 —— 这个命令的常见用法就是「在当前包里跑」。
            my $p = @positional.elems ?? @positional[0] !! '.';
            $client.test-dir($p.IO,
                :allow-test-failure(?%opts<allow-test-failure>),
                :test-jobs(%opts<test-jobs> ~~ Str ?? %opts<test-jobs>.Int !! 0),
                :test-timeout(%opts<test-timeout> ~~ Str ?? %opts<test-timeout>.Int !! 0));
        }
        when 'build' {
            my $p = @positional.elems ?? @positional[0] !! '.';
            $client.build-dir($p.IO);
        }
        when 'look' {
            # 取源码进目录看（对应 zef look）。默认只打印路径，--shell 才进交互 shell。
            die "请指定要看的模块名，例如：raku-pm look GDBM" unless @positional;
            my %s = RakuPM::Spec.parse(@positional[0]);
            $client.look(%s<module>,
                         :version(%opts<version> ~~ Str ?? %opts<version> !! ''),
                         :constraint(%s<ver>),
                         :shell(?%opts<shell>));
        }
        when 'info' {
            # 显示发行版详情（仿 zef info）。仓库里没有的本地包退回到已装账本。
            die "请指定要查的包名，例如：raku-pm info JSON::Fast\n" unless @positional;
            my %s = RakuPM::Spec.parse(@positional[0]);
            $client.show-info(@positional[0], :constraint(%s<ver>));
        }
        when 'browse' {
            # 在浏览器打开发行版主页 / 源码（仿 zef browse）。
            die "请指定要打开主页的包名，例如：raku-pm browse JSON::Fast\n" unless @positional;
            my %s = RakuPM::Spec.parse(@positional[0]);
            $client.browse(@positional[0], :constraint(%s<ver>));
        }
        when 'locate' {
            # 定位模块在磁盘上的真实位置（仿 zef locate）。
            die "请指定要定位的【模块名】，例如：raku-pm locate JSON::Fast\n" unless @positional;
            $client.locate(@positional[0]);
        }
        when 'smoke' {
            # 冒烟测试：取源码并跑测试（仿 zef smoke）。不给规格则测全部已装。
            my @specs = @positional.map(*.Str);
            $client.smoke(|@specs,
                :allow-test-failure(?%opts<allow-test-failure>),
                :test-jobs(%opts<test-jobs> ~~ Str ?? %opts<test-jobs>.Int !! 0),
                :test-timeout(%opts<test-timeout> ~~ Str ?? %opts<test-timeout>.Int !! 0));
        }
        when 'autoremove' {
            guarded("autoremove", {
                $client.autoremove(:dry(?%opts<dry>));
            });
        }
        when 'self-upgrade' {
            # 升级 raku-pm 自己。
            #   --from <url>      ：从指定 git 远端拉取源码升级（默认 gitee 上游）；
            #   --from-dir <目录> ：直接用本地源码目录升级（不 clone）。它也是
            #                       两阶段自举第二阶段的入口：外层先 clone 到缓存，
            #                       再用缓存里【新版】的 bin 重跑本命令，让新版代码
            #                       自己装自己 —— 避免旧版安装链逻辑装不动新版。
            #   不传上述两者时：若在 git 仓库里跑就 pull 当前仓库，否则用默认上游。
            # $src 是当前这份 raku-pm 所属的 git 仓库根目录（开发者从源码跑时）。
            my $src      = raku-pm-git-root();
            my $from     = %opts<from> ~~ Str ?? %opts<from> !! '';
            my $from-dir = %opts<from-dir> ~~ Str ?? %opts<from-dir> !! '';

            # 透传给【自举子进程】的参数。
            #   · --target 必带：写锁是按 target 定位的（<target>/.raku-pm.run.lock），
            #     子进程必须锁同一个文件，才能凭父进程下发的 token 免锁放行
            #     （见 RakuPM::FileLock.should-bypass）；顺带保证装到同一前缀。
            #   · 其余只在用户显式给了才透传，避免把默认值固化下去。
            my @passthru = ('--target=' ~ $target.absolute);
            @passthru.push('--lock-file=' ~ $lock-path.absolute)
                if %opts<lock-file> ~~ Str && %opts<lock-file>.trim.chars;
            @passthru.push('--promote-bin')    if %opts<promote-bin>;
            @passthru.push('--no-promote-bin') if %opts<no-promote-bin>;
            @passthru.push('--offline')        if offline();

            guarded('self-upgrade', {
            # 具名参数必须写 `source => $src`，不能写 `:$src` 贪省事：
            # SelfManager.self-upgrade 的形参叫 `:source`，而本机 Rakudo 上
            # 【方法会静默忽略未知具名参数】（sub 才会报错）。写成 `:$src` 会
            # 传了个空气 → 帮助里承诺的「在仓库里跑则 pull 当前仓库」那条分支
            # 永远走不到（实测确认过），开发者的本地提交会被无视、直接去拉上游。
            $client.self-upgrade(:current(raku-pm-version()),
                                 :dry(?%opts<dry>), source => $src, :$from,
                                 :$from-dir, :force(?%opts<force>),
                                 :no-test(?%opts<no-test>),
                                 :passthru(@passthru));
            });
        }
        when 'self-remove' {
            # 卸载 raku-pm 自己（含 store 快照与 bin wrapper）。
            # 想先看会删什么就加 --dry。
            guarded('self-remove', { $client.self-remove(:dry(?%opts<dry>)) });
        }
        when 'update' {
            # 顶层别名：刷新仓库索引（与 `repos update` 同义；无参刷新全部）。
            # 对应 zef 的 `zef update`（更新包列表），不是升级已装包
            # （升级用 `upgrade`）。--offline 下会走 %net-cmd 的离线提示分支。
            guarded('update', {
                $client.update-repos(@positional[0] // '');
            });
        }
        when 'repos' {
            my $sub = @positional.shift // 'list';
            given $sub {
                when 'list' | 'ls' { $client.list-repos; }
                when 'add' {
                    die "请指定要添加的仓库：别名 / URL / 本地目录\n"
                      ~ "  例：repos add rea            （生态索引别名）\n"
                      ~ "      repos add https://...    （生态索引 URL）\n"
                      ~ "      repos add ./my-dists     （本地目录，目录即索引）"
                        unless @positional;
                    # --name= 只在添加【本地目录】时有意义（目录名不好看时可自起）
                    my $nm = %opts<name> ~~ Str ?? %opts<name> !! '';
                    guarded("repos add @positional[0]", {
                        $client.add-repo(@positional[0], :name($nm));
                    });
                }
                when 'remove' | 'rm' | 'del' {
                    die "请指定要移除的仓库名字或 URL" unless @positional;
                    guarded("repos remove @positional[0]", {
                        $client.remove-repo(@positional[0]);
                    });
                }
                when 'update' {
                    # 不加名字更新全部索引；加名字只更新那一个
                    guarded('repos update', {
                        $client.update-repos(@positional[0] // '');
                    });
                }
                default { die "未知的 repos 子命令 '$sub'（list / add / remove / update）"; }
            }
        }
        when 'clean' | 'gc' {
            # 回收缓存（store 历史版本 / 下载缓存 / 残骸 …）。
            # 默认只试算不删 —— 删文件不可撤销，必须显式 --yes。
            guarded('clean', {
                $client.clean(
                    :all(?%opts<all>),
                    :yes(?(%opts<yes> // %opts<force>)),
                    :older-than(%opts<older-than> ~~ Str ?? %opts<older-than>.Int !! 0),
                    :name(%opts<name> ~~ Str ?? %opts<name> !! ''),
                );
            });
        }
        when 'flush' {
            # 全清：清掉当前前缀里 raku-pm 装过的一切（含它自己的入口），
            # 回到「可以重新安装」的状态。与 clean 的区别：
            #   clean = 有保护的回收（只动没被引用的版本，默认还留着索引/克隆缓存）
            #   flush = 无保护的清空（整个前缀 + 自装入口），只为「从零重来」
            # 删文件不可撤销 → 默认只试算，--yes 才真删（与 clean 同一约定）。
            guarded('flush', {
                $client.flush(:yes(?(%opts<yes> // %opts<force>)));
            });
        }
        when 'native' {
            # 本地库（:from<native>）探测。os / distro 可强制指定，
            # 便于不切机器就查另一套系统该装什么。
            my $os     = %opts<os>     ~~ Str ?? %opts<os>     !! '';
            my $distro = %opts<distro> ~~ Str ?? %opts<distro> !! '';
            # --os 只认三个平台键（含 windows / macos / osx 等别名）。拼错必须
            # 明确报错：Platform.resolve-os 对认不出的值会回落成「本机」，那就成了
            # 「用户以为在查 Windows、其实查的是本机」—— 静默判错平台比报错更糟。
            if $os.chars && !normalize-os-key($os).chars {
                die "无法识别的 --os=「{$os}」：只认 win32 / windows、"
                  ~ "darwin / macos / osx、linux / unix";
            }
            my $nl = RakuPM::NativeLib.new(:os($os), :distro($distro));

            my @libs = @positional;
            if %opts<installed> {
                @libs = (|@libs, |$client.lock.native-libs).unique;
            }
            unless @libs {
                die "请指定本地库逻辑名（如 sqlite3），" ~
                    "或用 --installed 扫描已装发行版声明的本地库";
            }

            say "系统：{$nl.os-label}    包管理器族：{$nl.package-key}";
            say "";
            for $nl.check(@libs) -> $r {
                if $r<found> {
                    say "  ✓ {$r<name>}   {$r<path>}";
                }
                else {
                    say "  ✗ {$r<name>}   未找到（本系统需要 {$r<files>}）";
                    say "      安装：{$r<hint>}";
                }
            }

            if %opts<paths> {
                say "";
                say "搜索路径（{$nl.search-paths.elems} 个，* 表示目录存在）：";
                for $nl.search-paths -> $p {
                    say "    {$p.IO.d ?? '*' !! ' '} $p";
                }
            }
        }
        when 'list'      { $client.list-available; }
        when 'installed' {
            # 认规格串：installed 'Foo:ver<1.0>' 只看满足约束的版本，
            # installed 'Foo:auth<zef:x>' 再按作者筛
            my %s = @positional.elems ?? RakuPM::Spec.parse(@positional[0])
                                     !! %( module => '', ver => '', auth => '' );
            $client.list-installed(:name(%s<module>),
                                   :constraint(%s<ver>), :auth(%s<auth>));
        }
        when 'env'       { $client.show-env; }
        when 'shell'     { $client.shell-env(:shell(%opts<shell> // '')); }
        when 'which'     {
            # 不带参数 = 跨仓库冲突总览；带【模块名】= 这个模块实际从哪个仓库加载
            $client.show-which(@positional.elems ?? @positional[0] !! '');
        }
        when 'store'     {
            # 认规格串：store 'Foo:ver<1.0>' 只看满足约束的缓存版本
            my %s = @positional.elems ?? RakuPM::Spec.parse(@positional[0])
                                     !! %( module => '', ver => '' );
            $client.show-store(%s<module>, :constraint(%s<ver>),
                               :verify(?%opts<verify>));
        }
        when 'lock'      { $client.show-lock; }
        when 'verify'    { $client.verify-all(:content-only(?%opts<content>),
                                              :fix(?%opts<fix>)); }
        when 'outdated'  { $client.outdated; }
        when 'doctor'    { $client.doctor; }
        when 'generations' | 'gens' { $client.list-generations; }
        when 'rollback' {
            # 写命令：包进跨进程文件锁（会改 CUR 与账本）
            my $to = @positional.elems ?? @positional[0] !! '';
            guarded("rollback", { $client.rollback($to) });
        }
        default          { die "未知命令 '$cmd'（试试 `raku-pm help`）"; }
    }

    # 顶层兜底：业务失败（测试未过 / 本地库缺失 / 用法错误等）只印干净消息，
    # 不打印内部调用栈——否则用户会看到一大段 "in method … at … line …" 的崩溃信息。
    # 要排查真正的内部 bug，设 RAKUPM_DEBUG=1 重跑即可看到完整栈。
    CATCH {
        default {
            note .message;
            if %*ENV<RAKUPM_DEBUG> {
                note "";
                note "--- 调试栈（RAKUPM_DEBUG 开启）---";
                note .backtrace.Str;
            }
            exit 1;
        }
    }
}
