def agh_filter(data, op, payload):
    import ipaddress, re, secrets
    from urllib.parse import urlsplit

    entries = data.get('filters', [])
    allowed = data.get('whitelist_filters', [])
    if not isinstance(entries, list) or not isinstance(allowed, list) or not all(
            isinstance(f, dict) and isinstance(f.get('url'), str)
            and isinstance(f.get('enabled', False), bool)
            for f in entries + allowed):
        raise ValueError('过滤订阅格式异常，请在 AdGuard Home 面板核对。')

    # 仅检查 URL 格式，不在管理脚本中请求订阅，交由 AdGuard Home 下载。
    def origin(url):
        if (not re.fullmatch(r'https://[!-~]{1,4088}', url, re.I)
                or re.search(r'[#\\<>"{}|^]|%(?![0-9a-fA-F]{2})', url)):
            return
        try:
            u = urlsplit(url)
            host, port = u.hostname, u.port
        except ValueError:
            return
        if not host or '@' in u.netloc or '%' in u.netloc or port == 0:
            return
        try:
            ip = ipaddress.ip_address(host)
        except ValueError:
            if (not 3 <= len(host) <= 253 or '.' not in host
                    or host.endswith(('.local', '.internal', '.localhost', '.home.arpa'))
                    or not re.fullmatch(r'[a-z][a-z0-9-]*', host.rsplit('.',1)[1])
                    or not all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', s)
                               for s in host.split('.'))):
                return
            authority = host
        else:
            if not ip.is_global or ip.is_multicast or ip.is_reserved or ip.is_loopback:
                return
            authority = f'[{host}]' if ip.version == 6 else host
        if u.netloc.lower() != authority + (f':{port}' if port else ''):
            return
        return authority + (f':{port}' if port and port != 443 else '')

    def canonical(url):
        base = origin(url)
        if base:
            u = urlsplit(url)
            return (base, u.path or '/', u.query)

    def safe_host(url):
        host = origin(url)
        if not host:
            return '地址已隐藏'
        if not host.startswith('[') and (host.count('.') >= 3 or re.search('[a-z0-9_-]{20,}',host)):
            return '*.' + '.'.join(host.split('.')[-2:])
        return host

    def label(f):
        name = f.get('name', '')
        if (not isinstance(name, str) or not re.fullmatch(r'[\w .()（）+-]{1,64}', name)
                or re.search('[a-zA-Z0-9_-]{20,}', name)):
            name = ''
        host = safe_host(f['url'])
        return name + '  ' + host if name and name != host else host

    def state(f):
        return '已启用' if f.get('enabled') else '已停用'

    remote = [i for i, f in enumerate(entries) if re.match(r'https?://', f['url'], re.I)]
    if op == 'list':
        print(len(remote))
        if not remote:
            print('  暂无远程过滤订阅')
        else:
            print('  编号  当前 → 切换后    订阅')
        for n, i in enumerate(remote,1):
            f = entries[i]
            after = '已停用' if f.get('enabled') else '已启用' if origin(f['url']) else '不可用'
            print(f'  {n:<4}  {state(f)} → {after}  {label(f)}')
        if len(remote) != len(entries) or allowed:
            print(f'  保留其他来源 {len(entries)-len(remote)} 项、允许列表 {len(allowed)} 项。')
        return

    updated = list(entries)
    if op == 'add':
        url, _, name = payload.rstrip('\n').partition('\n')
        key = canonical(url)
        if not key:
            raise ValueError('请输入有效的公网 HTTPS 订阅地址，不含登录凭据或片段。')
        if any(canonical(f['url']) == key for f in entries + allowed):
            raise ValueError('订阅或允许列表中已有此地址。')
        name = name.strip() or safe_host(url)
        if len(name) > 64 or not name.isprintable():
            raise ValueError('订阅名称须为 1 至 64 个可打印字符。')
        ids = {f.get('id') for f in entries + allowed}
        # 避免重用删除过的编号及相应缓存。AGH 的订阅 ID 是正整数。
        ident = secrets.randbelow(2**51) + 2**51
        if ident in ids:
            raise ValueError('订阅编号冲突，请重试。')
        item = {'enabled':True, 'url':url, 'name':name, 'id':ident}
        updated.append(item)
        print(f'  {label(item)}  未订阅 → 已启用')
    elif op in ('toggle','remove'):
        n = payload.strip()
        if not re.fullmatch(r'[1-9][0-9]{0,8}', n) or int(n) > len(remote):
            raise ValueError('请选择列表中的订阅编号。')
        i = remote[int(n)-1]
        f = entries[i]
        if op == 'remove':
            del updated[i]
            after = '移除订阅'
        else:
            if not f.get('enabled') and not origin(f['url']):
                raise ValueError('仅允许启用有效的公网 HTTPS 订阅。')
            updated[i] = dict(f, enabled=not f.get('enabled'))
            after = state(updated[i])
        print(f'  第 {n} 项  {label(f)}  {state(f)} → {after}')
    else:
        raise ValueError('无效的过滤订阅操作。')
    data['filters'] = updated
