# VPS Manager

面向 Debian 13 单机的中文终端管理工具。通过菜单部署和维护 Xray、Geo 规则库、防火墙、每日任务和本机备份。有自有域名时，还能管理网站、证书、AdGuard Home 和 Bark。

## 选择部署模式

| 你具备的条件 | 推荐模式 | 默认入口 |
| --- | --- | --- |
| 自有域名已解析到 VPS，公网可访问 TCP 80 | **完整模式** | TCP 443 共享网站、Vision、REALITY XHTTP 和 TLS XHTTP。可另开独立端口。 |
| 有 VPS 公网 IP 和一个获准使用的外部 HTTPS 目标 | **轻量模式** | TCP 443 仅用于 Vision，TCP 6666 用于 REALITY XHTTP。无需本机网站或证书。 |

轻量模式的客户端连接 VPS 的 IP。目标站点须由你管理或明确授权用于此用途，且支持 TLS 1.3、X25519 和 HTTP/2。详见[安装参数与模式切换](manager/README.md)。

## 构建

在 Linux 上准备 Git、Bash 和 Python 3.11 或更高版本。以普通用户运行下列命令。克隆完成后，构建无需联网或个人配置。

```bash
git clone https://github.com/terrytyc/vps-manager-public.git
cd vps-manager-public
python3 -B manager/build.py
bash -n manager/dist/config_xray.sh
bash manager/dist/config_xray.sh --help
```

构建器会打印 SHA-256 摘要。部署时只需传输生成的 `manager/dist/config_xray.sh`。请从你信任的版本重新构建，避免执行来源不明的脚本。

## 首次安装

推荐使用全新的 Debian 13（x86_64 或 arm64），启用 systemd。服务器需能访问软件源和组件发布站点。安装会下载程序，可能变更防火墙、服务、系统参数和计划任务。**先备份已有数据，确认云控制台可用，并保留当前 SSH 会话。**

将生成文件上传到 VPS，暂存为 `/root/config_xray.new`。仅在首次安装时，以 root 运行下列命令。

```bash
test ! -e /root/config_xray.sh &&
  install -m 0700 /root/config_xray.new /root/config_xray.sh &&
  bash /root/config_xray.sh
```

1. 进入 **1 → 1 → 1** 一键部署，或进入 **1 → 1 → 3** 自选组件。
2. 选择模式。初次使用可选“随机生成身份与密钥”，按提示填写地址。也可手填，或按 [完整模式](manager/vps-install.example.json) 或 [轻量模式](manager/vps-install.light.example.json) 的示例准备配置文件。
3. 核对预览中的服务、端口和维护计划，再确认安装。启用系统更新后，维护任务可能重启整机。

## 验证

安装后以 root 运行。巡检会刷新主菜单缓存，不会升级组件或发送推送。

```bash
bash /root/config_xray.sh --status
bash /root/config_xray.sh --health
bash /root/config_xray.sh --audit
```

再次打开菜单，进入 **2 → 2** 导出客户端配置。链接、二维码、初装配置和备份都可能包含凭据，切勿上传至公开仓库或问题讨论区。

更多操作见[管理指南](manager/README.md)。项目采用 [MIT 许可证](LICENSE)。各项外部组件遵循各自的许可证。
