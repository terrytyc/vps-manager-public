# VPS Manager

面向 Debian 13 单机的中文终端管理工具。通过菜单部署和维护 Xray、Geo 规则库、防火墙、每日任务和本机备份。有自己的域名时，还能管理网站、证书、AdGuard Home 和 Bark。

## 下载最新版

公开源码更新后，GitHub Releases 会自动发布 [单文件脚本](https://github.com/terrytyc/vps-manager-public/releases/latest/download/config_xray.sh) 和 [SHA-256 校验文件](https://github.com/terrytyc/vps-manager-public/releases/latest/download/config_xray.sh.sha256)。**首次安装请直接用下一节的校验命令。** 若只下载脚本，在空目录中运行下列命令。

```bash
wget -nc https://github.com/terrytyc/vps-manager-public/releases/latest/download/config_xray.sh
```

## 新机安装（推荐校验后运行）

在启用 systemd 的 Debian 13（x86_64 或 arm64）上，以 root 在 Bash 中复制运行下面整段命令。服务器需能访问 GitHub 和系统软件源。若缺少 wget 或 CA 证书，先执行 `apt-get update && apt-get install -y wget ca-certificates`。

```bash
(
  set -eu
  umask 077
  dst=/root/config_xray.sh
  if [[ -e $dst || -L $dst ]]; then
    echo '目标已存在，未覆盖。更新请参考管理指南。' >&2
    exit 1
  fi
  tmp=$(mktemp -d /root/.vps-manager.XXXXXXXX)
  trap 'rm -rf -- "$tmp"' EXIT
  cd "$tmp"
  url=https://github.com/terrytyc/vps-manager-public/releases/latest/download/config_xray.sh
  wget -O config_xray.sh "$url"
  wget -O config_xray.sh.sha256 "$url.sha256"
  test -s config_xray.sh
  sha256sum -c --strict config_xray.sh.sha256
  bash -n config_xray.sh
  chmod 0700 config_xray.sh
  ln -T config_xray.sh "$dst"
  rm config_xray.sh
  cd /root
  bash "$dst"
)
```

下载、校验或语法检查失败时会停止，不会安装或运行脚本。若刚好遇到版本切换，请重试整段命令。只从你信任的仓库获取脚本。

新机首次以 root 打开主菜单时，脚本会通过 APT 自动补齐缺少的 Python 3、jq、curl 等基础依赖。其余软件按所选模式和组件安装。

## 选择部署模式

| 你具备的条件 | 推荐模式 | 默认入口 |
| --- | --- | --- |
| 自有域名已解析到 VPS，公网可访问 TCP 80 | **完整模式** | TCP 443 共享网站、Vision、REALITY XHTTP 和 TLS XHTTP。可另开独立端口。 |
| 有 VPS 公网 IP 和一个获准使用的外部 HTTPS 目标 | **轻量模式** | TCP 443 仅用于 Vision，随机独立端口用于 REALITY XHTTP。无需本机网站或证书。 |

轻量模式的客户端连接 VPS 的 IP。目标站点须由你管理或明确授权用于此用途，且支持 TLS 1.3、X25519 和 HTTP/2。详见[安装参数与模式切换](manager/README.md)。

安装可能变更防火墙、服务、系统参数和计划任务。**先备份数据，确认云控制台可用，并保留当前 SSH 会话。** 已安装的服务器请参阅[更新管理脚本](manager/README.md#更新管理脚本)。

1. 进入 **1 → 1 → 1** 一键部署，或进入 **1 → 1 → 3** 自选组件。
2. 选择模式。初次使用默认选中“随机生成身份、密钥、端口和路径”，按提示填写地址。也可手填，或按 [完整模式](manager/vps-install.example.json) 或 [轻量模式](manager/vps-install.light.example.json) 的示例准备配置文件。
3. 核对预览中的服务、端口和维护计划，再确认安装。启用系统更新后，维护任务可能重启整机。

## 验证

安装后以 root 运行。巡检会刷新主菜单缓存，不会升级组件或发送推送。

```bash
bash /root/config_xray.sh --status
bash /root/config_xray.sh --health
bash /root/config_xray.sh --audit
```

再次打开菜单，进入 **2 → 2** 导出链接和二维码，默认使用标准 VLESS。按 **A** 可切换到小火箭专用格式。退出该页后重新进入会恢复默认格式。

二维码每页显示一个。按 **↑↓** 翻页，**D** 切换链接，**Esc** 返回。若窗口太小，按提示放大终端或缩小字号。等待扫码时其他管理操作仍可执行，配置有变时请重新导出。

链接、二维码、初装配置和备份都可能包含凭据，切勿上传至公开仓库或问题讨论区。

## 从源码构建（可选）

在 Linux 上准备 Git、Bash 和 Python 3.11 或更高版本。以普通用户运行下列命令。克隆完成后，构建无需联网或个人配置。

```bash
git clone https://github.com/terrytyc/vps-manager-public.git
cd vps-manager-public
python3 -B manager/build.py
bash -n manager/dist/config_xray.sh
bash manager/dist/config_xray.sh --help
```

构建器会打印 SHA-256 摘要。部署时只需传输生成的 `manager/dist/config_xray.sh`。首次安装时，确认 `/root/config_xray.sh` 不存在，再将生成文件放到该路径，设为 root 所有、权限 0700，运行 `bash /root/config_xray.sh`。

## 开发与发布

本仓库直接维护源码、测试和发行工作流。使用 Linux 普通用户，在仓库根目录运行以下离线检查。需要 Bash、Python 3.11 或更高版本、PyYAML、jq、OpenSSL 和常用 GNU 工具。

```bash
python3 -IB manager/tests/cloud-check.py
for test in install-links restore-links solo-links maintenance-feedback guard-integration; do
  bash "manager/tests/$test.sh" || exit 1
done
```

上述检查使用临时目录和模拟服务。不要批量执行整个测试目录。标记为实机、网络隔离或破坏性的用例需要单独准备实验机，部分会修改服务或卸载组件。

[验证和发布](.github/workflows/release.yml) 在拉取请求和主分支上运行离线检查。只有主分支的当前提交通过检查后才会生成正式发行版。标签使用 `public-` 加提交号前 12 位，安装脚本版本取决于实际构建内容。仅文档或测试更新时，发布标签可以变化，脚本版本保持不变。

更多操作见[管理指南](manager/README.md)。项目采用 [MIT 许可证](LICENSE)。各项外部组件遵循各自的许可证。
