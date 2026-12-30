CB_SKIP=0
cb_root() { printf ''; }
# 证书包本身通过摘要校验后，还须能实际续用。只在临时目录检查，绝不执行归档程序。
cb_acme_candidate() (
    local scratch DOMAIN=''
    scratch=$(mktemp -d "${WORK:-/var/tmp}/cert-candidate.XXXXXXXX") || exit 1
    trap 'rm -rf -- "$scratch"' EXIT
    cb_storage unpack-cert "$1" "$scratch" "${@:2}" || exit 1
    if [[ ${2:-} == stack ]]; then
        stack_check_settings "$scratch$STATE_DIR/settings.json" || exit 1
        read_state "$scratch$STATE_DIR/settings.json" || exit 1
        cb_check_site "$scratch$SITE" || exit 1
    else
        DOMAIN=$(<"$scratch$CERT_DIR/.acme/active") || exit 1
    fi
    [[ $DOMAIN =~ ^[a-zA-Z0-9.-]+$ && $DOMAIN != *..* ]] || exit 1
    cb_svc_acme "$scratch$CERT_DIR" "$scratch${ACME%/*}"
)
# 自动副本独立轮换。保留最近可用的证书，以及同点的站点、代理和证书组合。
cb_rotate() {
    local candidates point kind cert='' stack=''
    candidates=$(cb_storage retention) || return 1
    if [[ $candidates == none ]]; then
        [[ -z ${2:-} ]] || { log '  备份清单已变化'; return 1; }
        return 0
    fi
    while read -r point kind; do
        [[ $point ]] || continue
        if [[ $kind == stack ]] && cb_acme_candidate "$point" stack >/dev/null 2>&1; then
            stack=$point
            cert=${cert:-$point}
            break
        fi
        if [[ ! $cert ]] && cb_acme_candidate "$point" >/dev/null 2>&1; then cert=$point; fi
    done <<<"$candidates"
    CB_KEEP_STACK=$stack CB_KEEP_CERT=$cert cb_storage "$@"
}
cb_engine() {
    case $1 in
        save)
            cb_storage "$@" || return 1
            # 手动备份不清理。恢复时要等所有步骤应用成功，避免删除本次来源。
            if [[ $2 != manual && $2 != restore ]]; then
                cb_rotate finish-restore || log '  旧备份未清理，请检查完整性。'
            fi
            return 0 ;;
        prune|finish-restore) cb_rotate "$@"; return ;;
        choices) ;;
        *) cb_storage "$@"; return ;;
    esac
    local row key point kind _
    cb_storage "$@" | while IFS= read -r row; do
        IFS=$'\t' read -r key point kind _ <<<"$row"
        if [[ $key == acme && $kind != skip ]] && ! cb_acme_candidate "$point" >/dev/null 2>&1; then
            if [[ ${2:-} == menu ]]; then printf 'acme\t%s\tskip\t证书或续期文件不可用\n' "$point"
            else log "  已跳过证书或续期文件不可用的备份 $point"; fi
            continue
        fi
        printf '%s\n' "$row"
    done
}
cb_storage() {
    local cb_home detached=0 job_rule='' weekly_rule='' legacy_rule='' agh_unit='' agh_legacy=''
    cb_home=$(cb_root) || return 1
    if [[ $1 == apply ]] && cb_xray_removed "$cb_home"; then detached=1; fi
    # 可恢复性和轮换使用与恢复预览相同的模板。独立的计划工具不加载站点模块。
    if declare -F render_job_rotation >/dev/null; then
        job_rule=$(render_job_rotation) || return 1
        weekly_rule=$(render_job_rotation weekly) || return 1
        legacy_rule=$(render_job_rotation legacy) || return 1
    fi
    case $1 in
        preview|recheck|apply|seed|seed-retained)
            if [[ " $* " == *' agh '* ]]; then
                agh_unit=$(agh_render_unit) || return 1
                agh_legacy=$(agh_render_unit legacy) || return 1
            fi ;;
    esac
    CB_AGH_UNIT=$agh_unit CB_AGH_LEGACY=$agh_legacy \
    CB_JOB_WEEKLY=$weekly_rule CB_JOB_LEGACY=$legacy_rule \
    CB_JOB_RULE=$job_rule CB_XRAY_REMOVED=$detached python3 -I - "$cb_home" "$@" <<'PY_COMPONENTS'
@@file tools/cb_storage.py
PY_COMPONENTS
}
cb_available() {
    if [[ ${2:-} != restore ]]; then cb_engine available "$@"; return; fi
    local scope retry=0
    scope=$(cb_engine available "$1" restore) || return 1
    if [[ $scope == 'retry: '* ]]; then retry=1; scope=${scope#retry: }; fi
    if [[ " $scope " == *' acme '* ]] && ! cb_acme_candidate "$1" >/dev/null 2>&1; then
        if ((retry)); then log '  上次选择的证书或续期文件不可用，已保留恢复进度。'; return 1; fi
        log "  已跳过证书或续期文件不可用的备份 $1"
        scope=" $scope "
        scope=${scope/ acme / }
        scope=${scope# }
        scope=${scope% }
    fi
    [[ $scope ]] || return 1
    if ((retry)) && [[ ${3:-} == menu ]]; then printf 'retry: '; fi
    printf '%s\n' "$scope"
}
cb_list() { cb_engine list; }
cb_cli_list() {
    cb_list | python3 -I -c '
import sys,json
for line in sys.stdin:
    x=json.loads(line)
    print(x["id"], x["kind"], " ".join(x["components"]), x["note"], sep="  ")
'
}
cb_cli_restore() {
    local id scope
    local -a selected=()
    if (($#==0)); then cb_ui_restore cli; return; fi
    id=$1; shift
    if (($#)); then selected=("$@")
    else
        scope=$(cb_available "$id" restore) || die '未找到该组件备份'
        read -r -a selected <<<"$scope"
    fi
    cb_restore "$id" "${selected[@]}"
}
cb_policy() { cb_engine policy; }
cb_policy_save() {
    ui_report
    lock_manager
    local current
    current=$(cb_policy) || die '无法读取自动备份策略'
    jq -e --argjson expected "$2" '.==$expected' <<<"$current" >/dev/null ||
        die '策略已被修改，请重新打开菜单'
    if jq -e --argjson next "$1" '.==$next' <<<"$current" >/dev/null; then log '  自动备份策略无变化。'; return 0; fi
    cb_before edit system || die '修改策略前备份失败，设置未更改'
    cb_engine policy-write "$1" "${2:-}" || die '策略未保存'
    log '  已保存自动备份策略。'
}
cb_verify() {
    cb_engine verify "$1" || die '恢复点校验失败'
    log '  清单、各组件 SHA-256 和解包内容校验通过。'
}
cb_details() { cb_engine details "$1"; }
cb_single_abandon() {
    ui_warn '只清除重试记录，不回滚已应用的更改。请核对服务状态。备份仍按原策略保留。'
    yesno '确认放弃本次重试并保留备份？' n || { ui_feedback '已保留恢复点和重试记录。'; return 0; }
    ui_report
    lock_manager
    cb_engine abandon-single "$1" "$2" || return 1
    log '  已清除单个恢复点的重试记录，备份已保留。'
}
cb_delete() {
    local id=$1 state
    cb_details "$id" || return 1
    state=$(cb_engine delete-state "$id") || return 1
    if [[ $state != none ]]; then
        ui_warn '该恢复点有未完成的恢复。删除后无法继续重试，已应用的更改将保留。'
        yesno '放弃本次恢复并继续删除？' n || { ui_feedback '已保留恢复点和重试记录。'; return 0; }
    fi
    ui_warn '删除后不可恢复。'
    yesno '确认删除此恢复点？' n || { ui_feedback '已取消删除。'; return 0; }
    ui_report
    lock_manager
    cb_engine delete "$id" "$state" || die '未能删除恢复点'
    log '  已删除选定的恢复点。'
}
cb_prune() {
    local plan
    plan=$(cb_engine prune) || die '无法核对清理列表'
    if [[ -z $plan ]]; then log '  没有需要清理的自动备份。'; ui_pause; return 0; fi
    ui_title '将清理以下自动备份中的过期组件'
    printf '%s\n' "$plan"
    yesno '确认清理？手动备份保持不变。' n || { ui_feedback '已取消清理，备份未修改。'; return 0; }
    ui_report
    lock_manager
    cb_engine prune "$plan" || die '清理未完成'
    log '  已清理过期组件。'
}
cb_sysinfo() {
    local at=none cb_ports='' status rows cb_fw_entries=''
    if [[ " $* " == *' system '* ]]; then
        if daily_is_scheduled; then
            at=$(xm_schedule_time "${daily_backup_mode:-}") || { log '  维护计划不明确，请核对任务。'; return 1; }
        else
            [[ $? == 1 ]] || return 1
            if [[ -f $STATE_DIR/daily.json ]]; then at=off; fi
        fi
        if command -v ufw >/dev/null; then
            status=$(LC_ALL=C ufw status numbered) || return 1
            if [[ $status == 'Status: active'* ]]; then
                # 旧清单只记录数字端口。保留该索引，另记协议及地址族，避免同号 TCP 掩盖 UDP 缺失。
                rows=$(ufw_list "$status") || return 1
                cb_ports=$(awk '$3==1{print int($2)}' <<<"$rows" | sort -nu | paste -sd, -) || return 1
                cb_fw_entries=$(awk '$3==1{printf "\"%s/%d\"\n",$2,$4}' <<<"$rows" | LC_ALL=C sort -u | paste -sd, -) || return 1
            elif [[ $status != 'Status: inactive'* ]]; then
                return 1
            fi
        fi
        printf '{"time":"%s","ports":[%s],"ufw":[%s]}\n' "$at" "$cb_ports" "$cb_fw_entries"
        return
    fi
    printf '{"time":"%s","ports":[%s]}\n' "$at" "$cb_ports"
}

# 复制前后逐文件校验，Bark 注册库写入期间发生变化就放弃该份副本并重试。
cb_capture() (
    local kind=$1 note=$2 chosen info id
    shift 2
    local -a cb_selected=()
    chosen=$(cb_engine select "$kind" "$@") || exit 1
    [[ -n $chosen ]] || exit 0
    read -r -a cb_selected <<<"$chosen"
    info=$(cb_sysinfo "${cb_selected[@]}") || exit 1
    if ! id=$(cb_engine save "$kind" "$note" "$info" "${cb_selected[@]}"); then
        [[ " $chosen " == *' bark '* ]] || exit 1
        id=$(cb_engine save "$kind" "$note" "$info" "${cb_selected[@]}") || exit 1
    fi
    printf '%s\n' "$id"
)
cb_create() {
    local note=$1 id
    shift
    ui_report
    lock_manager
    id=$(cb_capture manual "$note" "$@") || die '创建备份失败，请核对组件目录与剩余空间'
    [[ -n $id ]] || die '没有可备份的组件'
    log "  备份已校验  /root/bak/components/$id"
}
cb_before() {
    local event=$1 id
    shift
    if [[ ${CB_SKIP:-0} == 1 || $# == 0 ]]; then return 0; fi
    id=$(cb_capture "$event" '' "$@") || { log '  自动备份失败，本项未提交。'; return 1; }
    if [[ -n $id && $id != same ]]; then log "  已留存变更前的组件备份  $id"; fi
    return 0
}
cb_scheduled() {
    local id
    id=$(cb_capture scheduled '') || return 1
    case $id in
        '') ;;
        same) batch_add '定时备份无变化' 0 backup unchanged ;;
        *) batch_add "定时备份已校验 $id" ;;
    esac
}
# 没有开关时不能展示新机默认项目。原文件损坏也应允许用户预览有效恢复点。
cb_daily_current() (
    local STATE_DIR=$1
    if [[ ! -e $STATE_DIR/daily.json && ! -L $STATE_DIR/daily.json ]]; then ui_row '当前维护项目' '未配置'
    elif ! daily_load >/dev/null 2>&1; then ui_row '当前维护项目' '开关异常，无法确认'
    elif daily_enabled; then ui_row '当前维护项目' "$(daily_items)"
    else ui_row '当前维护项目' '全部停用'; fi
)
# 暂存目录仅含所选组件。一般恢复只发布配置与单元，整机补装才下载各服务程序。
# acme.sh 例外，程序和受管证书记录都来自同一个归档。
cb_daily_components() (
    local src=$1 seed=$2 host=${cb_host:-} cert_root=${cb_host:-}
    # 只重试计划时，配置和服务不会重新发布，不能用归档单元代替丢失的本机单元。
    if [[ ${retry:-} == daily ]]; then src=$host; seed=0; fi
    if [[ ${MODE:-full} == light && ( $DAILY_ACME == true || $DAILY_BARK == true ) ]]; then
        die '轻量模式不能恢复包含证书续期或 Bark 的维护计划。'
    fi
    if [[ $DAILY_AGH == true ]]; then
        [[ ( -s $src$AGH_CONF || -s $host$AGH_CONF ) &&
           ( -f $src$AGH_UNIT || -f $host$AGH_UNIT ) &&
           ( ( -f $host$AGH_BIN && -x $host$AGH_BIN ) || ( $seed == 1 && -s $src$AGH_CONF && -f $src$AGH_UNIT ) ) ]] ||
            die '恢复点含 AdGuard Home 维护计划，请先补齐程序和服务，整机补装时请同时恢复该组件。'
    fi
    if [[ $DAILY_XRAY == true || $DAILY_GEO == true ]]; then
        [[ ( -f $src$UNIT || -f $host$UNIT ) &&
           ( ( -f $host$XRAY && -x $host$XRAY ) || ( $seed == 1 && -f $src$UNIT ) ) ]] ||
            die '恢复点含 Xray 或 Geo 维护计划，请先核对 Xray 程序和服务。'
    fi
    if [[ $DAILY_BARK == true ]]; then
        [[ ( -f $src$BARK_UNIT || -f $host$BARK_UNIT ) &&
           ( ( -f $host$BARK_BIN && -x $host$BARK_BIN ) || ( $seed == 1 && -f $src$BARK_UNIT && -s $src$BARK_DATA/bark.db ) ) ]] ||
            die '恢复点含 Bark 维护计划，请先补齐程序和服务，整机补装时请同时恢复该组件。'
    fi
    if [[ $DAILY_ACME == true ]]; then
        if [[ -e $src$ACME || -e $src$CERT_DIR/.acme/active ]]; then cert_root=$src; fi
        [[ -f $cert_root$ACME && -x $cert_root$ACME && -f $cert_root$CERT_DIR/.acme/active && -s $cert_root$CERT_DIR/.acme/active ]] ||
            die '恢复点含 ACME 续期计划，请先核对程序和受管证书，或同时恢复证书与 ACME。'
    fi
)
cb_daily_reuse() (
    STATE_DIR=${cb_host:-}$STATE_DIR daily_reuse || return 1
    cb_daily_components "$1" "$2"
)
cb_daily_validate() (
    local src=$1 at=$2 current=${cb_host:-}$STATE_DIR
    if [[ $at == none ]]; then [[ ! -f $src$STATE_DIR/daily.json ]]; return; fi
    [[ -f $src$STATE_DIR/daily.json ]] || die '恢复点缺少每日维护项目清单'
    local STATE_DIR=$src$STATE_DIR
    daily_load || return 1
    cb_daily_components "$src" "${4:-0}" || return 1
    if [[ $at == off ]]; then
        if daily_enabled; then die '恢复点未启用计划但开关不一致，请先核对。'; fi
    else
        daily_enabled || die '恢复点启用了维护时间但所有项目均关闭。'
    fi
    if [[ ${3:-} == preview ]]; then
        cb_daily_current "$current"
        if [[ $at == off ]]; then ui_row '恢复后项目' '全部停用'
        else ui_row '恢复后项目' "$(daily_items)"; fi
        if [[ $DAILY_OS == true ]]; then ui_warn '系统更新后如需重启，将在维护结束时自动重启整机。'; fi
    fi
)
cb_daily_restore() {
    local at=$1
    if [[ $at == none ]]; then return 0; fi
    if [[ $at == off ]]; then at=03:15; fi
    daily_load && cb_daily_components "${cb_host:-}" 0 && daily_commit "$at" restore "$2"
}
# 文件发布和服务应用可分别完成。在本机记录尚未执行完的操作，不把运行状态放进可搬移的归档。
cb_mix_abandon() {
    local spec=$1 state
    state=$(cb_engine mix-state "$spec") || return 1
    ui_warn '仅清除组合恢复进度。已写入的文件将保留，所用备份恢复正常清理策略。'
    yesno '确认放弃重试？' n || { ui_feedback '已保留组合恢复进度。'; return 0; }
    ui_report
    lock_manager
    cb_engine abandon-mix "$spec" "$state" || return 1
    log '  已清除组合恢复进度。'
}
cb_pending_save() {
    local phase=$1 k v output
    local -a fields=() resume=()
    [[ -d ${pending%/*} ]] || install -d -m 0700 "${pending%/*}" || return 1
    output=$(mktemp "$pending.XXXXXXXX") || return 1
    if declare -p CB_SVC >/dev/null 2>&1; then
        for k in xray nginx AdGuardHome "$BARK_SERVICE" ufw ports acme users daemon pair agh_tls agh_host; do
            v=${CB_SVC[$k]:-}
            if [[ -n $v ]]; then fields+=("$k=$v"); fi
            if [[ $phase == preparing && ${CB_SVC[resume_$k]:-} ]]; then resume+=("$k"); fi
        done
    fi
    if ! jq -n --arg phase "$phase" --arg source "$origin" --arg changed "$cb_diff" --arg op "$operation" \
        --arg bark "$retained_db" --arg mix "${mix_spec:-}" --arg resume "${resume[*]}" --slurpfile plan "$tmp/plan.json" \
        --argjson guard "${guard_dirty:-0}" --argjson defer "${defer_prune:-0}" --argjson params "$(jq -Rn '[inputs | select(length>0)]' <"$tmp/sys-values")" --args \
        '{phase:$phase,source:$source,selected:$plan[0].selected,changed:$changed,op:$op,params:$params,prior:$plan[0].version,bark:$bark,
          services:($ARGS.positional|map(split("=")|{key:.[0],value:.[1]})|from_entries)}
          + (if $guard==1 then {guard:1} else {} end)
          + (if $defer==1 then {defer_prune:true} else {} end)
          + (if $phase=="preparing" and $plan[0].policy_change then {policy_change:$plan[0].policy_change} else {} end)
          + (if $resume=="" then {} else {pausing:($resume|split(" "))} end)
          + (if $mix=="" then {} else {mix:$mix} end)' \
        "${fields[@]}" >"$output" || ! mv -fT -- "$output" "$pending"; then
        rm -f -- "$output"; return 1
    fi
    # EXIT 可能在下层函数内执行。只跟踪实际写入的准备记录，发布后按服务阶段重试。
    if declare -p CB_SVC >/dev/null 2>&1; then
        if [[ $phase == preparing ]]; then CB_SVC[prepare_record]=$pending
        else CB_SVC[prepare_record]=''; fi
    fi
}
cb_service_stamp() {
    local instance
    instance=$(systemctl show -p InvocationID --value "$1" 2>/dev/null) || return 1
    [[ $instance =~ ^[a-fA-F0-9]{32}$ && $instance != 00000000000000000000000000000000 ]] || return 1
    printf '%s' "$instance"
}
cb_pending_update() {
    local output
    output=$(mktemp "$pending.XXXXXXXX") || return 1
    if ! jq "$@" "$pending" >"$output" || ! mv -fT -- "$output" "$pending"; then
        rm -f -- "$output"; return 1
    fi
}
cb_service_done() {
    local svc=$1 instance
    # 换证需按原计划刷新所有使用者并最终握手验证。无法辨识进程时也按原计划重试。
    [[ -n ${pending:-} && -f $pending && ! ${CB_SVC[pair]:-} ]] || return 0
    instance=$(cb_service_stamp "$svc") || return 0
    cb_pending_update --arg svc "$svc" --arg inst "$instance" '.completed[$svc]=$inst'
}
cb_retry_services() {
    local svc k v done_id current_id
    declare -gA CB_SVC=()
    declare -ga CB_SVC_PARAMS=()
    CB_SVC[cb_service_scope]=" $* "
    while IFS='=' read -r k v; do
        case $k in
            xray|nginx|AdGuardHome|"$BARK_SERVICE")
                [[ $v == inactive || $v == reload || $v == restart || $v == pause ]] || return 1 ;;
            ports) [[ $v =~ ^[1-9][0-9]{0,4}/(tcp|udp)(,[1-9][0-9]{0,4}/(tcp|udp))*$ ]] || return 1 ;;
            ufw|acme|users|daemon|pair|agh_tls) [[ $v == 1 ]] || return 1 ;;
            agh_host) [[ $v =~ ^[a-zA-Z0-9.-]+$ ]] || return 1 ;;
            *) return 1 ;;
        esac
        CB_SVC[$k]=$v
    done < <(jq -r '.services | to_entries[] | .key+"="+.value' "$tmp/pending")
    # 旧记录只保存了引用证书的域名。重试前确认本轮预检仍识别同一使用者。
    if [[ ${CB_SVC[agh_host]:-} ]]; then CB_SVC[agh_tls]=1; fi
    if [[ ${CB_SVC[agh_tls]:-} || -f $tmp/validate/agh-tls ]]; then
        [[ -f $tmp/validate/agh-tls && -s $tmp/validate/agh-host &&
           ${CB_SVC[agh_host]:-} == "$(<"$tmp/validate/agh-host")" ]] || return 1
    fi
    mapfile -t CB_SVC_PARAMS <"$tmp/sys-values"
    for svc in xray nginx AdGuardHome "$BARK_SERVICE"; do
        case ${CB_SVC[$svc]:-} in
            ''|inactive) continue ;;
            *)
                if ! systemctl is-active --quiet "$svc"; then
                    CB_SVC[$svc]=start
                elif [[ ! ${CB_SVC[pair]:-} && ( $svc == nginx || $svc == xray ) ]] &&
                     done_id=$(jq -er --arg svc "$svc" '.completed[$svc] // empty' "$tmp/pending") &&
                     current_id=$(cb_service_stamp "$svc") && [[ $current_id == "$done_id" ]]; then
                    CB_SVC[$svc]=verify
                    log "  $svc 此前已应用，仍为同一运行实例，仅复查。"
                fi ;;
        esac
    done
}
