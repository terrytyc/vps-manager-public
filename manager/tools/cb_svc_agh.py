import pathlib, sys, re
old,src,default,cert,tmp=map(pathlib.Path,sys.argv[1:])
sys.path.append(str(tmp/'agh/pkg/usr/lib/python3/dist-packages'))
try: import yaml
except ImportError: sys.exit('YAML 解析器不可用，未恢复。')
try:
    conf=yaml.safe_load(src.read_text())
    oldconf=None
    if old.is_file():
        try: oldconf=yaml.safe_load(old.read_text())
        except (yaml.YAMLError,UnicodeError): pass
    def ports(d):
        # 与轻量模式检查一致，旧配置省略该字段时仍提供普通 DNS。
        plain=d.get('dns',{}).get('serve_plain_dns',True)
        if type(plain) is not bool:raise ValueError
        return [plain]+[d.get(g,{}).get(k) for g,keys in [
            ('http',['address']),('dns',['bind_hosts','port']),
            ('tls',['enabled','port_https','port_dns_over_tls','port_dns_over_quic','port_dnscrypt'])]
            for k in keys]
    tls=conf.get('tls',{})
    if isinstance(oldconf,dict) and ports(oldconf)!=ports(conf):
        sys.exit('AdGuard Home 恢复点与本机监听地址或端口不同，请先核对，未恢复。')
    if not isinstance(oldconf,dict) and (tls.get('port_dns_over_tls') or tls.get('port_dns_over_quic')):
        sys.exit('无法确认现有监听范围，未启用额外的 DoT 或 DoQ 端口。')
    if not isinstance(oldconf,dict) or oldconf.get('users')!=conf.get('users'):
        (tmp/'agh-users').touch()
    if tls.get('enabled'):
        listeners=[tls.get(k,0) for k in ('port_https','port_dns_over_tls','port_dns_over_quic')]
        if not all(type(p)==int and 0<=p<=65535 for p in listeners) or not any(listeners):
            sys.exit('AdGuard Home 未提供有效的 HTTPS、DoT 或 DoQ 核验端口。')
        if listeners[2]: (tmp/'agh-doq').touch()
        name=tls.get('server_name')
        if name is None: name=''
        if not isinstance(name,str) or (name and (not re.fullmatch(r'[A-Za-z0-9.-]+',name) or '..' in name)):
            sys.exit('AdGuard Home 证书域名异常。')
        for key,filename in [('certificate_path','fullchain.crt'),('private_key_path','private.key')]:
            if tls.get(key)!=str(default/filename): sys.exit('AdGuard Home 未使用受管证书路径，请核对。')
            tls[key]=str(cert/filename)
        if tls.get('private_key') or tls.get('certificate_chain'): sys.exit('请先核对 AdGuard Home 内嵌证书。')
        # 未指定 server_name 时仍引用受管证书，交由恢复预检查找站点域名。
        (tmp/'agh-tls').touch()
        if name: (tmp/'agh-host').write_text(name)
    (tmp/'agh/check.yaml').write_text(yaml.safe_dump(conf,allow_unicode=True))
except Exception:
    sys.exit('AdGuard Home 配置无法读取，未显示账号和配置内容。')
