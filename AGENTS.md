# Mihomo 更新脚本维护指南

生产入口是 `update-mihomo.sh`，部署和人工恢复步骤见 [使用说明](使用说明.md)。目标是 Debian LXC、Linux x86_64、Bash 4.4+、systemd 和已运行的 root Mihomo 服务。运行依赖包括 curl、CA 证书、Python 3、gzip、GNU coreutils 和 util-linux。本项目直接分发脚本，没有依赖锁文件或编译步骤。

## 在 Windows 验证改动

从项目根目录运行以下 PowerShell 命令。夹具使用 Windows Python 3.10+ 标准库、Git for Windows 自带的 Bash 和支持硬链接的本地文件系统。可用 `GIT_BASH` 指定 bash.exe 的完整路径。静态检查使用 ShellCheck 0.11.0，可从[官方发布页](https://github.com/koalaman/shellcheck/releases/tag/v0.11.0)获取 Windows 版本，解压并将可执行文件放在 `work/shellcheck.exe`。

```powershell
$gitRoot = Split-Path (Split-Path (Get-Command git.exe).Source)
$gitBash = if ($env:GIT_BASH) { $env:GIT_BASH } else { Join-Path $gitRoot 'bin\bash.exe' }
& $gitBash -n update-mihomo.sh
& $gitBash update-mihomo.sh --help
.\work\shellcheck.exe --severity=style update-mihomo.sh
python -B work/test_updater.py
```

每条命令的成功退出码为 0。单独复查一个场景可运行 `python -B work/test_updater.py sleep_fail`。场景名见 `work/test_cases.py`。`work/test_updater.py` 每次重建所选场景目录；全量结果在 `work/logic-tests/`，指定场景或设置 `TEST_SCRIPT` 的结果在 `work/logic-tests-selected/`。要保留已有测试现场，可将入口脚本、测试驱动和场景清单按原目录结构复制到空目录再运行。并发测试使用各自的副本。

## 交付校验

完成全量测试后，运行 `python -B work/finalize_review.py` 核对场景集合和实测脚本，并更新测试报告中的当前脚本摘要与根目录 `SHA256SUMS`。若测试在独立副本完成，用 `--results-dir <副本中的work/logic-tests目录>` 指定证据。随后从根目录用 Git Bash 再核对交付文件。

```powershell
& $gitBash -c 'PATH=/usr/bin:/bin sha256sum -c SHA256SUMS'
```

脚本使用 UTF-8 无 BOM、LF 和中文说明性注释。`work/update-mihomo.before.sh` 和 `work/baseline-regression-results.json` 是 2026-10-28 修复前的历史基线。历史场景的失败是复查证据。

## 生产边界

日常验证使用离线夹具，模拟 GitHub、systemd、身份、锁和等待。直接在容器内以 root 运行更新入口会下载程序、替换二进制并可能重启服务。涉及这一路径的实测应使用获准的 Debian LXC。真实挂载、锁竞争、稳定观察时长和 systemd 恢复仍需在目标环境验证。修改事务逻辑时，保留官方摘要检查、持久备份、回滚和恢复失败时的诊断材料。
