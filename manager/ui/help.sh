usage() {
    local UI_LABEL_WIDTH=12
    printf '用法  bash /root/config_xray.sh [--verbose] [选项]\n'
    ui_row '管理脚本' "$SCRIPT_VERSION"
    ui_row 不带参数 '↑↓ 移动，回车选择，数字直达，Esc 或 0 返回或退出'
    ui_row 主菜单 '按 R 后台刷新组件和恢复点，更新时间按北京时间显示'
    ui_row --verbose '输出详细检查日志'

    ui_title 菜单路径
    ui_row 安装卸载 '安装与重装 1 → 1  组件路径 1 → 2  卸载 1 → 3'
    ui_row 部署模式 '1 → 1 → 4  切换完整与轻量模式。轻量版用公网 IP 和授权的 TLS 目标'
    ui_row 轻量配置 '2 → 3 → 6 修改服务器 IP，2 → 3 → 7 修改 REALITY 目标'
    ui_row Xray '客户端 2 → 2  身份与密钥 2 → 3 → 4  分流 2 → 3 → 5'
    ui_row 导出格式 '默认标准 VLESS，2 → 2 → A 切换小火箭'
    ui_row 二维码 '↑↓ 翻页，D 切换链接，Esc 返回。窗口过小时请放大或缩小字号'
    ui_row Vision '2 → 2 → 9  允许目标 UDP 443 时，Vision 使用标准 VLESS'
    ui_row DNS '登录方式 3 → 1  检测 3 → 2  账号 3 → 4  参数 3 → 6  订阅 3 → 7'
    ui_row 站点 'Nginx 4 → 1  ACME 4 → 4  Bark 4 → 5'
    ui_row 维护 '手动更新 5 → 2  计划 5 → 3  调优 5 → 4  通知 5 → 7'
    ui_row 脚本更新 '5 → 8  从公开仓库检查并更新管理脚本'
    ui_row 备份恢复 '创建 6 → 1  恢复 6 → 2  管理 6 → 3  策略 6 → 4  导出初装配置 6 → 5'

    ui_row 安全 '监控、封禁、白名单、登录通知 7'
    ui_title 命令
    UI_LABEL_WIDTH=21
@@{usage}
    printf '  --schedule 可用 all、none 或 os,agh,xray,geo,acme,bark 的组合\n'
    printf '  只改时间不会接管独立任务。指定项目会替换原计划，请列全要保留的项目。\n'
    printf '  --guard status 查看状态，--guard off 停用，--guard unban IP 解封\n'
    printf '  组件用空格分隔，可选 xray nginx acme agh bark system\n'
    printf '  本机备份不加密。自动备份策略请在 6 → 4 设置。\n'
}
