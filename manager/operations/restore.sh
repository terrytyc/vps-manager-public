# 与 daily_commit 使用相同的冲突规则。空机补装 cron 前也要检查已有的系统任务。
cb_daily_preflight() {
    local dir=$1 mode=''
    if [[ $2 == 1 ]]; then mode=inspect; fi
    mkdir "$dir" && daily_plan "$dir" "$mode" && daily_plan_clean "$dir"
}
# 强杀后文件可能只替换了一部分。先在独立锁内核对和回退，再按原流程重新预览。
cb_restore_rollback() (
    local state svc
    local -A CB_SVC=([prepare_record]=$pending)
    state=$(sha256sum <"$tmp/pending") || exit 1
    lock_manager
    for svc in AdGuardHome "$BARK_SERVICE"; do
        if jq -e --arg svc "$svc" '.services[$svc]=="pause" or .services[$svc]=="inactive"' "$tmp/pending" >/dev/null &&
            systemctl is-active --quiet "$svc"; then
            die "$svc 已重新启动，请先停止该服务，再按原范围重试。"
        fi
        if jq -e --arg svc "$svc" '.services[$svc]=="pause" and ((.pausing // [])|index($svc)!=null)' "$tmp/pending" >/dev/null; then
            CB_SVC[stopped_$svc]=1
        fi
    done
    cb_engine rollback "$id" "${state%% *}" "$@" || exit 1
    cb_resume || die '原文件已回退，但暂停的服务未全部恢复，请核对服务状态。'
)
cb_restore() (
    local guard_dirty=0 mix_spec="" ref MODE=full summary system_files policy_changed partial
    local cb_network='' defer_prune=0 policy_only=0 retry_policy=0 seed_apps=0 keep_daily=0
    local -a sources=()
    local id=$1 tmp src info now at action fresh=0 cb_diff='' operation=apply
    local restore_mode=apps-only cb_host pending origin retry='' check item live_agh=''
    local retained_db='' db_changed=0 replan=0 latest_db=''
    shift
    local -a changed=() before_restore=()
    [[ $# -gt 0 ]] || die '请先选择组件'
    tmp=$(mktemp -d "$WORK/components.XXXXXXXX")
    trap 'cb_resume || :; rm -rf -- "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    src=$tmp/root
    cb_host=$(cb_root) || exit 1
    ui_title '恢复预览'
    if [[ $id == mix:* ]]; then
        mix_spec=$id
        pending=$cb_host/root/bak/components/.restore-mix.json
        IFS=',' read -r -a sources <<<"${id#mix:}"
        for ref in "${sources[@]}"; do ui_restore_point "$(cb_ui_name "${ref%%=*}")" "${ref#*=}"; done
    else
        [[ $id =~ ^[0-9]{8}-[0-9]{6}\.[a-zA-Z0-9]{8}$ ]] || die '恢复点编号无效。'
        pending=$cb_host/root/bak/components/.restore-$id.json
        ui_restore_point '恢复点' "$id"
    fi
    if [[ -f $pending ]]; then
        [[ ! -L $pending && $(stat -c '%a:%u' "$pending") == 600:0 ]] || die '恢复执行记录属性异常'
        cp -- "$pending" "$tmp/pending" || exit 1
        command -v jq >/dev/null || install_preview_jq
        if jq -e 'has("publishing")' "$tmp/pending" >/dev/null; then
            ui_warn '上次恢复在写入文件时中断。将核对原件和暂存副本，遇到其他改动会停止。'
            yesno '先回退中断的文件替换，再重新预览恢复？' n || { ui_feedback '已保留原件和进度。'; return 0; }
            cb_restore_rollback "$@" || die '请保留恢复进度，核对上方提示后重试。'
            cp -- "$pending" "$tmp/pending" || exit 1
            log '  文件已回退，继续核对恢复点。'
        fi
    fi
    info=$(cb_sysinfo "$@") || exit 1
    summary=$(cb_engine preview "$id" "$tmp" "$info" "$@") || die '备份校验或解包失败，未发布新文件'
    IFS='|' read -r MODE system_files at origin policy_changed partial cb_network cb_diff <<<"$summary"
    if ((system_files)); then restore_mode=with-system; fi
    if [[ $MODE == light ]]; then ui_row '部署模式' '轻量（不涉及站点和证书）'; fi
    if [[ -f $tmp/pending ]]; then
        # 恢复点和重试记录各读一次，同时确定是否在发布前中断。
        summary=$(jq -er --slurpfile plan "$tmp/plan.json" '
            select(.selected==$plan[0].selected and .source==$plan[0].source and
            (.phase=="preparing" or .phase=="services" or .phase=="daily") and
            (.op=="apply" or .op=="seed" or .op=="seed-retained")) |
            if .phase=="preparing" and (.rolled_back==true or .prior==$plan[0].version or
                .prior==($plan[0].retry_version // $plan[0].version)) then "replan"
            else select(.changed) | [.phase,.op,(.defer_prune==true),.bark,.changed] | join("|") end' "$tmp/pending") ||
            die '该恢复点有未完成操作，请按上次勾选范围重试。'
        if [[ $summary == replan ]]; then
            replan=1
            log '  当前处于文件发布前的准备阶段，将按本机现状重新生成恢复计划。'
        else
            local deferred
            IFS='|' read -r retry operation deferred retained_db cb_diff <<<"$summary"
            if [[ $deferred == true ]]; then defer_prune=1; fi
        fi
    fi
    if [[ $retry ]]; then
        [[ $operation == apply ]] || fresh=1
        if [[ $operation == seed-retained && " $* " == *' bark '* ]]; then
            # 只接受本次恢复记录中明确保留的注册库。
            if [[ -z $retained_db ]] && jq -e '(.diff.bark // []) | index("var/lib/bark-server")' "$tmp/plan.json" >/dev/null; then
                die '缺少上次保留的 Bark 注册库摘要，请核对保留数据备份。'
            fi
            if [[ -n $retained_db ]]; then
                latest_db=$(cb_engine bark-stamp) || die '未能核对保留的 Bark 注册库，未继续部署。请检查保留数据备份。'
                if [[ $latest_db != "$retained_db" ]]; then
                    bark_running && bark_managed && bark_data_layout check && bark_wait ||
                        die 'Bark 注册库已变化，未确认受管服务正在正常使用该库。请先核对保留数据备份。'
                    db_changed=1
                    ui_warn '运行中的 Bark 注册库有新变化。继续时先单独备份当前库，保留本机数据。'
                    yesno '确认使用当前 Bark 注册库继续恢复？' n || { ui_feedback '已取消恢复。'; return 0; }
                fi
            fi
        fi
        # 进程启动或补装后允许生成服务单元。受管配置出现其他差异时不盲目重放。
        if [[ $retry == preparing ]] && jq -e --slurpfile prior "$tmp/pending" \
            '.policy_change!=null and .policy_change==$prior[0].policy_change' "$tmp/plan.json" >/dev/null; then
            retry_policy=1
        fi
        jq -e --arg op "$operation" --argjson policy "$retry_policy" 'all(.diff[][];
            .=="@system" or ($policy==1 and .=="@policy") or ($op!="apply" and startswith("etc/systemd/system/")) or
            ($op=="seed-retained" and .=="var/lib/bark-server"))' "$tmp/plan.json" >/dev/null ||
            die '上次恢复未完成，且文件再次变更。请先核对现有配置与恢复点。'
        ui_row '继续上次恢复' '文件已发布，仅重试未完成的应用步骤。'
    elif [[ -z $cb_diff ]]; then
        # 时间和文件相同仍可能夹有独立任务，或实际的 cron 命令与开关不一致。
        if ((system_files)); then
            cb_daily_reuse "$src" 0 || die '当前维护任务异常，请先在 5 → 3 核对。'
        fi
        log '  所选组件与恢复点一致，无需恢复。'
        ui_pause
        return 0
    fi
    if [[ $MODE != light && -z $retry && ! -e $cb_host$STATE_DIR/settings.json && ! -e $cb_host$XRAY && ! -e $cb_host$SITE &&
          ( " $* " == *' xray '* || " $* " == *' nginx '* || " $* " == *' acme '* ) ]]; then
        [[ " $* " == *' xray '* && " $* " == *' nginx '* && " $* " == *' acme '* ]] ||
            die '新机部署需同时勾选 Xray、Nginx 和证书与 ACME。'
    fi
    read -r -a changed <<<"$cb_diff"
    ui_row '将恢复' "$(cb_ui_names "$cb_diff")"
    if [[ $MODE == light && -z $retry && " $* " == *' xray '* && ! -e $cb_host$STATE_DIR/settings.json &&
          ( -e $cb_host$XRAY || -L $cb_host$XRAY ) ]]; then
        die '现有 Xray 缺少受管设置，未覆盖。请先核对部署模式。'
    fi
    if [[ -z $retry && ! -e $cb_host$STATE_DIR/settings.json && ! -e $cb_host$XRAY && " $* " == *' xray '* &&
          ( $MODE == light || ( ! -e $cb_host$SITE && " $* " == *' nginx '* && " $* " == *' acme '* ) ) ]]; then
        fresh=1; operation=seed
        local -a targets=("$XRAY" "$AGH_UNIT" "$UNIT" "$AGH_BIN") services=(xray AdGuardHome)
        if [[ $MODE == light ]]; then
            targets+=("$CONF" "$SITE" "$BARK_SITE" "$ACME")
        else
            targets+=("$SITE" "$BARK_SITE" "$ACME" "$BARK_UNIT" "$BARK_BIN")
            services+=(nginx "$BARK_SERVICE")
        fi
        for item in "${targets[@]}"; do
            [[ ! -e $cb_host$item && ! -L $cb_host$item ]] || die '目标机已有服务或站点，请先核对再恢复。'
        done
        if [[ -e $cb_host$AGH_CONF || -e $cb_host$STATE_DIR/uninstalled.json ||
              ( $MODE != light && ( -e $cb_host$BARK_DATA || -e $cb_host$CERT_DIR || -e $cb_host${ACME%/*} ) ) ]]; then
            cb_engine retained-check "$MODE" || die '未确认完整卸载后的保留数据，未替换文件。'
            for item in "${services[@]}"; do
                if systemctl is-active --quiet "$item"; then die "$item 仍在运行，请先核对服务归属。"; fi
            done
            operation=seed-retained
            ui_row '已卸载主机' '先备份保留数据，再补装程序和恢复所选配置。'
            if [[ $MODE != light && -f $cb_host$BARK_DATA/bark.db ]]; then
                if [[ " $* " == *' bark '* ]]; then retained_db=$(cb_engine bark-stamp) || die '保留的 Bark 注册库异常。'; fi
                ui_row 'Bark 注册库' '保留本机数据。要替换请在补装后单独恢复 Bark。'
            fi
        fi
        if [[ $MODE == light ]]; then log '  将安装轻量模式所需程序，并使用备份中的连接地址和 REALITY 目标。'
        else log '  将安装所需程序，并使用备份中的证书及受管站点。'; fi
        if [[ $restore_mode == with-system ]]; then
            ui_row '系统设置' '按恢复点应用网络参数，按需安装、启用 UFW 并同步受管端口。'
        else
            ui_row '系统设置' '保留现有防火墙、网络参数和维护计划。'
            ui_warn '未选择系统设置，请核对防火墙是否放行恢复的服务端口。'
        fi
    fi
    if ! command -v jq >/dev/null; then
        ((fresh)) || die '缺少 jq，请先安装依赖'
        install_preview_jq
    fi
    if ((policy_changed)); then
        defer_prune=1
        if [[ ! $retry ]] && jq -e '.diff=={"system":["@policy"]}' "$tmp/plan.json" >/dev/null; then policy_only=1; fi
        jq -r 'def display: if .==true then "开" elif .==false then "关" elif type=="array" then join("、") else tostring end;
           .policy_change as $p |
           {keep:"每组件保留份数",dedup:"跳过重复内容",edit:"修改前备份",update:"更新前备份",install:"装卸前备份",
            restore:"恢复前备份",scheduled:"定时备份",components:"定时范围"} | to_entries[] | .key as $k |
            select($p.before[$k]!=$p.after[$k]) |
            "  "+.value+"  "+($p.before[$k]|display)+" → "+($p.after[$k]|display)' "$tmp/plan.json"
        log '  恢复备份策略后，本次不清理已有恢复点。'
    fi
    if ((partial)); then
        (( !fresh )) || die '所选恢复点包含仅数据备份，整机部署请选择包含服务单元的完整恢复点。'
        ui_warn '包含仅数据备份，保留本机服务单元。'
    fi
    if [[ ! $retry ]]; then
        jq -r --arg op "$operation" '.diff[][] | select(startswith("@")|not) |
          select($op!="seed-retained" or .!="var/lib/bark-server") | "    /"+.' "$tmp/plan.json"
        for item in "${changed[@]}"; do
            # 只补回空文件时没有内容可留存。其他文件有变化时仍需保护。
            if [[ $item == bark && $operation == apply && ! -s $cb_host$BARK_DATA/bark.db ]] &&
               jq -e '.diff.bark==["var/lib/bark-server"]' "$tmp/plan.json" >/dev/null; then
                ui_warn '本机 Bark 注册库为空或缺失，仅恢复注册库，不为它生成空备份。'
            elif [[ $item == agh && $operation == apply && ! -s $cb_host$AGH_CONF ]] &&
                 jq -e --arg conf "${AGH_CONF#/}" '.diff.agh==[$conf]' "$tmp/plan.json" >/dev/null; then
                ui_warn '本机 AdGuard Home 配置为空或缺失，仅恢复配置文件，不为它生成空备份。'
            else
                before_restore+=("$item")
            fi
        done
    fi
    # 无主机文件的系统包只参与策略写入和恢复前备份。其他组件仍按各自范围应用和重试。
    if ((!system_files)) && [[ " $cb_diff " == *' system '* ]]; then
        read -r -a changed <<<"${cb_diff/system/}"
        cb_diff=${changed[*]}
    fi
    if ((fresh)) && [[ $retry != daily ]]; then seed_apps=1; fi
    if [[ " $cb_diff " == *' system '* ]] && ((!policy_only)); then
        if [[ $cb_network ]]; then ui_row '网络调优' "$(jq -r '.network | [.["net.ipv4.tcp_congestion_control"],.["net.core.default_qdisc"]] | map(select(.)) | join(" / ")' "$tmp/plan.json")"; fi
        cb_tcp_unset_plan "$cb_host" "$src" >"$tmp/tcp-restore" || die '无法确认本机 TCP 缓冲原值，未恢复。'
        if [[ -s $tmp/tcp-restore ]]; then
            local prop label prior after
            while IFS='|' read -r prop prior after; do
                if [[ $prop == net.ipv4.tcp_rmem ]]; then label='TCP 接收'; else label='TCP 发送'; fi
                ui_row "$label" "$prior → $after" '字节'
            done <"$tmp/tcp-restore"
            log '  恢复本机首次调优前的收发参数，回读一致后移除受管缓冲文件与原值记录。'
        fi
        if [[ -f $src$STATE_DIR/security.json ]] &&
           { ((fresh)) || jq -e '(.diff.system // []) | index("etc/xray/manager/security.json") != null' "$tmp/plan.json" >/dev/null ||
               { [[ -n $retry ]] && jq -e '.guard == 1' "$tmp/pending" >/dev/null; }; }; then
            guard_dirty=1
            guard_validate "$src$STATE_DIR/security.json" || die '安全策略校验失败，未恢复。'
        fi
        if [[ $at == none && ( -e $cb_host$STATE_DIR/daily.json || $(jq -r .time <<<"$info") != none ) ]]; then
            die '该备份未包含维护任务，无法覆盖现有计划。请改选含计划的系统备份。'
        fi
        case "$at" in
            off) action='停用' ;; none) action='无归档计划' ;; *) action="北京时间 $at" ;;
        esac
        ui_row '每日维护' "$action"
        cb_daily_validate "$src" "$at" preview "$seed_apps" || die '任务设置校验未通过'
        if [[ $at != none ]]; then
            cb_daily_preflight "$tmp/cron" "$fresh" || die '维护任务冲突，请先核对，未执行恢复。'
        fi
    fi
    # 计划不会重写时，仍需检查现行任务。仅策略和无归档计划的空机补装不接管本机任务。
    if ((system_files && !policy_only)) && [[ ! -d $tmp/cron && ( $fresh == 0 || $at != none ) ]]; then
        keep_daily=1
        cb_daily_reuse "$src" "$seed_apps" || die '当前维护任务异常，请先在 5 → 3 核对。'
    fi
    : >"$tmp/sys-values"
    if ((policy_only)); then
        ui_row '应用范围' '仅备份策略，服务和维护计划不变'
    elif [[ $retry == daily ]]; then
        ui_row '待重试' '每日维护计划'
    elif ((fresh)); then
        (
            stack_check_settings "$src$STATE_DIR/settings.json" || die '恢复点管理配置无效'
            local site_domain=''
            if [[ $MODE == light ]]; then cb_light_inbounds "$src" "$tmp" " $* " || exit 1
            else
                cb_check_site "$src$SITE" || exit 1
                cb_svc_acme "$src$CERT_DIR" "$src${ACME%/*}" || exit 1
                site_domain=$DOMAIN
            fi
            if [[ " $* " == *' agh '* ]]; then
                cb_svc_agh "$cb_host" "$src" "$src$CERT_DIR" "$tmp" "$site_domain" seed || exit 1
            fi
            if [[ " $* " == *' bark '* ]]; then
                [[ -s $src$BARK_DATA/bark.db ]] || die 'Bark 设备注册库缺失或为空，请更换备份。'
                ( STATE_DIR=$src$STATE_DIR; notify_read local ) || die 'Bark 通知设置异常。'
            fi
        ) || die '恢复所需的组件配置校验失败'
        if [[ " $cb_diff " == *' system '* ]]; then
            cb_svc_system "$cb_host" "$src" >"$tmp/sys-values" || die '系统参数校验失败'
        fi
    elif [[ $retry ]]; then
        mkdir "$tmp/validate"
        cb_svc_validate "$cb_host" "$src" "$tmp/validate" " $cb_diff " || die '重试预检失败。'
        if [[ -f $tmp/validate/light/live-agh ]]; then live_agh=$(<"$tmp/validate/light/live-agh") || exit 1; fi
        jq -r '.services | to_entries[] | select(.value=="restart" or .value=="reload" or .value=="pause" or .value=="inactive") |
            "  "+.key+"  "+(if .value=="inactive" then "保持停用" else "检查并应用" end)' "$tmp/pending"
    else
        cb_preflight "$src" "${changed[@]}" || die '预检失败，未执行恢复'
        live_agh=${CB_SVC[live_agh]:-}
        printf '%s\n' "${CB_SVC_PARAMS[@]}" >"$tmp/sys-values"
    fi
    if [[ -n $retry ]] && ((system_files)); then
        if [[ $cb_network && $retry != daily ]]; then
            # 重启或中断后，BBR/fq 的运行值可能已改变，重新使用预检结果。
            local checked_params=$tmp/validate/parameters
            if ((fresh)); then checked_params=$tmp/sys-values; fi
            jq -r --slurpfile p "$tmp/plan.json" '.params[] | select((split(" ")[0] as $k | $p[0].network[$k])==null)' \
                "$tmp/pending" >"$tmp/retry-params" || exit 1
            if [[ -s $checked_params ]]; then
                awk -v keys=" $cb_network " 'index(keys," "$1" ")' "$checked_params" >>"$tmp/retry-params" || exit 1
            fi
            mv -fT -- "$tmp/retry-params" "$tmp/sys-values" || exit 1
        else jq -r '.params[]' "$tmp/pending" >"$tmp/sys-values" || exit 1; fi
    fi
    if [[ -n ${CB_RESTORE_NOTES:-} ]]; then ui_warn "$CB_RESTORE_NOTES"; fi
    ui_warn '仅恢复可信来源的备份。未选择的组件及无关计划任务将保留。'
    yesno '确认恢复以上内容？' n || { ui_feedback '已取消恢复。'; return 0; }
    ui_report
    lock_manager
    now=$(cb_sysinfo "$@") || exit 1
    [[ $info == "$now" ]] || die '维护计划或端口发生变化，请重新预览'
    if ((fresh)) && [[ -z $retry ]]; then
        # 轻量恢复未选择网站等组件，归档引擎不会替我们复核这些冲突路径。
        for item in "${targets[@]}"; do
            [[ ! -e $cb_host$item && ! -L $cb_host$item ]] || die '确认期间目标机出现服务或站点，未执行恢复。'
        done
    fi
    cb_engine recheck "$id" "$tmp" "$info" "$@" || die '确认期间文件有变化，未执行恢复'
    if [[ -d $tmp/cron ]]; then
        # cb_sysinfo 只含时间，不能识别确认期间新增的独立续期任务或同一时间的旧表。
        cb_daily_preflight "$tmp/cron-locked" "$fresh" &&
            cmp -s "$tmp/cron/before.managed" "$tmp/cron-locked/before.managed" ||
            die '确认期间维护任务已变化，未执行恢复。请核对后重新预览。'
        cb_daily_validate "$src" "$at" locked "$seed_apps" || die '确认期间维护依赖已变化，未执行恢复。'
    elif ((keep_daily)); then
        cb_daily_reuse "$src" "$seed_apps" || die '确认期间维护任务已变化，未执行恢复。请核对后重新预览。'
    fi
    if [[ $live_agh ]] && ! cb_light_live_agh "$cb_host" "$src"; then
        if [[ $live_agh == shared ]]; then ui_warn '确认期间本机 AdGuard Home 不再可用，请核对 Xray 的备用 DNS。'
        else die '确认期间 Xray DNS 依赖的本机 AdGuard Home 已停止、配置已变化或解析失败，请核对后重新预览。'; fi
    fi
    if [[ $retry ]] || ((replan)); then
        cmp -s "$pending" "$tmp/pending" || die '待重试记录已变化，请重新预览。'
    else
        [[ ! -e $pending && ! -L $pending ]] || die '恢复状态已变化，请重新预览。'
    fi
    if ((db_changed)); then
        bark_running && bark_managed && bark_data_layout check || die 'Bark 服务状态已变化，请重新预览。'
        check=$(cb_capture manual '继续恢复前的 Bark 注册库' bark) || die '未能备份变更后的 Bark 注册库，未继续部署。'
        [[ $check && $(cb_engine bark-stamp) == "$latest_db" ]] || die '备份期间 Bark 注册库再次变化，请重新预览。'
        ui_row '本机 Bark 备份' "$check"
        cb_pending_update --arg stamp "$latest_db" '.bark=$stamp' || die '无法记录已备份的 Bark 注册库，未继续部署。'
        retained_db=$latest_db
    fi
    if [[ ! $retry ]]; then
        if [[ $operation == seed-retained ]]; then
            check=$(cb_sysinfo system) || die '保留数据的计划或端口读取失败，未执行补装。'
            check=$(cb_engine retained-backup "$check") || die '保留数据备份失败，未执行补装。'
            [[ $check ]] || die '未能创建保留数据副本。'
            if [[ $check != empty ]]; then ui_row '保留数据备份' "$check" '手动备份，保留到手动删除。'; fi
        else
            # 仅恢复备份策略时没有服务预检，也不会创建 CB_SVC。
            if ((!fresh && !policy_only)) && [[ -n ${CB_SVC[ports]:-} && " ${before_restore[*]} " != *' system '* ]]; then
                before_restore+=(system)
            fi
            cb_before restore "${before_restore[@]}" || die '恢复前备份失败，未替换文件'
        fi
    fi
    if ((policy_only)); then
        cb_engine apply "$id" "$tmp" "$info" "$@" || die '未能恢复备份策略'
        if ((replan)); then rm -f -- "$pending"; fi
        log '  备份策略已恢复。'
        return 0
    fi
    if ((retry_policy)); then
        cb_engine policy-write "$(jq -ce '.policy_change.after' "$tmp/plan.json")" \
            "$(jq -ce '.policy_change.before' "$tmp/plan.json")" || die '未能继续恢复备份策略'
    fi
    local CB_SKIP=1
    if [[ ! $retry ]]; then
        cb_pending_save preparing || die '未能保存恢复执行记录，未发布文件。请检查备份目录和磁盘空间。'
    fi
    if [[ $retry == daily ]]; then :
    elif ((fresh)); then
        stack_pin || exit 1
        ensure_service_account || exit 1
        if [[ " $* " == *' bark '* ]]; then bark_ensure_user || exit 1; fi
        if [[ " $* " == *' agh '* && -z $cb_host ]]; then agh_ensure_user || exit 1; fi
    elif [[ $retry ]]; then
        cb_retry_services "${changed[@]}" || die '无法读取待应用的服务清单。'
        # 旧版曾将仅策略包误记为全量防火墙同步，保留组件自身的关联端口即可。
        if ((!system_files)); then unset 'CB_SVC[ufw]'; fi
    else
        if [[ " $cb_diff " == *' agh '* && -z $cb_host ]]; then agh_ensure_user || exit 1; fi
        cb_quiesce "${changed[@]}" || die '暂停写入失败，未执行恢复'
    fi
    if [[ -s $tmp/tcp-restore ]]; then
        cb_tcp_unset_plan "$cb_host" "$src" >"$tmp/tcp-check" && cmp -s "$tmp/tcp-restore" "$tmp/tcp-check" ||
            die '确认期间 TCP 缓冲值已改变，未替换文件，请重新预览。'
        cb_tcp_unset_apply "$tmp/tcp-restore" || die 'TCP 缓冲恢复未完成，保留原值记录，请核对运行值。'
    fi
    if [[ ! $retry ]]; then
        cb_engine "$operation" "$id" "$tmp" "$info" "$@" || die '未能完成文件发布，请查看提示及变更前的恢复点'
        # 已替换的配置必须先以服务账号校验，失败时只允许通过待应用记录重试。
        if ((!fresh)) && [[ ${CB_SVC[stopped_AdGuardHome]:-} ]]; then CB_SVC[agh_check_pending]=1; fi
        # 文件和服务阶段由归档引擎一并提交，无需在两个进程之间再写一次进度。
        if ((!fresh)); then CB_SVC[prepare_record]=''; fi
    fi
    if [[ $retry == daily ]]; then :
    elif ((fresh)); then
        local a=false b=false deploy_state=$STATE_DIR deploy_rc
        if [[ " $* " == *' agh '* ]]; then a=true; fi
        if [[ " $* " == *' bark '* ]]; then b=true; fi
        if [[ $STATE_DIR == /etc/* ]]; then deploy_state=$cb_host$STATE_DIR; fi
        printf '{"agh":%s,"bark":%s}\n' "$a" "$b" >"$deploy_state/stack.json" || exit 1
        # 不能让“命令 || die”抑制部署子进程的 errexit。
        set +e
        (set -e; stack_redeploy "$restore_mode")
        deploy_rc=$?
        set -e
        ((deploy_rc==0)) || die '部署未完成，请选择同一恢复点和范围重试。'
        if [[ -s $tmp/sys-values ]]; then
            local key value
            while read -r key value; do tuning_set "$key" "$value" || die "内核未接受 $key"; done <"$tmp/sys-values"
        fi
    else
        cb_activate "${changed[@]}" || die '文件已恢复，应用未完成。可选择同一恢复点和范围重试。'
        if [[ $live_agh && $live_agh != shared ]] && ! cb_light_live_agh "$cb_host" "$src"; then
            die '文件已恢复，Xray DNS 依赖的本机 AdGuard Home 不可用。请核对后选择同一恢复点和范围重试。'
        fi
    fi
    if [[ " $cb_diff " == *' system '* ]]; then
        cb_pending_save daily || die '未能记录待应用的计划。'
        if ((guard_dirty)); then
            guard_restore || die '安全防护应用失败，请选择同一恢复点重试。'
        fi
        STATE_DIR=$cb_host$STATE_DIR cb_daily_restore "$at" "$src$STATE_DIR/daily.json" ||
            die '文件已恢复，计划应用失败。可选择同一恢复点和范围重试。'
    fi
    if [[ $operation == seed-retained ]]; then rm -f -- "$cb_host$STATE_DIR/uninstalled.json"; fi
    rm -f -- "$pending" && sync "${pending%/*}" || die '恢复完成，但清理进度失败，请核对备份目录。'
    if ((!defer_prune)); then cb_engine finish-restore || log '  未清理过期自动备份，请核对策略。'; fi
    log '  组件恢复完成。'
)
