# 自动维护。调用端负责互斥锁及 WORK 目录清理。
xm_fetch() {
    curl -qfsSL --proto '=https' --proto-redir '=https' --connect-timeout 12 \
        --max-time 180 --retry 3 --retry-delay 3 -o "$2" "$1"
}

xm_release() {
    local repo=$1 meta=$2 tag
    xm_fetch "https://api.github.com/repos/$repo/releases/latest" "$meta" || return 1
    tag=$(jq -er '.tag_name | select(type=="string")' "$meta") || return 1
    [[ $tag =~ ^v?[0-9]+(\.[0-9]+)*$ ]] || return 1
    printf '%s\n' "$tag"
}

# 下载地址及 SHA-256 来自同一发布记录，拒绝缺失摘要的文件。
xm_asset() {
    local repo=$1 meta=$2 tag=$3 name=$4 dst=$5 current=${6:-} sum
    sum=$(jq -er --arg n "$name" '.assets[] | select(.name==$n) | .digest' "$meta") || return 1
    [[ $sum =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    if [[ -s $current ]] && printf '%s  %s\n' "${sum#sha256:}" "$current" | sha256sum -c --status; then
        return 0
    fi
    xm_fetch "https://github.com/$repo/releases/download/$tag/$name" "$dst" || return 1
    printf '%s  %s\n' "${sum#sha256:}" "$dst" | sha256sum -c --status
}

# 只接受发布版本号。缺失的旧记录和同版文件修复不显示升级箭头。
xm_updated() {
    local old=$1 new=$2 pattern='^v?[0-9]+(\.[0-9]+)*$'
    if [[ ! $new =~ $pattern ]]; then printf '已更新'
    elif [[ ! $old =~ $pattern ]]; then printf '已更新 当前 %s' "$new"
    elif [[ ${old#v} == "${new#v}" ]]; then printf '已更新 %s（同版文件更新）' "$new"
    else printf '已更新 %s → %s' "$old" "$new"; fi
}
xm_geo() {
    local u=$1 repo=Loyalsoldier/v2ray-rules-dat tag name
    tag=$(xm_release "$repo" "$u/geo.json") || return 1
    if [[ -z ${batch_origin:-} ]]; then log "核对 GeoIP 和 GeoSite $tag"; fi
    for name in geoip.dat geosite.dat; do
        xm_asset "$repo" "$u/geo.json" "$tag" "$name" "$u/$name" "$SHARE/$name" || return 1
    done
    printf '%s\n' "$tag" > "$u/geo_ver.txt"
}

xm_core() {
    local u=$1 mode=${2:-update} repo=XTLS/Xray-core tag zip arch version='' got
    case $(uname -m) in
        x86_64|amd64) arch=64 ;;
        aarch64|arm64) arch=arm64-v8a ;;
        *) log "未支持的 CPU 架构"; return 1 ;;
    esac
    tag=$(xm_release "$repo" "$u/core.json") || return 1
    if [[ -x $XRAY ]]; then
        version=$("$XRAY" version | awk 'NR==1 {print $2}') || return 1
    fi
    if [[ -n ${batch_origin:-} ]]; then
        if [[ -n $version && $version == "${tag#v}" ]]; then batch_versions+="${batch_versions:+  }Xray $version"; fi
    elif [[ $version == "${tag#v}" ]]; then log "核对 Xray $version"
    else log "核对 Xray ${version:-未安装} → $tag"; fi
    if [[ -n $version && $(printf '%s\n' "$version" "${tag#v}" | sort -V | tail -1) == "$version" ]]; then
        if [[ $mode != reinstall ]]; then return 0; fi
        [[ $version == "${tag#v}" ]] || { log "本机 Xray 版本高于稳定版，拒绝降级"; return 1; }
    fi
    if [[ $mode == reinstall ]]; then
        jq -e '.draft == false and .prerelease == false' "$u/core.json" >/dev/null || return 1
    fi
    zip="Xray-linux-$arch.zip"
    xm_asset "$repo" "$u/core.json" "$tag" "$zip" "$u/$zip" || return 1
    unzip -p "$u/$zip" xray > "$u/xray" || return 1
    chmod 0755 "$u/xray" || return 1
    got=$("$u/xray" version | awk 'NR==1 {print $2}') || return 1
    [[ $got == "${tag#v}" ]] || return 1
    if [[ -n ${3:-} ]]; then printf -v "$3" '%s' "$(xm_updated "$version" "$got")"; fi
}

xm_install() {
    local src=$1 dst=$2 mode=$3 tmp
    tmp=$(mktemp "$dst.new.XXXXXXXX") || return 1
    if ! install -m "$mode" "$src" "$tmp" || ! mv -fT -- "$tmp" "$dst"; then
        rm -f -- "$tmp"
        return 1
    fi
}

xm_update_health() (
    systemctl is-active --quiet xray || return 1
    if [[ -f $STATE_DIR/settings.json && -f $CONF/01_reality_vision_443.json ]]; then
        require_v2 || return 1
        health || return 1
    fi
)

xm_apply_update() (
    local u=$1 i dst name mode tmp committed=0
    shift
    local -a pending_files=("$@") destinations=() staged=()
    # 在目标目录创建替换文件，所有文件均就绪后才改动现有文件。
    trap '
        for tmp in "${staged[@]}"; do rm -f -- "$tmp"; done
        if [[ $committed == 1 ]]; then
            log "本次更新未完成，文件可能已部分切换。请手动核对 Xray 版本、Geo 文件及 journalctl -u xray"
        fi
    ' EXIT
    trap 'exit 1' HUP INT TERM
    for name in "${pending_files[@]}"; do
        if [[ $name == xray ]]; then dst=$XRAY; mode=0755; else dst=$SHARE/$name; mode=0644; fi
        [[ ! -e $dst || -f $dst ]] || { log "目标不是普通文件 $dst"; return 1; }
        destinations+=("$dst")
        tmp=$(mktemp "$dst.new.XXXXXXXX") || return 1
        staged+=("$tmp")
        install -m "$mode" -- "$u/$name" "$tmp" || return 1
    done
    committed=1
    for i in "${!pending_files[@]}"; do
        mv -fT -- "${staged[i]}" "${destinations[i]}" || return 1
    done
    committed=0
)

# 将文件更新与服务检查分开，即使没有新版本也检查当前状态。
maintain() (
    local action=$1 u outcome=failed restart=0 update_rc=0
    if [[ $action == bootstrap ]]; then
        u=$(mktemp -d "$WORK/upgrade.XXXXXXXX") || return 1
        trap '[[ $u == "$WORK"/upgrade.???????? ]] && rm -rf -- "$u"' EXIT
        xm_update_files bootstrap "$u"
        return
    fi
    # 手动与定时共用更新、进程核对、待应用和结果记录。只对本次选中的项目补应用。
    local DAILY_XRAY=false DAILY_GEO=false XM_CORE_RESULT=失败 XM_GEO_RESULT=失败
    local cert_restarted=0 os_pending=0 before_pid='' before_id='' pending_retry=0 pending_error='' install_missing=0
    case $action in
        all) DAILY_XRAY=true DAILY_GEO=true ;;
        core) DAILY_XRAY=true ;;
        geo) DAILY_GEO=true ;;
        *) die "无效维护模式 $action" ;;
    esac
    batch_xray_files
    batch_xray_apply manual
)

xray_removed() {
    local marker=$STATE_DIR/xray.removed
    [[ -f $marker && ! -L $marker && $(<"$marker") == removed ]]
}
xray_intentionally_absent() {
    xray_removed && [[ ! -e $UNIT && ! -L $UNIT && ! -e $XRAY && ! -L $XRAY ]]
}
xray_unit_absent() {
    local overrides
    [[ $(systemctl show -p LoadState --value xray) == not-found &&
       $(systemctl show -p ActiveState --value xray) == inactive ]] || return 1
    overrides=$(systemctl show -p DropInPaths --value xray) && [[ -z $overrides ]]
}
managed_backend_present() {
    bark_managed || { [[ -x $AGH_BIN ]] && component_agh_managed >/dev/null 2>&1; }
}
# 旧版一次移除 Xray、配置和 Nginx 会清除卸载标记。仅后端维护和诊断兼容这种状态。
# 任何残留配置、异常标记或其他 Xray 单元都不能据此视为主动卸载。
xray_absent_for_apps() {
    if xray_intentionally_absent; then return 0; fi
    local path
    for path in "$STATE_DIR/xray.removed" "$STATE_DIR/settings.json" "$STATE_DIR/uninstalled.json" \
                "$UNIT" "$XRAY" "$CONF" "${ROTATE:-}"; do
        [[ -n $path && ! -e $path && ! -L $path ]] || return 1
    done
    light_paths_clear && managed_backend_present && xray_unit_absent
}
# 分项卸载时保留的 HTTP-01 站点不再提供本机 TLS。
retained_http_only() {
    xray_intentionally_absent && [[ -f $SITE && ! -L $SITE ]] &&
        grep -Fq 'location ^~ /.well-known/acme-challenge/' "$SITE" &&
        ! grep -Eq '^[[:space:]]*(ssl_certificate[[:space:]]|listen[[:space:]].*ssl)' "$SITE"
}
xm_update_files() {
    local action=$1 u=$2 name bin=$XRAY failed=0 geo_changed=0 core_changed=0
    local core_report=已更新 geo_report=已更新 geo_old='' geo_new=''
    local -a changes=() linked_geo=()
    local marker=$STATE_DIR/xray.pending-update old_pending=$u/before.pending
    case $action in all|core|geo|bootstrap) ;; *) die "无效维护模式 $action" ;; esac
    # 分项卸载可以保留配置。普通更新不能只装回二进制，Geo 发布也需要 Xray 校验。
    if [[ $action != bootstrap && ( ! -x $XRAY || ! -f $UNIT ) ]]; then
        install_missing=1
        if xray_removed || [[ -f $STATE_DIR/uninstalled.json ]]; then
            pending_error='Xray 已卸载，请先通过 1 → 1 重新安装'
        else
            pending_error='缺少 Xray 程序或服务单元，请先通过 1 → 1 完成安装'
        fi
        return 2
    fi
    # 仅在校验和写入都完成后才标记变更，允许某一个发布源失败后仍汇报另一个的结果。
    if [[ $action == all || $action == geo ]]; then XM_GEO_RESULT=失败; fi
    if [[ $action == all || $action == core ]]; then XM_CORE_RESULT=失败; fi
    mkdir -p "$SHARE" "$(dirname "$XRAY")" || return 1
    if [[ $action == all || $action == geo || ( $action == bootstrap && ( ! -s $SHARE/geoip.dat || ! -s $SHARE/geosite.dat ) ) ]]; then
        if xm_geo "$u"; then
            if [[ -f $SHARE/geo_ver.txt ]]; then geo_old=$(<"$SHARE/geo_ver.txt"); fi
            if [[ -s $u/geo_ver.txt ]]; then geo_new=$(<"$u/geo_ver.txt"); fi
            geo_state=unchanged; XM_GEO_RESULT=无变化
            for name in geoip.dat geosite.dat geo_ver.txt; do
                if [[ -s $u/$name ]] && ! cmp -s "$SHARE/$name" "$u/$name"; then
                    geo_state=failed; XM_GEO_RESULT=失败
                    changes+=("$name")
                    if [[ $name == *.dat ]]; then geo_changed=1; fi
                fi
            done
            if [[ $geo_state != unchanged ]]; then
                geo_report=$(xm_updated "$geo_old" "$geo_new")
            elif [[ -n ${batch_origin:-} && -n $geo_new ]]; then
                batch_versions+="${batch_versions:+  }Geo $geo_new"
            fi
        else
            log "Geo 发布信息、下载或校验失败，保留已有规则库"
            failed=1
        fi
    fi
    if [[ $action == all || $action == core || ( $action == bootstrap && ! -x $XRAY ) ]]; then
        if xm_core "$u" update core_report; then
            if [[ -x $u/xray ]]; then
                changes+=(xray)
                bin=$u/xray
                core_changed=1
            else
                core_state=unchanged; XM_CORE_RESULT=无变化
            fi
        else
            log "Xray 发布信息、下载或校验失败，保留已有内核"
            failed=1
        fi
    fi
    if [[ $action == bootstrap && $failed == 1 ]]; then return 1; fi
    if (( ${#changes[@]} == 0 )); then
        if (( ! failed )); then outcome=unchanged; fi
        return "$failed"
    fi
    if [[ $action != bootstrap ]] && (( core_changed || geo_changed )); then
        mkdir -p "$u/share" || return 1
        cp -as "$SHARE/." "$u/share/" || return 1
        for name in "${changes[@]}"; do
            if [[ $name == *.dat ]]; then cp --remove-destination -- "$u/$name" "$u/share/" || return 1; fi
        done
        xray_check "$bin" "$CONF" "$u/share" || return 1
        if systemctl is-active --quiet xray; then
            restart=$core_changed
            for name in "${changes[@]}"; do
                [[ $name == *.dat ]] || continue
                if jq -es --arg db "${name%.dat}" '
                    any(.. | strings | ascii_downcase;
                        startswith($db + ":") or startswith("!" + $db + ":") or
                        (test("^ext(-ip|-domain)?:") and (split(":")[1] == ($db + ".dat"))))' \
                    "$CONF"/*.json >/dev/null; then
                    restart=1
                    linked_geo+=("$name")
                elif [[ $? != 1 ]]; then
                    log "无法检查 Geo 引用，取消更新"
                    return 1
                fi
            done
        fi
    fi
    if [[ $action != bootstrap ]] && ((core_changed)); then
        cb_before update xray || { restart=0; log 'Xray 更新前备份失败，未覆盖程序'; return 1; }
    fi
    # 先确认待应用记录已落盘。即使发布后进程意外退出，下次也能识别尚未加载的版本。
    if [[ $action != bootstrap ]] && ((restart)); then
        if [[ -f $marker && ! -L $marker ]] && ! cp -- "$marker" "$old_pending"; then
            pending_error='无法留存原待应用记录，未切换文件'
            return 1
        fi
        update_kind=$core_changed
        if ((core_changed && ${#linked_geo[@]})); then update_kind=both; fi
        batch_xray_pending "$update_kind"
        if [[ -n $pending_error ]]; then
            pending_error+='，未切换文件'
            restart=0
            return 1
        fi
    fi
    if ! xm_apply_update "$u" "${changes[@]}"; then
        if [[ $action != bootstrap ]] && ((restart)); then
            # 核心最后切换。仅已实际发布、且被配置引用的 Geo 才新增补应用需求。
            local published=0
            for name in "${linked_geo[@]}"; do
                if cmp -s "$u/$name" "$SHARE/$name"; then published=1; break; fi
            done
            if ((published)); then
                XM_GEO_RESULT='已有文件切换'
                outcome=partial
                batch_xray_pending 0 "$old_pending"
                if [[ -z $pending_error ]]; then pending_error='文件仅部分发布，已保留 Geo 待应用记录'; fi
            elif [[ -f $old_pending ]]; then
                pending_error='文件切换失败，保留原待应用记录'
                xm_install "$old_pending" "$marker" 0600 || pending_error='文件切换失败，原待应用记录恢复失败，请核对'
            else
                pending_error='文件切换失败，无新增待应用项'
                rm -f -- "$marker" || pending_error='文件切换失败，待应用记录清理失败，请核对'
            fi
        fi
        return 1
    fi
    for name in "${changes[@]}"; do
        if [[ $name == xray ]]; then
            XM_CORE_RESULT=$core_report; core_state=version; core_delta=${core_report#已更新 }
        else
            XM_GEO_RESULT=$geo_report; geo_state=version; geo_delta=${geo_report#已更新 }
        fi
    done
    if (( failed )); then outcome=partial; else outcome=updated; fi
    if [[ $action == bootstrap ]]; then log "已更新 ${changes[*]}"; fi
    return "$failed"
}
