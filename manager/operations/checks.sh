stack_check_settings() (
    # 复用部署向导的只读参数校验。新机可以尚未安装 Xray 或 Geo。
    read_state "$1" || return 1
    validate_settings fields || return 1
    render_dns >/dev/null 2>&1 || return 1
)
