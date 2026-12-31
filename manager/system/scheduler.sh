DAILY_JOB=/etc/cron.d/xray-manager
profile_system_data() {
    python3 -ISB - "$@" <<'PY'
@@file tools/profile_system.py
PY
}
profile_schedule_load() {
    local row agh=false bark=false acme=false
    row=$(profile_system_data maintenance 3<<<"$INITIAL_MAINTENANCE") || return 1
    read -r PROFILE_DAILY_TIME DAILY_OS DAILY_AGH DAILY_XRAY DAILY_GEO DAILY_ACME DAILY_BARK <<<"$row" || return 1
    if [[ ${MODE:-full} == light ]]; then
        if [[ $DAILY_OS == default ]]; then
            if [[ ${LIGHT_AGH:-0} == 1 ]]; then agh=true; fi
            daily_light_defaults "$agh" || return 1
        fi
        daily_check_mode light || return 1
    elif [[ ${1:-} == selected ]]; then
        if ((plan_want[4])); then agh=true; fi
        if ((plan_want[5])) && [[ $ownership != external ]]; then bark=true; fi
        if ((plan_want[3])) && [[ ${new_acme:-0} == 1 || -s $CERT_DIR/.acme/active ]]; then acme=true; fi
        if [[ $DAILY_OS == default ]]; then
            DAILY_OS=true DAILY_XRAY=true DAILY_GEO=true DAILY_AGH=$agh DAILY_BARK=$bark DAILY_ACME=$acme
        elif [[ $DAILY_AGH == true && $agh == false || $DAILY_ACME == true && $acme == false ||
                $DAILY_BARK == true && $bark == false ]]; then
            log '维护计划包含未选择的受管组件，请调整组件、初装文件或取消新建计划。'
            return 1
        fi
    elif [[ $DAILY_OS == default ]]; then
        DAILY_OS=true DAILY_AGH=true DAILY_XRAY=true DAILY_GEO=true DAILY_ACME=true DAILY_BARK=true
    fi
}
profile_system_validate() (
    if [[ -n ${INITIAL_MAINTENANCE:-} ]]; then profile_schedule_load || return 1; fi
    if [[ -n ${INITIAL_TUNING:-} ]]; then profile_system_data tuning 3<<<"$INITIAL_TUNING" >/dev/null || return 1; fi
)
profile_maintenance_json() (
    local at=''
    daily_edit_load || return 1
    # 旧式定时任务遇到夏令时，其下一次执行时间可能与用户设置的北京时间不同。
    if at=$(daily_checked_time inspect configured); then
        daily_enabled || return 1
    elif [[ $? != 1 ]] || daily_enabled; then
        log '维护计划与开关不一致，请在 5 → 3 核对。'
        return 1
    fi
    { printf '%s\n' "$at"; daily_json; } | jq -cneR '
        input as $at | input | fromjson | {items: [to_entries[] | select(.value) | .key]}
        | if $at=="" then . else .time=$at end'
)
# 已有计划优先。文件仅在首次新建统一维护计划时使用，不能接管其他任务。
profile_schedule_apply() (
    profile_schedule_load "${1:-}" || return 1
    daily_require_components || return 1
    daily_commit "$PROFILE_DAILY_TIME"
)
profile_schedule_row() (
    profile_schedule_load "${1:-}" || return 1
    if daily_enabled; then
        ui_row 每日维护 "北京时间 $PROFILE_DAILY_TIME" "$(daily_items)"
        if [[ $DAILY_OS == true ]]; then ui_row 系统重启 '系统更新后按需重启'; fi
    else ui_row 每日维护 '按初装文件停用全部项目'; fi
    if [[ ${MODE:-full} != light && $DAILY_ACME == false ]]; then ui_warn '自动续期已关闭，请自行安排证书续期。'; fi
)
daily_light_defaults() {
    local agh=${1:-} xray=true
    if [[ -z $agh ]]; then
        agh=false
        if [[ -x $AGH_BIN && -f $AGH_UNIT && -s $AGH_CONF ]]; then agh=true; fi
        if [[ ! -x $XRAY || ! -f $UNIT ]]; then xray=false; fi
    fi
    [[ $agh == true || $agh == false ]] || return 1
    DAILY_OS=true DAILY_AGH=$agh DAILY_XRAY=$xray DAILY_GEO=$xray DAILY_ACME=false DAILY_BARK=false
}
daily_check_mode() {
    # 重装预检针对目标组件，发布前可能还没有 settings.json、程序或服务单元。
    if [[ ${1:-} != light ]] && ! light_installed; then return 0; fi
    if [[ $DAILY_ACME == true || $DAILY_BARK == true ]]; then
        log '轻量模式不支持 ACME 和 Bark 维护，请用 --schedule HH:MM all 或指定项目修复。'
        return 1
    fi
    if [[ ${1:-} == light ]]; then
        if [[ $DAILY_AGH == true && ${LIGHT_AGH:-0} != 1 ]]; then
            log '已有计划包含 AdGuard Home，请勾选该组件或先关闭它的维护项目。'
            return 1
        fi
        return 0
    fi
    # 只核对模式时，缺组件由巡检或各更新任务分别报告，不阻止停用其他项目。
    if [[ ${1:-} == plan ]]; then return 0; fi
    daily_require_components
}
daily_load() {
    local f=$STATE_DIR/daily.json row
    DAILY_OS=true DAILY_AGH=true DAILY_XRAY=true DAILY_GEO=true DAILY_ACME=true DAILY_BARK=true
    if [[ -e $f || -L $f ]]; then
        [[ -f $f && ! -L $f && $(stat -c %a "$f") == 600 ]] || { log '每日维护设置必须是 0600 常规文件'; return 1; }
        row=$(jq -ers 'select(length == 1) | .[0] |
            select((keys==["acme","agh","geo","os","xray"] or keys==["acme","agh","bark","geo","os","xray"]) and all(.[];type=="boolean")) |
            [.os,.agh,.xray,.geo,.acme,(.bark // false)] | map(tostring) | join(" ")' "$f" 2>/dev/null) ||
            { log '每日维护设置格式错误，保留原文件'; return 1; }
        read -r DAILY_OS DAILY_AGH DAILY_XRAY DAILY_GEO DAILY_ACME DAILY_BARK <<<"$row"
    elif [[ ${1:-} == acme ]]; then
        # 受管证书必须有明确的续期开关，不能用新机默认值代替缺失的计划。
        log '每日维护设置缺失，无法确认 ACME 自动续期，请在 5 → 3 核对。'
        return 1
    elif light_installed; then
        daily_light_defaults
    fi
}
daily_none() {
    DAILY_OS=false DAILY_AGH=false DAILY_XRAY=false DAILY_GEO=false DAILY_ACME=false DAILY_BARK=false
}
# 新机安装时预选所有项目。已有计划缺少开关时不可按安装默认值重建。
daily_missing_hint() {
    log '每日维护设置缺失，不能推断原项目。请用 --schedule HH:MM 项目 明确指定时间和项目。'
}
daily_edit_load() {
    if [[ -e $STATE_DIR/daily.json || -L $STATE_DIR/daily.json ]]; then
        daily_load
        return
    fi
    daily_none
    if daily_is_scheduled; then
        daily_missing_hint
        return 1
    elif [[ $? != 1 ]]; then log '无法确认维护计划状态'; return 1; fi
}
# 重装、重签只复用已有计划。缺少组件可以由本次安装补齐，不能顺带修复定时任务。
daily_reuse() {
    daily_edit_load || return 1
    # 全关也要检查旧版独立任务，此时允许机器尚未安装 crontab。
    if daily_enabled; then daily_verify plan
    else daily_verify show; fi
}
# 明确跳过新建计划也要持久化全关状态，不触碰现有 crontab。
daily_init_disabled() {
    if daily_present; then return 0
    elif [[ $? != 1 ]]; then die '无法确认维护计划状态'; fi
    daily_none
    daily_json > "$WORK/daily.off"
    xm_install "$WORK/daily.off" "$STATE_DIR/daily.json" 0600 || die '保存停用状态失败，请核对维护计划'
}
daily_require_installed() {
    local target
    case "$1" in
        DAILY_OS) return 0 ;;
        DAILY_XRAY|DAILY_GEO)
            [[ -x $XRAY && -f $UNIT ]] && return 0
            target=Xray ;;
        DAILY_AGH)
            if light_installed && [[ ! -s $AGH_CONF ]]; then
                log '轻量模式维护需要已部署的本机 AdGuard Home，请核对配置或关闭该项目。'
                return 1
            fi
            [[ -x $AGH_BIN && -f $AGH_UNIT ]] && return 0
            target='AdGuard Home' ;;
        DAILY_BARK)
            [[ -x $BARK_BIN && -f $BARK_UNIT ]] && return 0
            target=Bark ;;
        DAILY_ACME)
            [[ -x $ACME && -s $CERT_DIR/.acme/active ]] && return 0
            target='ACME 或受管证书' ;;
        *) return 1 ;;
    esac
    log "$target 未安装或安装不完整，无法执行对应的维护任务。"
    return 1
}
daily_require_components() {
    local key rc=0
    for key in DAILY_XRAY DAILY_GEO DAILY_AGH DAILY_BARK DAILY_ACME; do
        if [[ $key == DAILY_GEO && $DAILY_XRAY == true ]]; then continue; fi
        if [[ ${!key} == true ]]; then daily_require_installed "$key" || rc=1; fi
    done
    return "$rc"
}
daily_os_only() {
    DAILY_OS=true DAILY_AGH=false DAILY_XRAY=false DAILY_GEO=false DAILY_ACME=false DAILY_BARK=false
}
daily_json() {
    printf '{"os":%s,"agh":%s,"xray":%s,"geo":%s,"acme":%s,"bark":%s}\n' "$DAILY_OS" "$DAILY_AGH" "$DAILY_XRAY" "$DAILY_GEO" "$DAILY_ACME" "$DAILY_BARK"
}
daily_enabled() {
    [[ $DAILY_OS$DAILY_AGH$DAILY_XRAY$DAILY_GEO$DAILY_ACME$DAILY_BARK == *true* ]]
}
daily_items() {
    local group=${1:-all} list=''
    if [[ $group != data ]]; then
        if [[ $DAILY_OS == true ]]; then list+='、系统软件包'; fi
        if [[ $DAILY_AGH == true ]]; then list+='、AdGuard Home'; fi
        if [[ $DAILY_XRAY == true ]]; then list+='、Xray 核心'; fi
    fi
    if [[ $group != apps ]]; then
        if [[ $DAILY_GEO == true ]]; then list+='、GeoIP/GeoSite'; fi
        if [[ $DAILY_ACME == true ]]; then list+='、ACME 证书按需续期'; fi
    fi
    if [[ $group != data && $DAILY_BARK == true ]]; then list+='、Bark'; fi
    printf '%s' "${list#、}"
}
xm_schedule_parse() {
    awk -v allow="${1:-}" -v script=/root/config_xray.sh '
        /^[ \t]*(#|$)/ || $0=="SHELL=/bin/bash" ||
          $0=="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" {next}
        NF==9 && $1~/^[0-9][0-9]?$/ && $1<60 && $2~/^[0-9][0-9]?$/ && $2<24 &&
          $3=="*" && $4=="*" && $5=="*" && $6=="root" && $7=="/bin/bash" &&
          $8==script && ($9=="--daily" || (allow=="adopt" && $9=="--scheduled")) {
            count++
            time=sprintf("%02d:%02d", $2,$1)
            next
        }
        {bad=1}
        END {if (bad || count!=1) exit 1; print time}'
}
# 不继承脚本的显示时区，按 cron 所在服务器的时区生成任务。
daily_cron() {
    env -u TZ python3 -I - /root/config_xray.sh "$@" <<'PY'
@@file tools/daily_plan.py
PY
}
# root 个人表没有用户名列。只提取本脚本的标准行，绝不输出其他任务。
daily_root_line() {
    local content
    command -v crontab >/dev/null || return 1
    if ! content=$(LC_ALL=C crontab -l 2>&1); then
        [[ $content == 'no crontab for root' ]] && return 1
        log '无法读取 root crontab'; return 2
    fi
    daily_cron "${1:-line}" 3<<<"$content"
}
daily_is_scheduled() {
    if [[ -e $DAILY_JOB || -L $DAILY_JOB ]]; then return 0; fi
    daily_root_line >/dev/null
}
daily_present() {
    if [[ -e $STATE_DIR/daily.json || -L $STATE_DIR/daily.json ]]; then return 0; fi
    daily_is_scheduled
}
xm_schedule_time() {
    local file=$DAILY_JOB local_time ts at
    if at=$(daily_root_line time); then
        [[ ! -e $file && ! -L $file ]] || return 1
        printf '%s' "$at"
        return
    else
        [[ $? == 1 && ! -L $file && -s $file && -f $file ]] || return 1
        local_time=$(xm_schedule_parse "${1:-}" < "$file") || return 1
    fi
    # 旧系统表使用服务器时区。按下一次实际触发时间换算，兼容跳时补跑和回拨去重。
    ts=$(daily_next "$local_time" '') || return 1
    TZ=Asia/Shanghai date -d "@$ts" +%H:%M
}
# 说明和真正执行的开关来自同一份 daily.json。避免在命令末尾添加 cron 不识别的行内注释。
daily_render() {
    local hhmm=$1 note=''
    daily_enabled || return 0
    if [[ $DAILY_OS == true ]]; then note='  系统更新后按需重启'; fi
    printf '# [xray-manager] 每日维护  %s（北京时间）%s\n' "$hhmm" "$note"
    printf '# 更新项目  %s\n' "$(daily_items)"
    daily_cron render "$hhmm" "${2:-}"
}
daily_read_root() {
    if ! LC_ALL=C crontab -l > "$1" 2>"$1.err"; then
        grep -qx 'no crontab for root' "$1.err" || { log '读取 root 定时任务失败'; return 1; }
        : > "$1"
    fi
}
# 只删除旧脚本的标准任务。其他条目逐字保留，发现重复、自定义或其他来源的同类任务就停止。
daily_plan() {
    local d=$1 mode=${2:-} f
    [[ -n $d && -d $d ]] || return 1
    if [[ -e $DAILY_JOB || -L $DAILY_JOB ]]; then
        # 只有明确设置时间才能接管旧 --scheduled，不能依赖自动备份是否开启。
        if [[ ! -f $DAILY_JOB || -L $DAILY_JOB ]] || ! xm_schedule_parse "$mode" <"$DAILY_JOB" >/dev/null; then
            log "请核对 $DAILY_JOB，保留原任务。旧计划请在 5 → 3 → 2 确认接管。"; return 1
        fi
        cp -- "$DAILY_JOB" "$d/old" || return 1
    fi
    for f in /etc/crontab /etc/cron.d/*; do
        [[ -f $f && $f != "$DAILY_JOB" ]] || continue
        if ! awk '/^[[:space:]]*#/ {next}
            /auto_update[.]sh|config_xray[.]sh.*--(daily|scheduled|acme-scheduled|os-scheduled|update-core|update-geo|update-os|maintenance)|[.]acme[.]sh.*--cron|AdGuardHome.*--update/ {exit 1}' "$f"; then
            log "发现其他维护任务或无法核实 $f，保留原状"
            return 1
        fi
    done
    if [[ $mode == inspect ]] && ! command -v crontab >/dev/null; then
        : >"$d/before" || return 1
    else daily_read_root "$d/before" || return 1; fi
    daily_cron plan "$d/before" /root/auto_update.sh "$ACME" /root/log/acme.log > "$d/after"
}
# 只有用户显式设置统一计划，才能合并独立任务或迁移旧表。
daily_plan_clean() {
    local dir=$1
    if [[ -e $dir/old ]] || ! cmp -s <(cat "$dir/before.leading" "$dir/before.managed" "$dir/after") "$dir/before"; then
        log '存在未合并的维护任务或前置环境设置，请用菜单 5 → 3 → 2 核对'; return 1
    fi
}
# 新计划按北京时间触发，旧表仍按服务器时间触发。只读展示计算实际的下一次执行时间。
daily_next() {
    local now
    now=$(date +%s) || return 1
    daily_cron next "$1" "$2" "$now"
}
daily_verify() (
    local dir at prior next mode=''
    # 概览、独立巡检与任务详情检查遗留任务和组件。批处理仍逐项执行并分别报告失败。
    if [[ ${1:-} == show || ${1:-} == next || ${2:-} == inspect ]]; then mode=inspect; fi
    daily_load || return 1
    dir=$(mktemp -d "${WORK:-/var/tmp}/jobs.XXXXXXXX") || return 1
    trap 'rm -rf -- "$dir"' EXIT
    daily_plan "$dir" "$mode" || return 1
    daily_plan_clean "$dir" || return 1
    if [[ $mode == inspect && ! -e $STATE_DIR/daily.json ]]; then
        if [[ -s $dir/before.managed ]]; then daily_missing_hint; return 1; fi
        return 0
    fi
    if [[ $mode == inspect || ${1:-} == time ]]; then daily_check_mode plan || return 1
    else daily_check_mode "${1:-}" || return 1; fi
    if daily_enabled; then
        # 已排除旧系统表，从同一份 root 表核对时间与任务行。
        if [[ ! -s $STATE_DIR/daily.json ]] || ! at=$(daily_cron time 3<"$dir/before"); then
            log '统一维护计划缺失或异常，请用菜单 5 → 3 → 2 检查'; return 1
        fi
        prior=$(tail -n 1 "$dir/before.managed") || return 1
        # 显式保存同一时间时，仍允许将旧的夏令时计划转成北京时间计划。
        if [[ ${1:-} == current ]]; then prior=''; fi
        daily_render "$at" "$prior" > "$dir/expected" || return 1
        cmp -s "$dir/expected" "$dir/before.managed" || { log 'crontab 说明或时间与维护设置不一致'; return 1; }
        if ! systemctl is-active --quiet cron || ! service_autostart_enabled cron; then
            log 'cron 未运行或未设置开机启动'; return 1
        fi
        if [[ ${1:-} == time || ${1:-} == next ]]; then
            next=$(daily_next "$at" "$prior") || return 1
        fi
        if [[ $mode == inspect ]] && ! daily_require_components; then
            # 计划和下次执行时间均有效。概览仍可独立判断 ACME 续期。
            if [[ ${1:-} == time ]]; then return 3; fi
            return 1
        fi
        case ${1:-} in
            time)
                if [[ ${3:-} == configured ]]; then printf '%s' "$at"
                else TZ=Asia/Shanghai date -d "@$next" +%H:%M; fi ;;
            next) printf '%s %s' "$at" "$next" ;;
        esac
    else
        [[ ! -s $dir/before.managed ]] || { log '所有项目已停用但定时任务仍存在'; return 1; }
    fi
)
# 概览传 inspect，单项操作仍仅核对计划本身，不因其他组件缺失而受阻。
# 返回 1 为未启用，2 为计划冲突、读取失败或 cron 不可用，3 为仅组件不完整。
daily_checked_time() {
    local value
    if [[ ${1:-} != inspect && ! -e $STATE_DIR/daily.json && ! -L $STATE_DIR/daily.json ]]; then
        if daily_is_scheduled 2>/dev/null; then return 2; else return $?; fi
    fi
    value=$(daily_verify time "${1:-}" "${2:-}" 2>/dev/null) || {
        if [[ $? == 3 && ${1:-} == inspect ]]; then return 3; fi
        return 2
    }
    [[ -n $value ]] || return 1
    printf '%s' "$value"
}
daily_commit() (
    local hhmm=$1 d file=$STATE_DIR/daily.json daily_stage_file='' daily_backup_mode='' prior=''
    [[ $hhmm =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die '请使用北京时间 HH:MM'
    if [[ ${2:-} == items ]]; then daily_check_mode plan || return 1
    else daily_check_mode || return 1; fi
    d=$(mktemp -d "$WORK/daily.XXXXXXXX") || exit 1
    trap 'rm -rf -- "$d"; if [[ -n $daily_stage_file ]]; then rm -f -- "$daily_stage_file"; fi' EXIT
    if [[ -e $file || -L $file ]]; then
        [[ -f $file && ! -L $file ]] || die '每日维护设置文件异常，取消提交'
        cp -- "$file" "$d/settings.old" || exit 1
    fi
    daily_plan "$d" "${2:-}" || exit 1
    if [[ ${2:-} != adopt ]]; then daily_plan_clean "$d" || exit 1
    elif [[ -n ${3:-} ]]; then
        # 菜单只接管确认时看到的任务。独立任务变化不会反映在统一维护时间里。
        cmp -s "$3/before" "$d/before" || die '原计划已被修改，请重新确认'
        if [[ -e $3/old || -e $d/old ]]; then
            cmp -s "$3/old" "$d/old" || die '原计划已被修改，请重新确认'
        fi
    elif [[ -s $d/before.independent && -z ${4:-} ]]; then
        # CLI 只指定时间时，现有统一开关不表示用户同意删除独立任务。
        die '存在独立维护任务，未修改计划。请在 5 → 3 → 2 确认接管，或用 --schedule HH:MM 项目 明确指定保留的项目。'
    fi
    if daily_enabled; then
        # 只改项目时沿用核验过的命令。不能顺带把旧版固定服务器时间改为北京时间。
        if [[ ${2:-} == items ]]; then
            daily_verify plan || exit 1
            prior=$(tail -n 1 "$d/before.managed") || exit 1
            [[ -n $prior && $(xm_schedule_time) == "$hhmm" ]] || die '维护时间已变化，取消修改'
        fi
        [[ -s /root/config_xray.sh && ! -L /root/config_xray.sh ]] || die '请先将本脚本安装到 /root/config_xray.sh'
    fi
    daily_render "$hhmm" "$prior" > "$d/job" || exit 1
    cat "$d/before.leading" "$d/job" "$d/after" > "$d/new" || exit 1
    install -d -m 0700 "$STATE_DIR" || exit 1
    if [[ ${2:-} == restore ]]; then
        # 恢复引擎已发布校验过的文件。旧五项格式和排版也属于恢复点，重试时仍需逐字匹配。
        [[ -f $3 && ! -L $3 ]] && cmp -s "$3" "$d/settings.old" ||
            die '维护开关与恢复点不一致，未更改定时任务'
    else
        daily_json > "$d/settings" || exit 1
        # 在目标文件系统完成新开关写入，再提交 cron。自动运行还会交叉核对三行任务与开关。
        if ! cmp -s "$file" "$d/settings"; then
            daily_stage_file=$(mktemp "$STATE_DIR/.daily.XXXXXXXX") || exit 1
            install -m 0600 "$d/settings" "$daily_stage_file" || exit 1
        fi
    fi
    daily_read_root "$d/current" || exit 1
    cmp -s "$d/current" "$d/before" || die 'root 定时任务已变化，取消提交'
    if [[ -n $daily_stage_file || -f $d/old ]] || ! cmp -s "$d/before" "$d/new"; then
        # 只有显式保存时间且旧表已通过 daily_plan 核对，才允许备份识别 --scheduled。
        if [[ ${2:-} == adopt && -f $d/old ]]; then daily_backup_mode=adopt; fi
        cb_before edit system || die '维护计划备份失败，未保存'
        # 备份期间也可能有脚本外的更改，重新检查 root 任务和其他计划文件。
        mkdir "$d/recheck" || exit 1
        daily_plan "$d/recheck" "${2:-}" || exit 1
        cmp -s "$d/recheck/before" "$d/before" || die '备份期间 root 计划任务发生变化，未保存'
    fi
    if [[ -e $d/old || -e $DAILY_JOB || -L $DAILY_JOB ]]; then
        [[ -f $DAILY_JOB && ! -L $DAILY_JOB ]] && cmp -s "$d/old" "$DAILY_JOB" || die '每日维护计划已变化，取消提交'
    fi
    if [[ -e $d/settings.old || -e $file || -L $file ]]; then
        [[ -f $file && ! -L $file ]] && cmp -s "$d/settings.old" "$file" || die '维护开关已变化，取消提交'
    fi
    if ! cmp -s "$d/before" "$d/new"; then
        crontab - < "$d/new" || die '写入 root 定时任务失败，原计划和开关未修改'
        daily_read_root "$d/current" || exit 1
        cmp -s "$d/current" "$d/new" || die '提交后 root 计划任务有差异，请核对 crontab -l'
    fi
    if [[ -f $d/old ]]; then
        if [[ -L $DAILY_JOB ]] || ! cmp -s "$d/old" "$DAILY_JOB"; then
            die '旧计划发生变化，保留原文件，请核查重复任务'
        fi
        rm -f -- "$DAILY_JOB" || die '旧计划未能清除，请核查重复任务'
    fi
    if [[ -n $daily_stage_file ]]; then
        mv -fT -- "$daily_stage_file" "$file" || die '计划已写入但开关未提交，自动维护会拒绝不一致的计划，请在 5 → 3 核对'
        daily_stage_file=''
    fi
    # 先提交任务和开关。备份或写入失败时，不能让停用的 cron 执行旧计划。
    if daily_enabled && { ! systemctl is-active --quiet cron || ! service_autostart_enabled cron; }; then
        if ! systemctl enable --now cron || ! systemctl is-active --quiet cron || ! service_autostart_enabled cron; then
            die '维护计划已保存，但 cron 未能正常启用。请检查 cron 服务后在 5 → 3 → 2 保留当前时间重试。'
        fi
    fi
)
daily_ensure() {
    local at=${1:-03:15} profile=${2:-full} present=0
    daily_present || present=$?
    ((present<2)) || { log '无法确认现有维护计划'; return 1; }
    if ((present==1)); then
        if [[ ${INITIAL_READY:-0} == 1 && -n ${INITIAL_MAINTENANCE:-} && ( $profile == full || $profile == light || $profile == selected ) ]]; then
            profile_schedule_apply "$profile"
            return
        fi
        daily_load || return 1
        case $profile in
            cert) DAILY_OS=false DAILY_AGH=false DAILY_XRAY=false DAILY_GEO=false DAILY_BARK=false ;;
            proxy) DAILY_OS=false DAILY_AGH=false DAILY_BARK=false ;;
            light) daily_light_defaults || return 1 ;;
        esac
        daily_commit "$at"
    elif [[ $profile == light ]]; then daily_verify show
    else
        daily_reuse
    fi
}
daily_disable() {
    local item at present=0
    daily_present || present=$?
    if ((present==1)); then return 0; fi
    ((present==0)) || { log '无法确认已有维护任务'; return 1; }
    daily_edit_load || return 1
    # 用户主动停用全部任务时保留选择，避免卸载单项后再次部署意外开启系统更新。
    if ! daily_enabled; then
        daily_is_scheduled || present=$?
        if ((present==1)); then return 0; fi
        ((present==0)) || return 1
    fi
    at=$(xm_schedule_time) || { log '无法确认原维护时间，请先在 5 → 3 核对，未修改计划。'; return 1; }
    for item in "$@"; do
        case $item in
            os) DAILY_OS=false ;; agh) DAILY_AGH=false ;; xray) DAILY_XRAY=false ;;
            geo) DAILY_GEO=false ;; acme) DAILY_ACME=false ;; bark) DAILY_BARK=false ;; *) return 1 ;;
        esac
    done
    # 最后一项停用后保留全关状态。仅明确卸载整套管理设置时删除该文件。
    daily_commit "$at" items
}
daily_adopt() {
    daily_require_components || return 1
    daily_commit "$1" adopt "${2:-}" "${3:-}" || return 1
    daily_summary
}
set_schedule() {
    local target=$1 selected=${2:-} item
    if [[ -n $selected ]]; then daily_load || return 1
    else daily_edit_load || return 1; fi
    if [[ -n $selected && $selected != all ]]; then
        [[ $selected =~ ^(os|agh|xray|geo|acme|bark)(,(os|agh|xray|geo|acme|bark))*$ || $selected == none ]] ||
            die '请输入 all、none 或逗号分隔的 os,agh,xray,geo,acme,bark'
        daily_none
        for item in ${selected//,/ }; do
            case $item in
                os) DAILY_OS=true ;; agh) DAILY_AGH=true ;; xray) DAILY_XRAY=true ;;
                geo) DAILY_GEO=true ;; acme) DAILY_ACME=true ;; bark) DAILY_BARK=true ;;
            esac
        done
    elif [[ $selected == all ]]; then
        if light_installed; then daily_light_defaults || return 1
        else DAILY_OS=true DAILY_AGH=true DAILY_XRAY=true DAILY_GEO=true DAILY_ACME=true DAILY_BARK=true; fi
    elif ! daily_enabled; then
        die '所有维护项目均已关闭，请先选择需要启用的项目'
    fi
    daily_adopt "$target" '' "$selected"
}
