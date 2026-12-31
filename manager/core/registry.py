"""Compile one command, routing and endpoint catalog to native Bash.
The resulting launcher needs neither Python nor jq for --help or error handling.
"""
from dataclasses import dataclass
from shlex import quote

@dataclass(frozen=True)
class Command:
    option: str
    handler: str
    summary: str
    scope: str = 'work'
    arguments: str = ''

COMMANDS = (
    Command('help','usage','显示帮助','public'),
    Command('status','status','查看运行状态','public'),
    Command('speed','speed_begin; speed_monitor','实时网速、均值和峰值'),
    Command('jobs','job_status 2>&1','查看维护时间和上次结果','direct'),
    Command('check','diagnose','校验运行环境和关联服务','read'),
    Command('health','patrol_cli','实时健康巡检，刷新首页缓存，不更新组件、不推送'),
    Command('audit','audit_install','核对安装模板、权限、证书与防护','read'),
    Command('preview','preview_config','预览并校验候选配置'),
    Command('os-check','run_os_check','核对系统更新和重启条件'),
    Command('host-align','host_align','预览并整理重复的主机配置'),
    Command('check-acme','check_acme','检查证书及续期任务','read'),
    Command('deploy','stack_deploy','整机部署，新机非交互安装读取 /root/vps-install.json','deploy'),
    Command('adopt','stack_deploy adopt','接管已有的服务组合'),
    Command('sync-bark','sync_bark; firewall_sync','同步 Bark 站点及防火墙','locked'),
    Command('repair-agh','agh_repair','修复 AdGuard Home 账号、权限和开机自启，保留当前停止状态','locked'),
    Command('reload-cert','reload_cert','证书更新回调，仅处理关联服务','direct'),
    Command('check-update','script_update check','检查公开仓库的管理脚本更新'),
    Command('update-script','script_update apply','从公开仓库更新管理脚本，确认后替换'),
    Command('update-core','maintain core','更新 Xray','locked'),
    Command('update-geo','maintain geo','更新 GeoIP 和 GeoSite','locked'),
    Command('maintenance','maintain all','合并更新 Xray 和 Geo','locked'),
    Command('update-os','batch_run os','手动维护系统，按需重启'),
    Command('job-rotation','job_rotation','安装并校验日志轮转','locked'),
    Command('daily','batch_run','执行已启用的维护项目，可能重启整机'),
    Command('schedule','set_schedule "$1" "$'+'{2-}"','设置每日维护时间（北京时间）','locked','HH:MM [项目]'),
    Command('backup','cb_create "" "$@"','创建组件备份，省略时选择全部','work','[组件…]'),
    Command('export-profile','profile_export','将当前部署导出为独立的初装 JSON，含敏感信息'),
    Command('list-backups','cb_cli_list','列出恢复点','direct'),
    Command('verify-backup','cb_verify "$1"','校验恢复点','direct','编号'),
    Command('restore','cb_cli_restore "$@"','预览后按选择恢复','work','[编号 [组件…]]'),
    Command('guard','guard_cli "$@"','查看、配置或紧急停用防护','direct','操作 [参数…]'),
    Command('guard-notify','guard_notify','','direct'),
)

MENUS = (
    ('组件安装与卸载','install_ui'),('Xray 管理','nodes_ui'),('DNS 管理','dns_admin_ui'),
    ('站点管理','website_ui'),('系统维护','system_ui'),('备份与恢复','backups_ui'),
    ('安全防护','guard_ui'),
)

@dataclass(frozen=True)
class Endpoint:
    name: str
    network: str
    security: str
    listener: str
    external: str
    kind: str
    path: str

ENDPOINTS=(
    Endpoint('Reality_Vision_443','tcp','reality','443','443','front',''),
    Endpoint('Reality_XHTTP_443','xhttp','reality','18081','443','local','$REAL_PATH'),
    Endpoint('TLS_XHTTP_443','xhttp','tls','18082','443','local','$TLS_PATH'),
    Endpoint('Reality_Vision_Standalone','tcp','reality','$P_VIS','$P_VIS','vision',''),
    Endpoint('Reality_XHTTP_Standalone','xhttp','reality','$P_REAL','$P_REAL','reality','$REAL_PATH'),
    Endpoint('TLS_XHTTP_Standalone','xhttp','tls','$P_TLS','$P_TLS','tls','$TLS_PATH'),
)

def compile_tables():
    assert len(set(c.option for c in COMMANDS)) == len(COMMANDS)
    rows=['    ui_options '+str(i)+' '+('"${SITE_MENU_LABEL:-站点管理}"' if fn=='website_ui' else quote(label))
          for i,(label,fn) in enumerate(MENUS,1)]
    actions=[f'            {i}) ui_run {fn} ;;' for i,(_,fn) in enumerate(MENUS,1)]
    cases, help_rows, simple = [],[],[]
    for item in COMMANDS:
        opt='--'+item.option
        before=dict(public='',direct='cli_root; ',work='cli_work; ',deploy='cli_work deploy; ',
                    locked='cli_work; lock_manager; ',read='cli_work; lock_manager read; ')[item.scope]
        if item.summary:
            display='-h, --help' if item.option=='help' else (opt+' '+item.arguments).rstrip()
            help_rows.append('    ui_row '+quote(display)+' '+quote(item.summary))
        if not item.arguments:simple.append(opt)
        cases.append('        '+opt+') '+before+item.handler+' ;;')
    render=[]
    for i,e in enumerate(ENDPOINTS,1):
        cmd=f'inbound {i:02d}_{e.name.lower()} "{e.listener}" {e.name} {e.kind}'
        if e.path:cmd+=f' "{e.path}"'
        if e.listener.startswith('$'):cmd=f'if (({e.listener[1:]})); then {cmd}; fi'
        render.append('    '+cmd)
    out={'menu_options':'\n'.join('    '+r for r in rows),'menu_routes':'\n'.join(actions),
         'dispatch':'\n'.join(cases),'usage':'\n'.join(help_rows),
         'simple':'|'.join(simple),'inbounds':'\n'.join(render)}
    for attr in ('network','security','name','external','path'):
        out[attr]='('+' '.join('"'+getattr(e,attr)+'"' for e in ENDPOINTS)+')'
    return out
