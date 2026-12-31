# 安装参数与日常管理

[下载与首次安装](../README.md) · [完整模式示例](vps-install.example.json) · [轻量模式示例](vps-install.light.example.json)

## 安装前检查

- 请使用具备 root 权限的 Debian 13 主机。按[首页](../README.md)下载并校验脚本。首次打开主菜单时，脚本会通过 APT 补齐缺少的 Python 3、jq、curl 等基础依赖。其余软件按所选模式和组件安装。
- 两种模式均需 TCP 443。检查本机端口占用和云安全组，保留 SSH 管理入口，只开放需要的服务端口。脚本的 UFW 设置只影响本机。
- 完整模式需将域名解析到本机，确保公网 TCP 80 可达，以便 ACME 验证。若已有网站、证书或 DNS 服务，先核对端口和配置归属。完整模式一键部署包括 Nginx、证书、AdGuard Home 和 Bark。不需要全部服务时请使用自选组件。
- 轻量模式不安装 Nginx、ACME 或 Bark。默认使用公共 DNS，选装 AdGuard Home 时只在本机监听，管理面板为 `127.0.0.1:3000`，DNS 为 `127.0.0.1:53335`。

## 初装配置文件

配置文件可选。若要导入，先将对应示例复制到服务器，以 root 保存为 `/root/vps-install.json`，设为 0600。只能使用普通文件，不能使用软链接或硬链接。请替换示例中的域名和地址。向导会拒绝重复字段和未知字段。

| 字段 | 填写方法 |
| --- | --- |
| `mode` | `full` 或 `light`，省略时使用完整模式。 |
| `domain` | 完整模式必填，使用解析到本机的域名。 |
| `server_ip` | 轻量模式的客户端连接地址，支持 IPv4 和 IPv6。留空时从网卡识别，NAT 或多地址环境请手填公网 IP。 |
| `reality_target` | 轻量模式的外部目标主机名，不带协议、端口或路径，不可指回本机。 |
| `reality_targets` | 最多 16 个候选主机名，供手动选择。无人值守安装须明确设置 `reality_target`。 |
| `adguard_home` | 轻量模式是否安装本机 AdGuard Home，默认 `false`。 |
| `id`、`short_id`、`private_key` | 留空自动生成。沿用已有身份时请在安全环境内填写。 |
| `vision_port`、`reality_port`、`tls_port` | 独立端口，整数 0 表示关闭。完整模式默认依次为 7777、6666、5555。轻量模式默认只启用 6666，不支持 TLS XHTTP。 |
| `reality_path`、`tls_path` | 请求路径以 `/` 开头，TLS 路径还需以 `/` 结尾。 |
| `domain_strategy` | 出站解析策略可选 `ForceIPv4` 或 `UseIPv4`，默认为前者。 |
| `agh_password_hash` | 可选 bcrypt 摘要，成本 12。新建账号时留空会生成随机密码。请妥善保存初始凭据，取回后删除 `/etc/xray/manager/agh-initial.txt`。 |
| `bark_token` | 完整模式可选。初装时提供令牌会启用定时通知，留空则关闭。 |

轻量模式仅检查选中的目标。请确认站点允许此用途，且证书有效并支持 TLS 1.3、X25519 和 HTTP/2。握手或未通过认证的连接可能产生目标站点流量。

导入自选初装文件后，编辑草稿沿用该文件的候选列表。若选定主机解析出多个地址，脚本会先核对全部地址，再在 8 秒总时限内尝试连接。取消修改或内容未变时跳过网络验证。

新机在交互终端中执行 `bash /root/config_xray.sh --deploy` 会打开向导。非交互运行时会从固定路径读取初装文件并直接安装。已有部署优先读取 `/etc/xray/manager/settings.json`。修改初装文件不会自动改变现有部署。

## 常用操作

| 目标 | 菜单或命令 |
| --- | --- |
| 刷新组件状态和恢复点 | 主菜单按 R |
| 比较已保存参数和当前配置 | `bash /root/config_xray.sh --preview` |
| 诊断服务和相关组件 | `bash /root/config_xray.sh --check` |
| 查看维护时间和上次结果 | `bash /root/config_xray.sh --jobs` |
| 检查并更新管理脚本 | **5 → 8**，使用公开仓库的最新正式发行版 |
| 查看实时网速、均值和峰值 | `bash /root/config_xray.sh --speed` |
| 修改轻量模式的服务器 IP 或目标 | **2 → 3 → 6** 或 **2 → 3 → 7**，更新后重新导出客户端 |
| 修改每日维护项目和时间 | **5 → 3**，新建默认计划使用北京时间 03:15 |
| 创建备份、选择恢复点 | **6 → 1** 创建，**6 → 2** 恢复 |

本机备份未加密。请限制访问权限，另存一份加密的异机备份。迁移到新机后需重新核对 IP、目标和防火墙。

若卸载时提示维护计划缺失或冲突，请先在 **5 → 3** 核对，脚本不会自动重建其他任务。轻量模式下计划有效但 Xray 缺失时，备份、已启用的系统维护和巡检仍会运行。可在此菜单逐项关闭 Xray 和 Geo 的维护开关。

命令行只设置时间（如 `--schedule 03:15`）时，发现独立续期或系统维护任务会保留原计划并退出。请用 **5 → 3 → 2** 核对需要保留的项目，或在命令的时间后明确列出全部项目。恢复系统设置时，即使只有其他组件发生变化，也会核对原计划和组件依赖。单独恢复备份策略不改动计划。

轻量模式重装时，已临时停止的 AdGuard Home 会保持停止。如果新配置必须使用本机 DNS，请先启动服务或调整分流。启动时 DNS 查询和重试间隔共用 12 秒，每次查询最多 3 秒。

巡检会优先验证与本机分流规则匹配的目标，最多抽查两个具体域名。若只有规则表达式或没有对应的具体域名，`? 分流待核对` 表示本机 DNS 有应答，仍需用实际域名在 **3 → 2** 做解析检测。该项不计入通过数。

## 切换部署模式

**1 → 1 → 4** 进入切换向导。输入 `SWITCH` 确认后，脚本先创建手动恢复点。切换可能中断连接，建议安排维护窗口，确认可以通过云控制台恢复访问。

- 完整转轻量会移除受管站点、Nginx、ACME 和 Bark 后端，停用相关维护与推送。已有受管 AdGuard Home 改为本机监听。
- 如果 Xray 依赖切换后会失效的 AdGuard Home 地址或端口，先在 **2 → 3 → 5** 调整 DNS 规则，再执行切换。切换完成后可改用 `127.0.0.1:53335`。
- 轻量转完整需准备自有域名和 TCP 80。脚本加入网站和证书检查，可选安装 AdGuard Home 和 Bark。
- 手动关闭的独立 TLS 入口往返切换后保持关闭。旧版轻量配置没有保存停用来源，升级前请核对端口预览。

两种模式的 Xray 备份不能直接跨模式覆盖。软件包和服务变更可能需要手动恢复。切换完成后请重新巡检并导出客户端。

## 更新管理脚本

首页组件状态和 `--help` 显示当前脚本版本。版本号由主版本和构建内容摘要的前 12 位组成，打开菜单无需联网。更新会核对完整 SHA-256。

完整和轻量模式均可在 **5 → 8** 检查 [公开仓库的最新正式发行版](https://github.com/terrytyc/vps-manager-public/releases/latest)。每日维护不自动更新管理脚本。也可用 root 运行以下命令。

| 操作 | 命令 |
| --- | --- |
| 只检查 | `bash /root/config_xray.sh --check-update` |
| 检查并确认更新 | `bash /root/config_xray.sh --update-script` |

更新前会核对 SHA-256 和脚本语法。无需更新时不会备份或替换。确认后先将旧脚本备份到 `/root/bak/`，再原子替换 `/root/config_xray.sh`。已启用的安全防护会同步并检查。更新保留初装文件、已有配置及部署模式，以后新建配置时使用公开版默认值。完成后请重新打开脚本。

旧版尚无更新入口时，确认没有安装或维护任务正在运行，备份旧脚本及配置后手工更新。

1. 在空目录中下载同一版本的 [脚本](https://github.com/terrytyc/vps-manager-public/releases/latest/download/config_xray.sh) 和 [校验文件](https://github.com/terrytyc/vps-manager-public/releases/latest/download/config_xray.sh.sha256)。运行 `sha256sum -c --strict config_xray.sh.sha256 && bash -n config_xray.sh`，失败时停止。也可按首页说明从源码构建。
2. 将新脚本暂存到 `/root` 下，设置 root 所有、权限 0700，再原子替换 `/root/config_xray.sh`。仅更换脚本，保留初装文件和已有配置，无需重新部署或切换模式。
3. 若已启用安全防护，依次运行 `bash /root/config_xray.sh --guard sync` 和 `bash /root/config_xray.sh --guard check`。最后用 `bash /root/config_xray.sh --health` 和 `bash /root/config_xray.sh --preview` 核对服务和配置。
