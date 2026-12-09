# Mihomo 二进制更新脚本

在 Debian LXC（x86_64）中，将由 systemd 管理的 Mihomo 更新到官方最新稳定版。脚本校验 SHA256 并测试现有配置，备份旧程序后再替换；重启或健康检查失败时会尝试回滚。

默认服务为 `mihomo.service`，需已由 root 以 `/usr/local/bin/mihomo -d /etc/mihomo` 启动。在容器内以 root 身份打开 Bash，执行以下命令：

```bash
bash <(curl -sL https://gist.githubusercontent.com/chirophy/aa56079ede516e035b7fdcbb1264506d/raw/)
```

已是最新版时直接退出；实际升级时，服务重启会短暂中断连接。

[依赖、自定义路径与手动恢复](使用说明.md) · [测试报告](测试报告.md)
