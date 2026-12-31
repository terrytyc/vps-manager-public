# shellcheck shell=bash
# 所有入口均通过同一份随脚本交付的防护后端。防护进程不持有维护锁。
# 菜单和整机操作已在外层安排备份，调用引擎时不重复进入命令行提交逻辑。
guard_call() ( guard_dispatch "$@" </dev/null )
# 单独执行 --guard 时可能没有安装 jq。停用、卸载和只读命令不依赖固定入口。
guard_policy_matches() {
    [[ -f $1 && ! -L $1 ]] || return 1
    python3 -I -B -c 'import json, sys
try:
    sys.exit(0 if json.load(sys.stdin)["installed"] is (sys.argv[1] == "true") else 1)
except (ValueError, KeyError, TypeError):
    sys.exit(1)' "$2" <"$1"
}
guard_dispatch() {
    local op='' phase=commit
    if (($#==1)); then op=$1
    elif (($#==2)) && [[ $1 == preview ]]; then op=$2; phase=preview; fi
    case $op in
        install|observe|enable) need python3; stack_pin_script "$phase" || return 1 ;;
        sync) if guard_policy_matches "$STATE_DIR/security.json" true; then
                  stack_pin_script "$phase" || return 1
              fi ;;
    esac
    vps_engine guard "$@"
}
# 只有持久化变更需要系统恢复点。临时封禁替换永久记录时同样备份。
guard_before() {
    local data=$1 scope=save
    shift
    case $1 in
        ban|unban|unban-all)
            case ${3:-} in permanent|forever|永久|0) ;;
                *)
                    if [[ -z $data ]]; then data=$(guard_call status --json) || return 1; fi
                    scope=$(python3 -I -B -c '
import ipaddress, json, sys
bans=json.load(sys.stdin)["config"]["permanent"]
if sys.argv[1]=="unban-all":
    save=bool(bans)
else:
    addr=ipaddress.ip_address(sys.argv[2])
    save=str(getattr(addr, "ipv4_mapped", None) or addr) in bans
print("save" if save else "skip")' "$@" <<<"$data") || return 1
                    ;;
            esac ;;
    esac
    if [[ $scope == save ]]; then
        cb_before edit system || {
            case $1 in
                off|unban|unban-all) log '未能备份，继续执行紧急停用或解封。' ;;
                *) return 1 ;;
            esac
        }
    fi
}
guard_cli() {
    local result
    case ${1:-} in
        set|allow|ban|observe|enable|install|uninstall|off|unban|unban-all) ;;
        *) guard_dispatch "$@"; return ;;
    esac
    # 缺少策略的新机无旧设置可保存。只读、自检、服务启动与部署 sync 也不触发备份。
    if [[ ! -f $STATE_DIR/security.json ]]; then guard_dispatch "$@"; return; fi
    if [[ $1 == off || $1 == unban || $1 == unban-all ]]; then
        # 紧急入口不能依赖备份、管理锁或防护进程可用。
        ( cli_work && lock_manager urgent && guard_before '' "$@" ) ||
            log '备份预检未完成，继续执行紧急停用或解封。'
        guard_dispatch "$@"
        return
    fi
    cli_work
    lock_manager write defer
    result=$(guard_call preview "$@") || return 1
    case $result in
        same) log '安全防护已核对'; return 0 ;;
        change)
            if declare -F overview_note_action >/dev/null; then overview_note_action write; fi
            guard_before '' "$@" || return 1 ;;
        *) die '防护操作预检失败' ;;
    esac
    guard_call "$@"
}
guard_present() {
    [[ -e $STATE_DIR/security.json || -L $STATE_DIR/security.json ||
       -e /etc/systemd/system/vps-guard.service || -L /etc/systemd/system/vps-guard.service ]]
}

# 整机卸载也会把防护标为未安装。仅此时允许用本次初装策略重新部署。
# 单独关闭、卸载或后来重新启用的防护一律保留。
guard_keep_policy() {
    guard_present || return 1
    [[ -f $STATE_DIR/uninstalled.json && ! -L $STATE_DIR/uninstalled.json ]] || return 0
    ! guard_policy_matches "$STATE_DIR/security.json" false
}

# 读取草稿只核对字段。选定组件后才检查当前机器实际需要的日志。
profile_security_label() {
    if [[ -z ${INITIAL_SECURITY:-} ]]; then printf '%s\n' '仅观察'; return 0; fi
    vps_engine guard-profile label <<<"$INITIAL_SECURITY"
}
profile_security_validate() {
    profile_security_label >/dev/null
}
profile_security_preflight() {
    [[ ${INITIAL_READY:-0} == 1 && -n ${INITIAL_SECURITY:-} ]] || return 0
    if guard_keep_policy; then return 0; fi
    vps_engine guard-profile preflight "${MODE:-full}" <<<"$INITIAL_SECURITY"
}
profile_security_json() {
    local file=$STATE_DIR/security.json
    if ! guard_present; then
        printf '%s\n' '{"installed":false,"mode":"off"}'
        return 0
    fi
    [[ -f $file && ! -L $file ]] || return 1
    vps_engine guard-profile export <"$file"
}

# 由整机安装、恢复、卸载流程调用。调用方负责备份及持有管理锁。
guard_setup() {
    local label
    if guard_keep_policy; then
        [[ -f $STATE_DIR/security.json && ! -L $STATE_DIR/security.json ]] ||
            { log '已有防护服务但缺少有效策略，未接管。'; return 1; }
        guard_restore
        return
    fi
    if [[ ${INITIAL_READY:-0} == 1 && -n ${INITIAL_SECURITY:-} ]]; then
        label=$(profile_security_label) || return 1
        log "按初装配置设置安全防护，$label。"
        if [[ $label != 未安装 ]]; then stack_pin_script || return 1; fi
        vps_engine guard-profile setup <<<"$INITIAL_SECURITY" && guard_health
        return
    fi
    log '安装安全防护，首次仅监控，不拦截流量。'
    guard_call observe && guard_health
}
guard_validate() {
    [[ -e $1 || -L $1 ]] || return 0
    [[ -f $1 && ! -L $1 ]] && guard_call validate "$1" || return 1
    if guard_policy_matches "$1" true; then stack_pin_script preview; fi
}
guard_restore() {
    [[ -e $STATE_DIR/security.json || -L $STATE_DIR/security.json ]] || return 0
    guard_call sync && guard_health
}
guard_uninstall() {
    guard_present || return 0
    guard_call uninstall
}
guard_health() {
    guard_present || return 0
    local output line
    output=$(guard_call check) || { log '安全防护异常，请在 7 → 8 核对。'; return 1; }
    # 向巡检和维护汇总传递提示，不把具体的白名单域名发到设备上。
    while IFS= read -r line; do
        case $line in
            暂未解析白名单域名*) printf '%s\n' '提示 白名单域名解析异常，请在 7 → 4 核对' ;;
            请核对\ ADG*) printf '提示 %s\n' "$line" ;;
        esac
    done <<<"$output"
}

# 安全事件独立于每日维护通知。监控进程已按事件类型和对应开关筛选。
# 使用标准输入传递消息，不将令牌放到命令参数、环境变量和日志中。
guard_notify() (
    set +x
    if light_installed; then return 75; fi
    # shellcheck disable=SC2034  # notify_read 和 notify_push 共用的局部凭据。
    local bn_enabled bn_custom bn_token bn_use_default payload title body
    payload=$(jq -ces '
        select(length==1) | .[0] |
        select((.title | type=="string" and length>0 and length<=128 and
                (test("[[:cntrl:]]")|not)) and
               (.body | type=="string" and length>0 and length<=1500 and
                (gsub("\n";"") | test("[[:cntrl:]]")|not))) |
        {title,body}
    ') || return 1
    notify_read || return 1
    # 未投递不计入登录通知的去重时间。
    if [[ -z $bn_token ]] || notify_default_skipped || service_paused "$BARK_SERVICE"; then return 75; fi
    title=$(jq -er '.title' <<<"$payload") || return 1
    body=$(jq -er '.body' <<<"$payload") || return 1
    notify_push "$title" "$body"
)
