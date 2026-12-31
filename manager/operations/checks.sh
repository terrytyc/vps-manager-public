stack_check_settings() {
    # 调用方在独立子进程中继续使用本次校验通过的参数。
    # 复用部署向导的只读参数校验。新机可以尚未安装 Xray 或 Geo。
    read_state "$1" || return 1
    validate_settings fields || return 1
    # 轻量恢复由 cb_light_inbounds 渲染一次，并与归档中的 DNS 比对。
    if [[ $MODE != light ]]; then render_dns >/dev/null 2>&1 || return 1; fi
}
