#!/usr/bin/env raku
# raku-pm — 一个教学用 Raku 包管理器
#
# 命令：
#   install <模块> [约束] [--version=X] [--locked] [--dry]   安装模块及依赖
#   upgrade <模块名> [--dry]                                 升级到最新
#   uninstall <模块名>                                       卸载
#   list                                                     仓库可安装的包
#   installed                                                已安装
#   store                                                    查看本地存储
#   lock                                                     查看锁文件
#   verify                                                   校验已装包完整性
#
# 目录布局：
#   $RAKUPM_TARGET/
#     ├── store/<name>/<version>/    包存储（多版本共存）
#     ├── lib/                       模块搜索路径（激活版本）
#     ├── installed.json             已安装清单
#     └── raku-pm.lock               锁文件
#
# 设计上仿 zef 的分层架构：
#   bin/raku-pm (CLI) → RakuPM::Client (编排) → Resolver + Store + Installer + Lock

use lib $*PROGRAM.parent.parent.add('lib').Str;
use RakuPM::Client;

sub help-text() {
    q:to/HELP/;
用法：raku-pm <命令> [参数]

命令：
  install <模块> [约束] [--version=X] [--locked] [--no-test] [--dry]   安装模块及依赖
  install <git-url> [--locked] [--no-test] [--dry]                     从 git URL 安装叶子包
  search  <关键词>                                                    在生态里搜索发行版
  upgrade <模块名> [--dry]                                           升级到最新
  uninstall <模块名>                                                 卸载
  list                                                               列出仓库可安装的包
  installed                                                          列出已安装
  store                                                              查看本地存储
  lock                                                               查看锁文件
  verify                                                             校验已装包完整性

说明：
  install 默认从远程生态（RAKUPM_ECOSYSTEM，默认 https://360.zef.pm）
  按模块名解析、下载 tar 包、递归解析依赖，自底向上跑测试→构建→激活。
  依赖解析失败或测试不通过会中止（--no-test 跳过测试）。

环境变量：
  RAKUPM_ECOSYSTEM   远程生态索引地址      默认: https://360.zef.pm
  RAKUPM_REPO        本地仓库根（扫描其下 META.json）  默认: 当前目录
  RAKUPM_TARGET      安装目标根（store / lib / 锁文件） 默认: ~/.raku-pm
HELP
}

sub MAIN(*@args) {
    unless @args {
        print help-text();
        exit 0;
    }

    my $cmd = @args.shift;

    # 注：--help / -h 在 zef 生成的 wrapper 层就被 `*%` 命名参数拦截了（会走 Raku 默认 USAGE），
    # 传不到这里。所以也认 `help` 子命令与显式 `raku-pm --help-`（带尾巴不会被 wrapper 吃掉）。
    if $cmd eq 'help' | '?' {
        print help-text();
        exit 0;
    }

    my $repo-root = %*ENV<RAKUPM_REPO>   // '.';
    my $target    = (%*ENV<RAKUPM_TARGET> // ($*HOME ~ '/.raku-pm')).IO;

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

    my $client = RakuPM::Client.new(:repo-root($repo-root), :target($target));

    given $cmd {
        when 'install' {
            die "请指定要安装的模块名或 git URL" unless @positional;
            my $spec = @positional.shift;
            # git URL：远程叶子包模式（不解析依赖）
            if $spec ~~ /^ https? '://' / || $spec ~~ /^ 'git@' / || $spec ~~ /'.git' $/ {
                $client.install-from-git(
                    $spec,
                    :locked(?%opts<locked>),
                    :dry(?%opts<dry>),
                    :no-test(?%opts<no-test>),
                );
            }
            else {
                my $module = $spec;
                my $constraint = @positional.elems ?? @positional.join(' ') !! '';
                $client.install(
                    $module,
                    $constraint,
                    :version(%opts<version> ~~ Str ?? %opts<version> !! Str),
                    :locked(?%opts<locked>),
                    :dry(?%opts<dry>),
                    :no-test(?%opts<no-test>),
                );
            }
        }
        when 'upgrade' {
            die "请指定要升级的模块名" unless @positional;
            $client.upgrade(@positional[0], :dry(?%opts<dry>));
        }
        when 'search' {
            die "请指定搜索关键词" unless @positional;
            $client.search(@positional.join(' '));
        }
        when 'uninstall' {
            die "请指定要卸载的模块名" unless @positional;
            $client.uninstall(@positional[0]);
        }
        when 'list'      { $client.list-available; }
        when 'installed' { $client.list-installed; }
        when 'store'     { $client.show-store; }
        when 'lock'      { $client.show-lock; }
        when 'verify'    { $client.verify-all; }
        default          { die "未知命令 '$cmd'（试试 `raku-pm help`）"; }
    }
}
