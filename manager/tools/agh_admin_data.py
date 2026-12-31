import ipaddress, re, sys
from urllib.parse import urlsplit
path, mode, fallback=sys.argv[1:]
try:
    import yaml
except ImportError:
    sys.exit('读取 AdGuard Home 配置需要 python3-yaml。')

try:
    with open(path,encoding='utf8') as f:
        config=yaml.safe_load(f)
    if not isinstance(config,dict):
        raise ValueError
    http_cfg,dns,tls,filtering=(config.get(name,{}) for name in ('http','dns','tls','filtering'))
    if not all(isinstance(part,dict) for part in (http_cfg,dns,tls,filtering)):
        raise ValueError
except (OSError,ValueError,yaml.YAMLError,RecursionError,OverflowError):
    sys.exit('无法读取 AdGuard Home 配置，请检查权限和 YAML 格式。')

def strings(key):
    items=dns.get(key)
    if items is None: return []
    if not isinstance(items,list) or not all(isinstance(v,str) for v in items):
        sys.exit('AdGuard Home 的 DNS 地址列表格式异常。')
    return items
def domain(s):
    return isinstance(s,str) and len(s)<=253 and re.fullmatch(r'(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[a-zA-Z]{2,63}',s)
def ip(s):
    try:
        return ipaddress.ip_address(s) if '%' not in s else None
    except ValueError: return None
def host(s):
    addr=ip(s)
    if addr: return f'[{addr}]' if addr.version==6 else str(addr)
    return s if domain(s) else ''
def port(v):
    v=str(v) if isinstance(v,(str,int)) else ''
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
def state(v):
    return '开' if v is True else '关' if v is False else '未知'
server=tls.get('server_name')
if not domain(server): server=fallback if domain(fallback) else ''
if mode=='domain':
    if not server: sys.exit('未找到有效的默认域名，请检查 TLS 域名设置')
    print(server)
    sys.exit()
p=port(dns.get('port'))
plain=dns.get('serve_plain_dns',True) is True
hosts=strings('bind_hosts')
if mode=='endpoint':
    if not p or not plain: sys.exit('本机普通 DNS 未启用或端口无效')
    for v in hosts:
        addr=ip(v)
        if addr and (addr.is_loopback or addr.is_unspecified):
            if addr.is_unspecified: addr='127.0.0.1' if addr.version==4 else '::1'
            print(addr,p)
            sys.exit()
    sys.exit('没有可识别的本机回环 DNS 监听，未向其他地址发送查询')
listeners=[host(v)+':'+p for v in hosts if ip(v) and p]
row('DNS 监听', '已停用普通 DNS' if not plain else '、'.join(listeners) or '未识别')
encrypted=tls.get('enabled') is True
https=port(tls.get('port_https')) if encrypted else ''
ports=(('DoH',https),('DoT',port(tls.get('port_dns_over_tls'))),('DoQ',port(tls.get('port_dns_over_quic'))))
row('加密 DNS',('  '.join(f'{k} {v}' for k,v in ports if v) or '未配置端口') if encrypted else '未启用')
row('保护与过滤','保护 '+state(filtering.get('protection_enabled'))+'  过滤 '+state(filtering.get('filtering_enabled'))+'  DNSSEC '+state(dns.get('enable_dnssec')))
row('上游策略',{'load_balance':'负载均衡','parallel':'并行查询','fastest_addr':'最快地址'}.get(str(dns.get('upstream_mode')),'未识别'))
for key,label in (('upstream_dns','上游 DNS'),('fallback_dns','后备 DNS'),('bootstrap_dns','引导 DNS')):
    if key=='upstream_dns' and dns.get('upstream_dns_file'):
        row(label,'使用外部配置文件')
        continue
    servers=list(dict.fromkeys(upstream(v) for v in strings(key)))
    if not servers: row(label,'未配置'); continue
    for i in range(0,min(len(servers),8),2):
        row(label if i==0 else ' ', '  '.join(servers[i:i+2]))
    if len(servers)>8: row(' ',f'另有 {len(servers)-8} 项')
if mode=='panel':
    print()
    if https and server:
        row('管理面板',f'https://{server}:{https}/')
    address=http_cfg.get('address','')
    bind,_,http=(address if isinstance(address,str) else '').rpartition(':')
    bind=ip(bind.strip('[]'))
    http=port(http)
    if http and bind:
        connect='127.0.0.1' if bind.is_unspecified and bind.version==4 else '::1' if bind.is_unspecified else str(bind)
        row('服务器本机',f'http://{host(connect)}:{http}/')
    if not (https and server) and not (http and bind): sys.exit('未识别可用的管理地址')
    if tls.get('force_https') is True and https: row('访问方式','HTTP 自动跳转到 HTTPS')
