# 选择器只保留草稿。创建、恢复、删除和保存策略均在确认后由后端加锁。
backups_ui() {
    local UI_FOCUS=''
    local op
    while :; do
        ui_page '备份与恢复'
        cb_ui_space
        printf '  仅保存在本机，默认不加密。\n\n'
        ui_options 1 '创建备份' 2 '恢复备份' 3 '备份管理' 4 '自动备份策略'
        ui_options 5 '导出当前部署配置' 0 '返回主菜单'
        ui_choice op
        case $op in
            1) ui_run cb_ui_create ;;
            2) cb_ui_restore ;;
            3) ui_run cb_ui_manage ;;
            4) ui_run cb_ui_policy ;;
            5) ui_run profile_export_ui ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

profile_export_ui() {
    ui_page '备份与恢复 > 导出当前部署配置'
    ui_row '初装 JSON' '代理参数、DNS、通知、防护、维护计划与网络调优'
    ui_row '存放位置' '/root/ 下独立文件，权限 0600，不覆盖原初装文件'
    ui_row '未包含' '证书、网站文件、Bark 数据库、运行记录和系统账号'
    ui_warn '包含私钥、密码摘要和设备令牌。请加密保存，切勿分享或提交到仓库。'
    if ! yesno '确认导出到本机？' n; then return 0; fi
    ui_report
    profile_export
}

cb_ui_name() {
    case $1 in
        xray) printf 'Xray' ;; nginx) printf 'Nginx' ;; acme) printf '证书与 ACME' ;;
        agh) printf 'AdGuard Home' ;; bark) printf 'Bark' ;; system) printf '系统设置' ;;
        *) return 1 ;;
    esac
}
cb_ui_names() {
    local text='' label word
    local -a items=()
    read -r -a items <<<"$1"
    for word in "${items[@]}"; do
        label=$(cb_ui_name "$word") || return 1
        text+="${text:+、}$label"
    done
    if ((${#items[@]}==6)); then printf '全部 6 项'; else printf '%s' "${text:-无}"; fi
}

cb_ui_create() {
    local available
    available=$(cb_available) || die '未能读取可备份的组件'
    if [[ -z $available ]]; then ui_warn '本机没有可备份的受管组件。'; ui_pause; return 0; fi
    cb_ui_select create "$available" "$available"
}

# 固定编号。缺少的组件保留位置，避免在不同恢复点之间误选。
cb_ui_select() {
    local action=$1 available=$2 initial=$3 source=${4:-} i op key label
    local title submit disabled note='' input='' count=0 total=0 full=0 info UI_FOCUS=''
    local -a UI_ITEMS=([0]=返回上一级)
    local -a keys=('' xray nginx acme agh bark system) allow=(0) picked=(0) selected=()
    case $action in
        create) title='备份与恢复 > 创建备份'; submit='确认备份'; disabled='本机无数据' ;;
        restore) title='恢复备份 > 选择组件'; submit='预览恢复'; disabled='备份未包含或不可恢复' ;;
        scheduled) title='自动备份策略 > 定时备份范围'; submit='确认范围'; disabled='轻量模式不管理' ;;
        *) die '未知备份操作' ;;
    esac
    for i in {1..6}; do
        allow[i]=0 picked[i]=0
        key=${keys[i]}
        if [[ " $available " == *" $key "* ]]; then
            allow[i]=1
            total=$((total+1))
            if [[ " $initial " == *" $key "* ]]; then picked[i]=1; fi
        fi
    done
    ((total)) || die '找不到可选组件。'
    while :; do
        case $action in
            restore) info="  恢复点  $source"$'\n  仅恢复勾选项。若域名或路径有变，请核对关联组件。' ;;
            scheduled) info='  每日维护时，只备份已选且本机存在的组件。' ;;
            create)
                info='  本机保存，不加密。证书和连接凭据请妥善保管。'
                if [[ $note ]]; then info+=$'\n'"  备注  $note"; UI_ITEMS[8]=修改备注
                else UI_ITEMS[8]=添加备注; fi ;;
        esac
        count=0
        for i in {1..6}; do
            label=$(cb_ui_name "${keys[i]}")
            if ((!allow[i])); then UI_ITEMS[i]="[-] $label  $disabled"; continue; fi
            UI_ITEMS[i]="$(ui_mark "${picked[i]}") $label"
            count=$((count+picked[i]))
        done
        full=$((count==total))
        if ((full)); then UI_ITEMS[7]=取消全选; else UI_ITEMS[7]=全选可用组件; fi
        UI_ITEMS[9]="$submit（已选 $count 项）"
        if [[ $action == restore && -n ${CB_RESTORE_NOTES:-} ]]; then UI_ITEMS[9]+=$'\n'"$CB_RESTORE_NOTES"; fi
        ui_multi op "$title" "$info" 7
        case $op in
            [1-6])
                if ((allow[op])); then picked[op]=$((1-picked[op]))
                else ui_feedback "$disabled，无法选择。"; fi ;;
            7) for i in {1..6}; do picked[i]=$((allow[i] && !full)); done ;;
            8)
                if [[ $action != create ]]; then ui_warn '无效选项'; continue; fi
                IFS= read -r -p "$(ui_prompt '备注（最多 40 字，回车保留，- 清空）')" input || return 0
                if [[ $input == - ]]; then note=''
                elif [[ -n $input ]]; then
                    if [[ ${#input} -gt 40 || $input =~ [[:cntrl:]] ]]; then ui_feedback '备注过长或含控制字符。'
                    else note=$input; fi
                fi ;;
            9)
                if ((!count)); then ui_feedback '请至少选择一个组件。'; continue; fi
                selected=()
                for i in {1..6}; do if ((picked[i])); then selected+=("${keys[i]}"); fi; done
                case $action in
                    create)
                        if ((picked[5])); then ui_warn '含 Bark 设备注册库，请妥善保管。'; fi
                        yesno "创建所选 $count 项的本机备份？" n || { ui_feedback '已取消创建备份。'; return 0; }
                        cb_create "$note" "${selected[@]}" ;;
                    restore) cb_restore "$source" "${selected[@]}" ;;
                    scheduled) cb_ui_save_scope "$source" "${selected[*]}" ;;
                esac
                return ;;
            0)
                # 只有明确退出组件选择才回列表，恢复操作的返回码不参与导航。
                if [[ -t 0 && $action == restore && -n ${5:-} ]]; then printf -v "$5" '%s' 1; fi
                return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

# 候选项只来自同一次清单。保留稳定 ID，后端在提交时再验证原件。
cb_ui_inventory() {
    local listing id stamp reason bytes parts note names number
    local UI_LABEL_WIDTH=5
    local -n out_ids=$1
    out_ids=()
    if (($#>1)); then local -n out_lines=$2; out_lines=(); fi
    listing=$(cb_list 2>"$WORK/list-warnings" | python3 -I -c '
import json, re, sys, unicodedata
sys.tracebacklimit = 0
kinds={"manual":"手动","edit":"修改前","install":"安装或卸载前","uninstall":"卸载前","update":"更新前","restore":"恢复前","scheduled":"定时"}
for line in sys.stdin:
    if not line.strip(): continue
    p=json.loads(line)
    key=p["id"]
    if not re.fullmatch(r"[0-9]{8}-[0-9]{6}\.[a-zA-Z0-9]{8}",key):sys.exit(1)
    when=f"{key[:4]}-{key[4:6]}-{key[6:8]} {key[9:11]}:{key[11:13]}:{key[13:15]}"
    size=int(p["size"])
    for unit in ("B","KiB","MiB","GiB","TiB"):
        if size<1024 or unit=="TiB": break
        size/=1024
    note="".join(c for c in (p.get("note") or "")[:40] if not unicodedata.category(c).startswith("C"))
    items=p["components"]
    if not items or any(c not in ("xray","nginx","acme","agh","bark","system") for c in items):sys.exit(1)
    count=f"{size:.1f}" if (not float(size).is_integer() and size<10) else f"{size:.0f}"
    kind=kinds.get(p["kind"],"自动")+(" · 轻量" if p.get("mode")=="light" else "")
    print(key,when,kind,f"{count} {unit}"," ".join(items),note,sep="\t")
') || { cat "$WORK/list-warnings" >&2; die '备份清单读取失败，请检查备份目录和文件格式。'; }
    if [[ -z $listing ]]; then
        if [[ ${4:-} ]]; then ui_page "$4"; fi
        cat "$WORK/list-warnings" >&2
        printf '  暂无组件备份。\n'; return 0; fi
    if (($#==1)); then printf '  北京时间，最新的排在最前。\n\n'; fi
    while IFS=$'\t' read -r id stamp reason bytes parts note; do
        out_ids+=("$id")
        names=$(cb_ui_names "$parts")
        number=${#out_ids[@]}
        if (($#>1)); then
            if [[ -t 0 ]]; then number=$(((number-1)%$3+1)); fi
            out_lines+=("$(ui_row "$number" "$stamp" "$reason  $bytes"; ui_row '' "$names" "$note")")
        else ui_row "$number" "$stamp" "$reason  $bytes"; ui_row '' "$names" "$note"; fi
    done <<<"$listing"
    if (($#==1)); then cat "$WORK/list-warnings" >&2; fi
}
cb_ui_list() {
    local -a points
    cb_ui_inventory points
}
cb_ui_pick() {
    local UI_FOCUS='' CB_RESTORE_NOTES='' retry_op state
    local action=$1 title id selection scope page=0 i limit total size=9 back_to_list rc
    local -a points records retry_parts
    case $action in
        restore) title='备份与恢复 > 恢复备份' ;;
        details) title='备份管理 > 查看内容' ;;
        verify) title='备份管理 > 校验备份' ;;
        delete) title='备份管理 > 删除指定备份' ;;
        *) die '未知备份操作' ;;
    esac
    cb_ui_inventory points records "$size" "$title"
    total=${#points[@]}
    if ((!total)); then ui_pause; return 0; fi
    if [[ ! -t 0 ]]; then size=$total; fi
    while :; do
        ui_page "$title"
        printf '  北京时间，最新的排在最前。\n\n'
        limit=$((total-page<size ? total-page : size))
        for ((i=0;i<limit;i++)); do ui_nav_line "$((i+1))" "${records[page+i]}"; done
        if ((total>size)); then
            ui_nav_line '' "  第 $((page/size+1))/$(((total+size-1)/size)) 页"
            if ((page)); then ui_options P '上一页'; fi
            if ((page+size<total)); then ui_options N '下一页'; fi
        fi
        ui_options 0 '返回上一级'
        if [[ -s $WORK/list-warnings ]]; then ui_nav_line '' "$(<"$WORK/list-warnings")"; fi
        ui_choice selection
        case $selection in
            0) return 0 ;;
            n|N) if ((page+size<total)); then page=$((page+size)); UI_FOCUS=1; fi; continue ;;
            p|P) if ((page)); then page=$((page-size)); UI_FOCUS=1; fi; continue ;;
        esac
        if [[ ! $selection =~ ^[1-9][0-9]{0,6}$ || $selection -gt $limit ]]; then
            ui_feedback '编号无效，请重新选择。'
            continue
        fi
        id=${points[page+selection-1]}
        if [[ $action != restore ]]; then break; fi
        state=none
        if [[ -t 0 ]]; then state=$(cb_engine retry-state "$id") || return 1; fi
        if ! scope=$(cb_available "$id" restore menu 2>"$WORK/scope-warnings"); then
            if [[ $state == none ]]; then
                cat "$WORK/scope-warnings" >&2
                die '无法读取该恢复点，请重新选择。'
            fi
            scope=''
        fi
        CB_RESTORE_NOTES=$(<"$WORK/scope-warnings")
        if [[ $scope == 'retry: '* || $state != none ]]; then
            ui_page '恢复备份 > 待重试'
            ui_restore_point '恢复点' "$id"
            printf '%s\n\n' "$CB_RESTORE_NOTES"
            UI_FOCUS=0
            if [[ $scope == 'retry: '* ]]; then
                read -r -a retry_parts <<<"${scope#retry: }"
                ui_options 9 "预览恢复（已选 ${#retry_parts[@]} 项）"
                UI_FOCUS=9
            elif [[ $scope ]]; then
                ui_options 9 '重新选择原范围'
                UI_FOCUS=9
            fi
            if [[ $state != none ]]; then ui_options 2 '放弃重试记录（保留备份）'; fi
            ui_options 0 '返回上一级'
            ui_choice retry_op
            case $retry_op in
                0) UI_FOCUS=$selection; continue ;;
                2) [[ $state != none ]] || die '没有可放弃的重试记录。'
                   cb_single_abandon "$id" "$state"; return ;;
                9) [[ $scope ]] || die '上次选择的组件当前不可用。'
                   if [[ $scope == 'retry: '* ]]; then cb_restore "$id" "${retry_parts[@]}"; return; fi ;;
                *) die '未完成的恢复只能重试原范围。' ;;
            esac
        fi
        back_to_list=0
        cb_ui_select restore "$scope" "$scope" "$id" back_to_list
        rc=$?
        if ((rc || !back_to_list)); then return "$rc"; fi
    done
    case $action in
        details) ui_result cb_details "$id" ;;
        verify) ui_result cb_verify "$id" ;;
        delete) cb_delete "$id" ;;
    esac
}
# 恢复点选取与按组件组合分别处理。所有组件都用实际 ID，不能在确认时重新解析“最新”。
cb_ui_restore() {
    local -a action
    local op UI_FOCUS=''
    while :; do
        ui_page '备份与恢复 > 恢复备份'
        ui_options 1 '按恢复点恢复' 2 '按组件恢复' 0 '返回上一级'
        ui_choice op
        case $op in
            1) action=(cb_ui_pick restore) ;;
            2) action=(cb_ui_mix) ;;
            0) return 0 ;;
            *)
                ui_warn '无效选项'
                if [[ ${1:-} == cli && ! -t 0 ]]; then return 2; fi
                continue ;;
        esac
        # 管道驱动的 --restore 每次执行一次，直接透传恢复结果。
        if [[ ${1:-} == cli && ! -t 0 ]]; then "${action[@]}"; return; fi
        ui_run "${action[@]}"
    done
}

ui_restore_point() {
    local UI_LABEL_WIDTH=14
    if ((2+UI_LABEL_WIDTH+${#2}>=${UI_COLS:-80})); then printf '  %s\n    %s\n' "$1" "$2"
    else ui_row "$1" "$2"; fi
}

cb_ui_mix_resume() {
    local spec=$1 item key label op UI_FOCUS=''
    local -a pairs selected=()
    IFS=, read -r -a pairs <<<"${spec#mix:}"
    ui_page '按组件恢复 > 待重试'
    printf '  上次恢复未完成，来源已锁定。\n\n'
    for item in "${pairs[@]}"; do
        key=${item%%=*}
        label=$(cb_ui_name "$key") || die '恢复记录中的组件无效。'
        selected+=("$key")
        ui_restore_point "$label" "${item#*=}"
    done
    printf '\n'
    ui_options 1 '继续恢复' 2 '放弃重试记录' 0 '返回上一级'
    ui_choice op
    case $op in
        1) cb_restore "$spec" "${selected[@]}" ;;
        2) cb_mix_abandon "$spec" ;;
        0) return 0 ;;
        *) ui_warn '无效选项' ;;
    esac
}

# 混合来源只从本次校验通过的清单选择。相同秒内的不同恢复点通过尾号区分。
cb_ui_mix_source() {
    local i=$1 label=$2 key=$3 page=0 limit size=9 j num id mark op text UI_FOCUS=''
    local -a points=()
    read -r -a points <<<"${sources[i]}"
    local total=${#points[@]}
    if [[ ! -t 0 ]]; then size=$total; fi
    for j in "${!points[@]}"; do
        if [[ ${points[j]} == "${chosen[i]}" ]]; then
            page=$((j/size*size))
            UI_FOCUS=$((j-page+1))
        fi
    done
    while :; do
        ui_page "更换恢复点 > $label"
        printf '  北京时间，✓ 为当前来源。\n\n'
        limit=$((total-page<size ? total-page : size))
        for ((j=0;j<limit;j++)); do
            num=$((j+1)) id=${points[page+j]} mark=' '
            if [[ $id == "${chosen[i]}" ]]; then mark='✓'; fi
            text=${legend[$key=$id]}
            ui_options "$num" "$mark ${text:0:19}"$'\n'"       ${id#*.}  ${text:21}"
        done
        if ((total>size)); then
            ui_nav_line '' "  第 $((page/size+1))/$(((total+size-1)/size)) 页"
            if ((page)); then ui_options P '上一页'; fi
            if ((page+size<total)); then ui_options N '下一页'; fi
        fi
        ui_options 0 '返回上一级'
        ui_choice op
        case $op in
            0) return 0 ;;
            n|N) if ((page+size<total)); then page=$((page+size)); UI_FOCUS=1; fi ;;
            p|P) if ((page)); then page=$((page-size)); UI_FOCUS=1; fi ;;
            *)
                if [[ $op =~ ^[1-9][0-9]{0,6}$ && $op -le $limit ]]; then
                    chosen[i]=${points[page+op-1]}
                    if [[ ${4:-} ]]; then printf -v "$4" '%s' 1; fi
                    return 0
                fi
                ui_feedback '编号无效，请重新选择。' ;;
        esac
    done
}

# 从 8 进入时单独保存组件列表的焦点，退出后回到 8。
ui_mix_picker() {
    local i op edited=0 UI_FOCUS=''
    while :; do
        ui_page '更换恢复点 > 选择组件'
        for i in {1..6}; do
            if [[ ${chosen[i]:-} ]]; then ui_options "$i" "$(cb_ui_name "${keys[i]}")"; fi
        done
        ui_options 0 '返回上一级'
        ui_choice op
        if [[ $op == 0 ]]; then return 0; fi
        if [[ ! $op =~ ^[1-6]$ || ! ${chosen[op]:-} ]]; then ui_feedback '请选择可用组件。'; return 0; fi
        cb_ui_mix_source "$op" "$(cb_ui_name "${keys[op]}")" "${keys[op]}" edited
        if ((edited)) || [[ ! -t 0 ]]; then return 0; fi
    done
}

cb_ui_mix() {
    local pending listing key id reason part text op i count=0 total=0 spec label info UI_FOCUS=''
    local manifests='' CB_RESTORE_NOTES='' stamp light=0
    local -a skipped=() causes=() warnings=()
    local -a keys=('' xray nginx acme agh bark system) picked=() sources=() chosen=() selected=()
    local -a UI_ITEMS=([0]=返回上一级)
    local -A legend=() kinds=([manual]=手动 [edit]=修改前 [install]=装卸前 [update]=更新前 [restore]=恢复前 [scheduled]=定时)
    pending=$(cb_engine pending-mix) || die '无法读取上次恢复记录。'
    if [[ $pending ]]; then cb_ui_mix_resume "$pending"; return; fi
    if [[ -t 0 && -t 1 ]]; then ui_screen; printf '  正在校验组件备份，请稍候…\n'; fi
    listing=$(cb_engine choices menu) || die '无法校验组件备份。'
    if [[ ! $listing ]]; then ui_warn '暂无通过校验的组件备份。'; ui_pause; return 0; fi
    while IFS=$'\t' read -r key id reason part; do
        if [[ $key == manifest && $reason == skip ]]; then
            manifests+="${manifests:+$'\n'}  已略过异常恢复点 $id"
            continue
        fi
        for i in {1..6}; do
            [[ $key == "${keys[i]}" ]] || continue
            if [[ $reason == skip ]]; then
                # 只统计排在首个可用副本前的记录。旧的坏包不代表默认选择发生回退。
                if [[ ! ${chosen[i]:-} ]]; then
                    skipped[i]=$((${skipped[i]:-0}+1))
                    if [[ "、${causes[i]:-}、" != *"、$part、"* ]]; then causes[i]+="${causes[i]:+、}$part"; fi
                fi
                break
            fi
            if [[ ! ${chosen[i]:-} ]]; then
                chosen[i]=$id picked[i]=1
                if [[ $key == xray && $part == light ]]; then light=1; fi
                total=$((total+1))
            fi
            sources[i]+="${sources[i]:+ }$id"
            text="${id:0:4}-${id:4:2}-${id:6:2} ${id:9:2}:${id:11:2}:${id:13:2}  ${kinds[$reason]}"
            if [[ $part == data ]]; then text+=' · 仅数据'; fi
            if [[ $part == light ]]; then text+=' · 轻量'; fi
            legend[$key=$id]=$text
            break
        done
    done <<<"$listing"
    # 空机可能同时有两种部署的历史备份。默认组合不混入与轻量 Xray 无关的站点、证书和推送。
    if ((light)); then picked[2]=0 picked[3]=0 picked[5]=0; fi
    for i in {1..6}; do
        if [[ ${skipped[i]:-} ]]; then
            warnings[i]="已跳过 ${skipped[i]} 份（${causes[i]}）"
        fi
    done
    if ((!total)); then
        if [[ $manifests ]]; then ui_warn "$manifests"; fi
        for i in "${!warnings[@]}"; do ui_warn "$(cb_ui_name "${keys[i]}")  ${warnings[i]}"; done
        ui_warn '暂无通过校验的组件备份。'; ui_pause; return 0
    fi
    info=$'  默认选最新可用备份（北京时间）\n  自动备份取自变更前，定时除外。'
    if [[ -t 0 ]]; then info+=$'\n  数字或空格勾选，回车换来源。'; fi
    while :; do
        count=0
        for i in {1..6}; do
            key=${keys[i]} label=$(cb_ui_name "$key")
            if [[ ! ${chosen[i]:-} ]]; then
                UI_ITEMS[i]="[-] $label  暂无可用备份"
                if [[ ${warnings[i]:-} ]]; then UI_ITEMS[i]+=$'\n    '"${warnings[i]}"; fi
                continue
            fi
            text=${legend[$key=${chosen[i]}]}
            label="$(ui_mark "${picked[i]}") $label"
            ui_cells "$text"
            if ((UI_WIDTH+23<${UI_COLS:-80})); then UI_ITEMS[i]="$(ui_pad "$label" 18)$text"
            else
                if [[ $text == *' · 仅数据' ]]; then label+=' · 仅数据'; text=${text%' · 仅数据'}; fi
                UI_ITEMS[i]="$label"$'\n'"    $text"
            fi
            if [[ ${warnings[i]:-} ]]; then UI_ITEMS[i]+=$'\n    '"${warnings[i]}"; fi
            count=$((count+picked[i]))
        done
        if ((count==total)); then UI_ITEMS[7]=取消全选; else UI_ITEMS[7]=全选可用组件; fi
        UI_ITEMS[8]=更换恢复点
        UI_ITEMS[9]="预览恢复（已选 $count 项）"
        if [[ $manifests ]]; then UI_ITEMS[9]+=$'\n'"$manifests"; fi
        ui_multi op '恢复备份 > 按组件恢复' "$info" 7 source
        case $op in
            [1-6])
                if [[ ${chosen[op]:-} ]]; then picked[op]=$((1-picked[op]))
                else ui_feedback '该组件暂无可用备份。'; fi ;;
            7)
                for i in {1..6}; do
                    if [[ ${chosen[i]:-} ]]; then picked[i]=$((count!=total)); fi
                done ;;
            8) ui_mix_picker ;;
            source:[1-6])
                i=${op#source:}
                cb_ui_mix_source "$i" "$(cb_ui_name "${keys[i]}")" "${keys[i]}" ;;
            9)
                if ((!count)); then ui_feedback '请至少选择一个组件。'; continue; fi
                spec='' CB_RESTORE_NOTES=$manifests
                for i in {1..6}; do
                    if ((${picked[i]:-0})); then
                        selected+=("${keys[i]}")
                        spec+="${spec:+,}${keys[i]}=${chosen[i]}"
                        if [[ ${warnings[i]:-} ]]; then
                            stamp=${legend[${keys[i]}=${chosen[i]}]}
                            CB_RESTORE_NOTES+="${CB_RESTORE_NOTES:+$'\n  '}$(cb_ui_name "${keys[i]}")  ${warnings[i]}  选用 ${stamp:0:19}"
                        fi
                    fi
                done
                cb_restore "mix:$spec" "${selected[@]}"
                return ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

cb_ui_manage() {
    local UI_FOCUS=''
    local op
    while :; do
        ui_page '备份与恢复 > 备份管理'
        ui_options 1 '列出备份' 2 '查看备份内容' 3 '校验备份'
        ui_options 4 '删除指定备份' 5 '按策略清理过期自动备份' 0 '返回上一级'
        ui_choice op
        case $op in
            1) ui_result -t '备份管理 > 备份列表' cb_ui_list ;;
            2) ui_run cb_ui_pick details ;;
            3) ui_run cb_ui_pick verify ;;
            4) ui_run cb_ui_pick delete ;;
            5) ui_run cb_prune ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

cb_ui_scheduled_names() {
    local scope=$1 key
    if light_installed; then
        scope=" $scope "
        for key in nginx acme bark; do scope=${scope/ "$key" / }; done
    fi
    cb_ui_names "$scope"
}
cb_ui_save_scope() {
    local old=$1 scope=$2 before new
    local light=0
    if light_installed; then light=1; fi
    new=$(jq -ce --arg parts "$scope" --argjson light "$light" '
        .components=($parts|split(" ")) + (if $light==1 then [.components[] | select(.=="nginx" or .=="acme" or .=="bark")] else [] end)' <<<"$old")
    if jq -e --argjson other "$new" '(.components|sort)==($other.components|sort)' <<<"$old" >/dev/null; then
        ui_feedback '定时备份范围没有变化。'
        return 0
    fi
    before=$(jq -er '.components|join(" ")' <<<"$old")
    ui_row '原范围' "$(cb_ui_scheduled_names "$before")"
    ui_row '新范围' "$(cb_ui_names "$scope")"
    if [[ $(jq -r .scheduled <<<"$old") != true ]]; then log '  仅保存范围，定时备份仍关闭。'; fi
    yesno '保存定时备份范围？' n || { ui_feedback '已取消，定时备份范围未修改。'; return 0; }
    cb_policy_save "$new" "$old"
}
cb_ui_policy_edit() {
    local old=$1 key=$2 label=$3 current=$4 new next='' at=''
    case $key in
        components)
            local allowed='xray nginx acme agh bark system'
            if light_installed; then allowed='xray agh system'; fi
            cb_ui_select scheduled "$allowed" "$current" "$old"; return ;;
        keep)
            ask next "每个组件保留的自动备份数（1–99，回车保留 $current）"
            if [[ -z $next || $next == "$current" ]]; then ui_feedback '保留数量没有变化。'; return 0; fi
            if [[ ! $next =~ ^[1-9][0-9]?$ ]]; then ui_feedback '请输入 1–99 之间的整数。'; return 0; fi
            ui_row '自动备份' "每个组件保留 $current 份 → $next 份"
            log '  手动备份、各组件最新完整副本和最近一组新机部署文件不参与清理。'
            yesno '确认修改保留数量？' n || { ui_feedback '已取消，保留数量未修改。'; return 0; } ;;
        edit|update|install|restore|scheduled|dedup)
            if [[ $current == true ]]; then next=false; else next=true; fi
            if [[ $key == scheduled && $next == true ]]; then
                if ! at=$(daily_checked_time); then
                    ui_warn '请先在 5 → 3 启用每日维护并核对计划，然后再开启定时备份。'
                    ui_pause
                    return 0
                fi
                ui_row '执行时间' "$at（北京时间）" '随每日维护执行'
                ui_row '定时范围' "$(cb_ui_scheduled_names "$(jq -er '.components|join(" ")' <<<"$old")")"
            elif [[ $key != dedup && $key != scheduled && $next == false ]]; then
                ui_warn "关闭后，$label 不再自动留存恢复点。"
            fi
            ui_toggle_confirm "$label" "$current" || { ui_feedback '已取消，自动备份策略未修改。'; return 0; } ;;
        *) die '未知策略项' ;;
    esac
    new=$(jq -ce --arg k "$key" --argjson v "$next" '.[$k]=$v' <<<"$old")
    cb_policy_save "$new" "$old"
}
cb_ui_policy() {
    local UI_FOCUS=''
    # shellcheck disable=SC2034
    local op json row at i UI_LABEL_WIDTH=12
    local -a keys=('' edit update install restore scheduled components keep dedup)
    local -a labels=('' '修改配置前' '更新程序前' '卸载或重装前' '恢复备份前' '定时备份' '定时备份范围' '保留数量' '跳过重复内容')
    local -a values=()
    need jq
    while :; do
        json=$(cb_policy) || die '读取自动备份策略失败'
        row=$(jq -er '[0,.edit,.update,.install,.restore,.scheduled,(.components|join(" ")),.keep,.dedup]|@tsv' <<<"$json")
        IFS=$'\t' read -r -a values <<<"$row"
        ((${#values[@]}==9)) || die '备份策略缺少组件范围或其他参数'
        ui_page '备份与恢复 > 自动备份策略'
        if at=$(daily_checked_time); then ui_row '每日维护' "$at（北京时间）"
        elif [[ $? == 2 ]]; then ui_row '每日维护' '计划待核对，定时备份不会执行'
        else ui_row '每日维护' '未启用，定时备份不会执行'; fi
        ui_row '定时范围' "$(cb_ui_scheduled_names "${values[6]}")"
        ui_row '手动备份' '保留至手动删除'
        ui_row '清理保护' '各组件最新完整副本' '同一恢复点的 Xray、Nginx 和 ACME 最新完整组合'
        printf '\n'
        for i in 1 2 3 4 5; do ui_options "$i" "$(ui_toggle "${labels[i]}" "${values[i]}")"; done
        ui_options 6 '选择定时备份组件' 7 "自动备份保留数量  每个组件 ${values[7]} 份"
        ui_options 8 "$(ui_toggle "${labels[8]}" "${values[8]}")" 0 '返回上一级'
        ui_choice op
        case $op in
            0) return 0 ;;
            [1-8]) ui_run cb_ui_policy_edit "$json" "${keys[op]}" "${labels[op]}" "${values[op]}" ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
