def hostname(name):
    return isinstance(name,str) and len(name)<=253 and re.fullmatch(r'(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}',name)
def dns_addr(raw,bootstrap=False):
    try:
        if not raw.isascii() or not raw.isprintable() or len(raw)>4096: return False
        if raw.startswith('sdns://'): return not bootstrap and bool(re.fullmatch('sdns://[A-Za-z0-9_=-]+',raw))
        try: ip=ipaddress.ip_address(raw)
        except ValueError: ip=None
        if ip: return not (ip.is_unspecified or ip.is_multicast)
        url=urlsplit(raw if '://' in raw else '//'+raw)
        if url.scheme not in (('',) if bootstrap else ('','udp','tcp','https','h3','tls','quic')): return False
        if not url.hostname or '@' in url.netloc or url.fragment or url.port==0 or url.netloc.endswith(':'): return False
        if url.scheme not in ('https','h3') and (url.path or url.query): return False
        try: ip=ipaddress.ip_address(url.hostname)
        except ValueError: return bool(url.scheme and hostname(url.hostname))
        return not (ip.is_unspecified or ip.is_multicast)
    except ValueError: return False
def display(key,value):
    if key in ('upstream_dns','bootstrap_dns'):
        items=[]
        for entry in value:
            if not dns_addr(entry,key=='bootstrap_dns'): label='自定义'
            elif '://' in entry:
                url=urlsplit(entry)
                if url.scheme=='sdns': label='DNS stamp'
                else:
                    name=url.hostname or ''
                    if hostname(name) and name.count('.')>2: name='*.'+'.'.join(name.split('.')[-2:])
                    if ':' in name: name='['+name+']'
                    label=url.scheme+'://'+name+(f':{url.port}' if url.port else '')
            else: label=entry
            items.append(label)
        return ' '.join(items[:8])+(' …' if len(items)>8 else '') or '未配置'
    if key=='cache_size': return f'{int(value)/1048576:g} MiB'
    if key=='upstream_mode': return {'load_balance':'1 负载均衡','parallel':'2 并行','fastest_addr':'3 最快地址'}.get(value,'其他')
    if key=='server_name': return value if hostname(value) else '未指定'
    if key=='interval': return value if re.fullmatch(r'[0-9dhms.]{1,40}',str(value)) else '自定义'
    if isinstance(value,bool): return '开启' if value else '关闭'
    return str(value) if type(value) is int else '未配置'
def settings(data):
    fields={
        '1':('dns',[('upstream_dns','上游 DNS'),('upstream_mode','上游策略')]),
        '2':('dns',[('bootstrap_dns','Bootstrap DNS')]),
        '3':('dns',[('cache_enabled','缓存'),('cache_size','容量'),('cache_ttl_min','最小 TTL'),('cache_ttl_max','最大 TTL'),('cache_optimistic','乐观缓存')]),
        '4':('querylog',[('enabled','查询日志'),('interval','保留时间')]),
        '5':('tls',[('server_name','TLS 域名'),('force_https','强制 HTTPS'),('strict_sni_check','严格 SNI'),('managed','证书来源')])
    }
    section,plan=fields[op]
    cfg=data[section]
    if op=='1': require(not cfg.get('upstream_dns_file'),'正在使用外部上游文件，请先在管理面板切换到上游列表。')
    crt,keyfile=certdir+'/fullchain.crt',certdir+'/private.key'
    managed=(cfg.get('certificate_path')==crt and cfg.get('private_key_path')==keyfile
             and not cfg.get('certificate_chain') and not cfg.get('private_key'))
    if op=='5': require(cfg.get('enabled') and cfg.get('port_https')==1029,'仅支持已启用 HTTPS 1029 的受管站点，未更改监听。')
    if mode=='view':
        for k,_ in plan:
            if k=='managed': print('受管链接' if managed else '自定义')
            else: print(display(k,cfg[k]))
        return []
    rows=sys.stdin.read().split('\n')
    require(len(rows)==len(plan)+1 and not rows[-1],'参数数量不符合预期。')
    paths=[]
    for (k,title),raw in zip(plan,rows):
        v=raw.strip()
        if not v: continue
        if k=='managed':
            require(v.lower() in ('y','n'),'证书选择请输入 y 或 n。')
            if managed or v.lower()=='n': continue
            for prop,text in [('certificate_path',crt),('private_key_path',keyfile),('certificate_chain',''),('private_key','')]:
                cfg[prop]=text
                paths.append((section,prop))
            print('  证书来源  自定义 → 复用本机受管证书链接')
            continue
        old=cfg[k]
        if k in ('upstream_dns','bootstrap_dns'):
            new=v.split()
            require(new and len(set(new))==len(new) and all(dns_addr(x,k=='bootstrap_dns') for x in new),
                    'DNS 列表无效。请用空格分隔不同地址，不要包含登录凭据。')
            for raw_addr in new:
                if raw_addr.startswith('sdns://'): continue
                if '://' not in raw_addr and not raw_addr.startswith('[') and raw_addr.count(':')>1:
                    raw_addr='['+raw_addr+']'
                u=urlsplit(raw_addr if '://' in raw_addr else '//'+raw_addr)
                tls=data.get('tls',{})
                localnames=['localhost',str(tls.get('server_name','')).lower(),*cfg.get('bind_hosts',[])]
                try: local=ipaddress.ip_address(u.hostname).is_loopback
                except ValueError: local=False
                ports={'https':('port_https',443),'h3':('port_https',443),
                       'tls':('port_dns_over_tls',853),'quic':('port_dns_over_quic',853)}
                key,default=ports.get(u.scheme,('',53))
                own=tls.get(key) if key and tls.get('enabled') else cfg.get('port')
                if (local or u.hostname in localnames) and (u.port or default)==own:
                    raise Bad('不能将 AdGuard Home 自己设为上游。')
        elif k=='upstream_mode':
            require(v in ('1','2','3'),'上游模式请输入 1、2 或 3。')
            new=('load_balance','parallel','fastest_addr')[int(v)-1]
        elif k=='server_name':
            require(hostname(v),'请使用完整的 TLS 域名。')
            new=v.lower()
        elif k=='interval':
            require(re.fullmatch('[1-9][0-9]{0,4}[hd]',v),'保留时间请输入整数小时或天，例如 6h 或 7d。')
            new=v
        elif k in ('cache_size','cache_ttl_min','cache_ttl_max'):
            require(re.fullmatch('[0-9]{1,10}',v),'缓存容量和 TTL 请使用非负整数。')
            new=int(v)*(1048576 if k=='cache_size' else 1)
            require(new<=4294967295 and (k!='cache_size' or new>0),'容量或 TTL 超出范围。')
        else:
            require(v.lower() in ('y','n','1','0'),'开关请输入 y 或 n。')
            new=v.lower() in ('y','1')
        if old!=new:
            before,after=display(k,old),display(k,new)
            if before==after and k in ('upstream_dns','bootstrap_dns'):
                print(f'  {title}  {after}  地址列表已变更，隐藏的内容不同')
            else:
                print(f'  {title}  {before} → {after}')
            paths.append((section,k))
            cfg[k]=new
    if op=='3':
        require(not cfg['cache_ttl_max'] or cfg['cache_ttl_min']<=cfg['cache_ttl_max'],'最小 TTL 不能超过最大 TTL。')
    return paths
