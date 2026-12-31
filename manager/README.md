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
| `last_vision_port`、`last_reality_port`、`last_tls_port` | 可选，记录独立入口停用前的端口号（1 至 65535）。导入时仍按当前端口设置启停。 |
| `tls_was_disabled` | 轻量模式可保留 `tls_path` 和 `last_tls_port`，供切回完整模式时使用。若此前手动关闭 TLS 独立入口，设为 `true` 可让它在切回后保持关闭，此时须提供 `last_tls_port`。 |
| `reality_path`、`tls_path` | 请求路径以 `/` 开头，TLS 路径还需以 `/` 结尾。 |
| `domain_strategy` | 出站解析策略可选 `ForceIPv4` 或 `UseIPv4`，默认为前者。 |
| `agh_password_hash` | 可选 bcrypt 摘要，成本 12。新建账号时留空会生成随机密码。请妥善保存初始凭据，取回后删除 `/etc/xray/manager/agh-initial.txt`。 |
| `bark_token`、`bark_enabled` | 完整模式可选。有令牌时默认启用定时通知，设为 `false` 可保留令牌并关闭定时通知。没有令牌不能设为 `true`。安全通知独立控制。旧版引用的默认设备缺少令牌时，导出的 `bark_enabled` 为 `false`。 |
| `adguard_dns` | 新建 AdGuard Home 时，`upstream_dns`、`bootstrap_dns`、`fallback_dns` 按列表顺序替换对应地址。省略的列表沿用模板，`{}` 沿用全部默认值，`fallback_dns` 设为 `[]` 可清空备用地址。修改草稿域名后，安装预览会按新域名检查上游是否指向 AdGuard Home 自身。 |
| `xray_dns` | Xray 管理参数中的 `dns` 对象。支持分流、`enabled: false` 的停用项、`localhost` 和主机名以点结尾的 DNS URL。`servers` 至少保留一个启用的通用 DNS。 |
| `security` | 可指定 `mode`（`observe` 仅观察、`enforce` 主动拦截、`off` 关闭）、`allow` 白名单、`rules` 规则和 `notify` 通知开关及去重。默认仅观察。设 `installed` 为 `false` 可不安装，模式只能关闭。历史封禁不导入。 |
| `maintenance` | `time` 是北京时间，省略用 `03:15`。`items` 可选 `os`、`agh`、`xray`、`geo`、`acme`、`bark`，省略时按模式和组件预选，空列表停用。停用 `acme` 后请自行安排证书续期。 |
| `tuning` | 初装时省略此项会按主机资源自动调优，`{}` 跳过。`{"base": true}` 只做 BBR、fq 等基础调优，保持原队列。指定 `queue_depth` 时一并启用基础调优，可选 4096、8192、16384、32768 或 65536。`tcp_max_mib` 可单独设置 TCP 缓冲上限，取 1 至 2047 的整数。保留主机更高上限。 |

轻量模式仅检查选中的目标。请确认站点允许此用途，且证书有效并支持 TLS 1.3、X25519 和 HTTP/2。握手或未通过认证的连接可能产生目标站点流量。

导入自选初装文件后，编辑草稿沿用该文件的候选列表。若选定主机解析出多个地址，脚本会先核对全部地址，再在 8 秒总时限内尝试连接。取消修改或内容未变时跳过网络验证。

新机在交互终端中执行 `bash /root/config_xray.sh --deploy` 会打开向导。非交互运行时会从固定路径读取初装文件并直接安装。已有部署优先读取 `/etc/xray/manager/settings.json`。修改初装文件不会自动改变现有部署。

### 初装中断后继续

代理参数写入后，如果证书、附加应用或系统设置还未完成，可回到 **1 → 1** 重新确认。一键部署和轻量模式也可以再次执行 `--deploy`。完整模式自选安装需从菜单复核选择，防止额外安装组件。已有账号、通知和计划仍优先。

脚本用管理目录下的 `initial.pending.json` 核对已发布参数并恢复上次选择。文件权限为 0600，可能含设备令牌和密码摘要，请勿分享。续装不会读取后来替换的初装文件。完成后自动删除进度文件。如果管理参数已改变，续装会停止。先核对改动，确定放弃原计划后再将进度文件移到受保护的位置。

### 导出当前部署配置

在 **6 → 5** 确认导出，或以 root 运行 `bash /root/config_xray.sh --export-profile`。脚本从本机已保存的受管设置生成独立的 `/root/vps-install.<UTC日期时间>.<随机标识>.json`，权限为 0600。通过初装校验后才发布文件，保留原来的 `/root/vps-install.json`。不显示私钥、密码摘要、设备令牌和 DNS 地址。

**旧 JSON 可以继续使用。** 所有扩展分组都可省略。完整模式只需 `domain`。省略身份或密钥会在新装时重新生成，旧客户端可能需要重新导入。文件上限 256 KiB，分组须为 JSON 对象。以下片段可加入原文件，仅调整备用 DNS、维护时间和防护策略。

```json
{
  "adguard_dns": {"fallback_dns": ["9.9.9.10", "149.112.112.10"]},
  "maintenance": {"time": "04:30"},
  "security": {"mode": "observe", "rules": {"ssh": {"limit": 5}}}
}
```

- 文件含明文私密配置。请加密保存到异机，勿上传到仓库。重装前核对域名或 IP、管理白名单、拦截模式、维护项目和硬件配额。换机时可删除 `tuning` 重新按资源计算。
- 在新服务器安装向导中选择读取配置文件，或将其作为 `/root/vps-install.json` 用于非交互初装。已有受管设置优先。自选安装只应用勾选的组件和系统选项。再次整机部署时，已跳过的调优项目保持不变。
- 轻量模式卸载 AdGuard Home 后，导出时标为未安装，省略保留在本机的账号摘要和上游设置。若 Xray 的通用 DNS 仅指向本机 AdGuard Home，或分流规则依赖它且禁用回退，请启用 `adguard_home` 或调整 `xray_dns`，否则无人值守初装会停止。
- 完整模式自选初装时，同时勾选 UFW 和新建维护计划才应用防护策略。启用日志监控规则前会检查所需日志。轻量模式不安装 Nginx，启用其监控规则前须已有可读的访问日志。
- 重新部署保留现有防护策略，包括主动关闭或单独卸载的状态。整机卸载后重新安装可应用导入的策略，未指定策略时默认仅观察。
- 导出覆盖上述受管参数。完整模式一键安装仍使用标准组件组合。只支持单个 `root` 管理员、成本 12 的 bcrypt 摘要及内联 DNS 列表。证书、网页文件、AdGuard Home 的订阅和历史数据、Bark 注册数据库、系统账号、SSH 与组网凭据需单独备份。需要恢复组件数据时请使用 **6 → 1** 创建备份。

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
