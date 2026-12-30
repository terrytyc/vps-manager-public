# 只读路径页。仅显示受管路径和必要的 systemd 属性，不展开启动参数或配置正文。
component_path_row() {
    local label=$1 path=$2 kind=${3:-file} hint=${4:-}
    if [[ $path != /* || $path == *[[:cntrl:]]* ]]; then
        ui_row "$label" '未检测到'
        return
    fi
    if [[ $kind == dir ]]; then
        [[ -d $path ]] || hint='目录不存在'
    elif [[ ! -f $path ]]; then
        hint='文件不存在'
    elif [[ $kind == bin && ! -x $path ]]; then
        hint='不可执行'
    fi
    ui_row "$label" "$path" "$hint"
}

component_agh_logs() {
    local wd=$1 result label value
    if [[ ! -f $AGH_CONF ]] || ! result=$(python3 -I - "$AGH_CONF" "$wd" 2>/dev/null <<'PY'
@@file tools/component_agh_logs.py
PY
    ); then
        ui_row 日志配置 '未核实'
        return
    fi
    while IFS=$'\t' read -r label value; do
        if [[ $value == /* ]]; then component_path_row "$label" "$value"
        else ui_row "$label" "$value"; fi
    done <<<"$result"
}

component_paths_ui() {
    local UI_LABEL_WIDTH=10 unit ver='' item label path light=0
    if light_installed; then light=1; fi
    ui_title Xray
    ui_row 服务状态 "$(service_badge xray)"
    if [[ -f $XRAY && -x $XRAY ]]; then
        ver=$("$XRAY" version 2>/dev/null | awk 'NR==1 && $1=="Xray" {print $2}') || ver=''
        [[ $ver =~ ^v?[0-9]+([.][0-9]+){2}([-+][a-zA-Z0-9.-]+)?$ ]] || ver='无法识别'
        ui_row 版本 "$ver"
    fi
    component_path_row 程序 "$XRAY" bin
    component_path_row 配置目录 "$CONF" dir
    component_path_row 管理参数 "$STATE_DIR/settings.json"
    component_path_row 'Geo 数据' "$SHARE" dir
    if [[ -f $CONF/00_log.json ]]; then
        for item in access error; do
            if [[ $item == access ]]; then label=访问日志; else label=错误日志; fi
            path=$(jq -er --arg k "$item" '.log[$k] | strings | select(test("[[:cntrl:]]") | not)' "$CONF/00_log.json" 2>/dev/null) || path=''
            case $path in
                none) ui_row "$label" 已关闭 ;;
                /*) component_path_row "$label" "$path" ;;
                *) ui_row "$label" 未核实 ;;
            esac
        done
    else
        component_path_row 日志目录 "$LOGDIR" dir '缺少日志配置'
    fi
    unit=$(systemctl show -p FragmentPath --value xray 2>/dev/null) || unit=''
    if [[ -n $unit ]]; then component_path_row 服务单元 "$unit"
    else component_path_row 服务单元 "$UNIT" file 'systemd 未确认'; fi

    if ((!light)); then component_nginx_paths; fi
    if ((!light)) || patrol_agh_expected; then component_agh_paths; fi
    if ((!light)); then component_bark_paths; fi
}
component_nginx_paths() {
    local bin unit ver
    ui_title Nginx
    ui_row 服务状态 "$(service_badge nginx)"
    bin=$(type -P nginx) || bin=''
    if [[ -n $bin ]]; then
        ver=$("$bin" -v 2>&1) || ver=''
        if [[ $ver =~ nginx/([0-9]+[.][0-9]+[.][0-9]+) ]]; then
            ui_row 版本 "${BASH_REMATCH[1]}"
        else ui_row 版本 '无法识别'; fi
        component_path_row 程序 "$bin" bin
    else ui_row 程序 '未检测到 nginx'; fi
    component_path_row 主配置 "$NG_MAIN"
    component_path_row 代理站点 "$SITE"
    component_path_row Bark站点 "$BARK_SITE"
    component_path_row 证书目录 "$CERT_DIR" dir
    component_path_row 日志目录 /var/log/nginx dir
    unit=$(systemctl show -p FragmentPath --value nginx 2>/dev/null) || unit=''
    component_path_row 服务单元 "$unit"
    component_path_row 单元覆盖 "${UNIT%/*}/nginx.service.d/override.conf"

}
component_agh_paths() {
    local wd unit
    ui_title 'AdGuard Home'
    ui_row 服务状态 "$(service_badge AdGuardHome)"
    if [[ -f $AGH_BIN && -x $AGH_BIN ]]; then agh_show_version "$AGH_BIN"; fi
    component_path_row 程序 "$AGH_BIN" bin
    component_path_row 配置文件 "$AGH_CONF"
    wd=$(systemctl show -p WorkingDirectory --value AdGuardHome 2>/dev/null) || wd=''
    if [[ $wd == "$AGH_WORK" ]]; then component_path_row 工作目录 "$AGH_WORK" dir
    else
        component_path_row 工作目录 "$AGH_WORK" dir '受管路径'
        component_path_row 单元目录 "$wd" dir '与受管路径不一致'
    fi
    component_path_row 数据目录 "$AGH_WORK/data" dir
    component_path_row 过滤规则 "$AGH_WORK/data/filters" dir
    component_agh_logs "$AGH_WORK"
    unit=$(systemctl show -p FragmentPath --value AdGuardHome 2>/dev/null) || unit=''
    if [[ -n $unit ]]; then component_path_row 服务单元 "$unit"
    else component_path_row 服务单元 "$AGH_UNIT" file 'systemd 未确认'; fi

}
component_bark_paths() {
    ui_title 'Bark'
    ui_row 服务状态 "$(service_badge "$BARK_SERVICE")"
    if [[ -x $BARK_BIN ]]; then ui_row 版本 "$(bark_version 2>/dev/null || printf 未识别)"; fi
    component_path_row 程序 "$BARK_BIN" bin
    component_path_row 服务单元 "$BARK_UNIT"
    component_path_row 数据目录 "$BARK_DATA" dir
    component_path_row 注册库 "$BARK_DATA/bark.db"
    ui_row 运行日志 "journalctl -u $BARK_SERVICE"
}
