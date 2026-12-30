import ipaddress, re, sys
from urllib.parse import urlsplit
path, mode, fallback=sys.argv[1:]
values={}
lists={k:[] for k in ('bind_hosts','upstream_dns','fallback_dns','bootstrap_dns')}
section=item=''
def scalar(raw):
    s=raw.split(' #',1)[0].strip()
    return s[1:-1] if len(s)>=2 and s[0] in "'\"" and s[-1]==s[0] else s
try:
    with open(path,encoding='utf8') as f:
        for line in f:
            if not line.strip() or line.lstrip().startswith('#'): continue
            if not line[0].isspace():
                section=line.strip()
                item=''
            elif section in ('http:','dns:','tls:','filtering:'):
                m=re.fullmatch(r'  ([a-z_]+): *(.*)',line.rstrip())
                if m:
                    key,val=m.groups()
                    values[section+key]=scalar(val)
                    item=key if section=='dns:' and not val and key in lists else ''
                elif item and line.startswith('    - '):
                    lists[item].append(scalar(line[6:]))
except (OSError,UnicodeError):
    sys.exit('无法读取 AdGuard Home 配置，请检查权限与文件编码')
def domain(s):
    return len(s)<=253 and re.fullmatch(r'(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[a-zA-Z]{2,63}',s)
def ip(s):
    try:
        return ipaddress.ip_address(s) if '%' not in s else None
    except ValueError: return None
def host(s):
    addr=ip(s)
    if addr: return f'[{addr}]' if addr.version==6 else str(addr)
    return s if domain(s) else ''
def port(v):
    return v if re.fullmatch(r'[1-9][0-9]{0,4}',v) and int(v)<=65535 else ''
def upstream(v):
    # 不转发服务商标识、DNS stamp、凭据、分流规则、路径、查询参数、片段或未知字段。
    v=re.sub(r'^\[/.*/\]','',v)
    if ip(v): return host(v)
    if not re.fullmatch(r'[!-~]+',v): return '已隐藏'
    try:
        url=urlsplit(v if '://' in v else '//'+v)
        scheme={'https':'DoH','h3':'DoH3','tls':'DoT','quic':'DoQ','tcp':'TCP','udp':'UDP','':''}.get(url.scheme)
        name=host(url.hostname or '')
        if scheme is None or not name: return '已隐藏'
        if not ip(url.hostname) and (name.count('.')>=3 or re.search(r'[a-z0-9_-]{20,}',name)):
            name='*.'+'.'.join(name.split('.')[-2:])
        return (scheme+' '+name+(f':{url.port}' if url.port else '')).strip()
    except ValueError: return '已隐藏'
def row(k,v): print(k,v,sep='\t')
def state(k):
    return {'true':'开','false':'关'}.get(values.get(k),'未知')
tls=values.get('tls:enabled')=='true'
server=values.get('tls:server_name','')
if not domain(server): server=fallback if domain(fallback) else ''
if mode=='domain':
    if not server: sys.exit('未找到有效的默认域名，请检查 TLS 域名设置')
    print(server)
    sys.exit()
https=port(values.get('tls:port_https','')) if tls else ''
bind,_,http=values.get('http:address','').rpartition(':')
bind=ip(bind.strip('[]'))
http=port(http)
if mode=='panel':
    if https and server:
        row('管理面板',f'https://{server}:{https}/')
    if http and bind:
        connect='127.0.0.1' if bind.is_unspecified and bind.version==4 else '::1' if bind.is_unspecified else str(bind)
        row('服务器本机',f'http://{host(connect)}:{http}/')
    if not (https and server) and not (http and bind): sys.exit('未识别可用的管理地址')
    if values.get('tls:force_https')=='true' and https: row('访问方式','HTTP 自动跳转到 HTTPS')
    sys.exit()
p=port(values.get('dns:port',''))
if mode=='endpoint':
    if not p or values.get('dns:serve_plain_dns')=='false': sys.exit('本机普通 DNS 未启用或端口无效')
    for v in lists['bind_hosts']:
        addr=ip(v)
        if addr and (addr.is_loopback or addr.is_unspecified):
            if addr.is_unspecified: addr='127.0.0.1' if addr.version==4 else '::1'
            print(addr,p)
            sys.exit()
    sys.exit('没有可识别的本机回环 DNS 监听，未向其他地址发送查询')
listeners=[host(v)+':'+p for v in lists['bind_hosts'] if ip(v) and p]
row('DNS 监听', '已停用普通 DNS' if values.get('dns:serve_plain_dns')=='false' else '、'.join(listeners) or '未识别')
ports=(('DoH',https),('DoT',port(values.get('tls:port_dns_over_tls',''))),('DoQ',port(values.get('tls:port_dns_over_quic',''))))
row('加密 DNS',('  '.join(f'{k} {v}' for k,v in ports if v) or '未配置端口') if tls else '未启用')
row('保护与过滤','保护 '+state('filtering:protection_enabled')+'  过滤 '+state('filtering:filtering_enabled')+'  DNSSEC '+state('dns:enable_dnssec'))
row('上游策略',{'load_balance':'负载均衡','parallel':'并行查询','fastest_addr':'最快地址'}.get(values.get('dns:upstream_mode'),'未识别'))
for key,label in (('upstream_dns','上游 DNS'),('fallback_dns','后备 DNS'),('bootstrap_dns','引导 DNS')):
    if key=='upstream_dns' and values.get('dns:upstream_dns_file'):
        row(label,'使用外部配置文件')
        continue
    servers=list(dict.fromkeys(upstream(v) for v in lists[key]))
    if not servers: row(label,'未配置'); continue
    for i in range(0,min(len(servers),8),2):
        row(label if i==0 else ' ', '  '.join(servers[i:i+2]))
    if len(servers)>8: row(' ',f'另有 {len(servers)-8} 项')
