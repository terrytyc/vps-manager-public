import os, sys, yaml
with open(sys.argv[1],encoding='utf8') as f:
    cfg=yaml.safe_load(f)
wd=sys.argv[2]
def path(raw):
    if not isinstance(raw,str) or not raw or not raw.isprintable() or '://' in raw:
        return '未核实'
    return os.path.normpath(os.path.join(wd,raw)) if wd or raw.startswith('/') else '未核实'
log=cfg['log']
query=cfg['querylog']
print('运行日志', ('已关闭' if not log['enabled'] else path(log['file']) if log['file']
                 else 'journalctl -u AdGuardHome'), sep='\t')
print('查询日志', ('已关闭' if not query['enabled'] else '仅内存' if not query['file_enabled']
                 else path(os.path.join(query['dir_path'] or 'data','querylog.json'))), sep='\t')
