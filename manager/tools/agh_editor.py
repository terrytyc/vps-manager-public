import copy, json, re, sys, yaml
from pathlib import Path
from urllib.parse import urlsplit

from tools.agh_dns_address import dns_addr, dns_self_reference, hostname
from tools.agh_filter import agh_filter


mode, section, op, source, target, certdir = sys.argv[1:7]
class Bad(Exception): pass
def require(ok,text):
    if not ok: raise Bad(text)
def load(text):
    data=yaml.safe_load(text)
    require(isinstance(data,dict),'配置结构异常。')
    return data
class Block(yaml.SafeDumper):
    def increase_indent(self,flow=False,indentless=False):
        return super().increase_indent(flow,False)
def rewrite(text,old,new,paths):
    # 只替换变化的 YAML 节点，保留父级、未受管字段及其他区域的原始排版。
    root=yaml.compose(text,Loader=yaml.SafeLoader)
    edits=[]
    def at(obj,path):
        for name in path: obj=obj[name] if isinstance(name,int) else obj.get(name)
        return obj
    for path in paths:
        value=at(new,path)
        if at(old,path)==value: continue
        node=root
        for name in path:
            if isinstance(name,int):
                require(isinstance(node,yaml.SequenceNode),'账号列表格式异常。')
                node=node.value[name]
                continue
            pairs=[(k,v) for k,v in node.value if k.value==name]
            require(len(pairs)==1 and not node.flow_style,'存在重复字段、内联映射或缺少字段，请通过面板保存一次配置。')
            key,node=pairs[0]
        if path[0]=='users':
            # 仅替换选定账号的单一字段，保留其他账号、注释和未管理字段。
            require(isinstance(node,yaml.ScalarNode),'账号字段格式异常。')
            edits.append((node.start_mark.index,node.end_mark.index,json.dumps(value,ensure_ascii=False)))
            continue
        start,end=key.start_mark.index,node.end_mark.index
        original=text[start:end]
        extra=original[len(original.rstrip()):]
        chunk=yaml.dump({path[-1]:value},Dumper=Block,sort_keys=False,width=4096,allow_unicode=True).rstrip()
        edits.append((start,end,chunk.replace('\n','\n'+' '*key.start_mark.column)+extra))
    for start,end,chunk in sorted(edits,reverse=True):
        text=text[:start]+chunk+text[end:]
    require(load(text)==new,'候选配置改变了其他字段，已终止。')
    return text
def accounts(data):
    users=data.get('users')
    require(isinstance(users,list) and users,'未配置登录账号，未修改认证设置。')
    names=[]
    for user in users:
        name=user.get('name') if isinstance(user,dict) else None
        require(isinstance(name,str) and name.strip() and name.isprintable() and not name.startswith('$2'),
                '账号名称缺失或含不可显示字符。')
        require(isinstance(user.get('password'),str) and user['password'],'账号缺少密码设置。')
        names.append(name)
    require(len(set(names))==len(names),'存在重复用户名，无法安全选择。')
    if mode=='view':
        for name in names: print(name)
        return
    field,number=op.split(':')
    require(field in ('name','password','defaults') and number.isdecimal() and int(number)<len(users),'账号选择无效。')
    i=int(number)
    value=sys.stdin.read().removesuffix('\n')
    if field=='name':
        require(value and value.isprintable() and not value.startswith('$2') and ':' not in value and
                not any(c.isspace() for c in value),'用户名请使用可见文字，不要包含空格或冒号。')
        if names[i]==value: return []
        require(all(k==i or value.casefold()!=s.casefold() for k,s in enumerate(names)),'用户名已存在。')
        print(f'  用户名  {names[i]} → {value}')
    else:
        require(re.fullmatch(r'\$2[aby]\$12\$[./A-Za-z0-9]{53}',value),'密码摘要无效。')
        if field=='defaults':
            require(all(k==i or s.casefold()!='root' for k,s in enumerate(names)),'账号 root 已存在，请重新选择。')
            if names[i]=='root' and users[i]['password']==value: return []
            print(f'  将把 {names[i]} 恢复为 root，使用初装文件中的密码。')
            users[i].update(name='root',password=value)
            return [('users',i,'name'),('users',i,'password')]
        print(f'  将重置 {names[i]} 的登录密码。')
    users[i][field]=value
    return [('users',i,field)]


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
            require(not any(dns_self_reference(addr,cfg,data.get('tls',{})) for addr in new),
                    '不能将 AdGuard Home 自己设为上游。')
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


def main():
    text=Path(source).read_text(encoding='utf8')
    data=load(text)
    old=copy.deepcopy(data)
    if section=='account':
        paths=accounts(data)
    elif section=='filter':
        try: agh_filter(data,op,sys.stdin.read())
        except ValueError as exc:
            if not isinstance(exc,yaml.YAMLError) and str(exc).endswith('。') and str(exc).isprintable(): raise Bad(str(exc))
            raise
        paths=[('filters',)]
    else:
        paths=settings(data)
    if mode=='view': return
    if data==old:
        return
    Path(target).write_text(rewrite(text,old,data,paths),encoding='utf8')
    if data.get('users')!=old.get('users'):
        # 仅在初始管理员发生变化时清理已有的明文提示文件。
        def initial(cfg):
            return [(u.get('name'),u.get('password')) for u in cfg.get('users') or [] if u.get('name') in ('admin','root')]
        if initial(old)!=initial(data): Path(target+'.invalidate').touch()
    tls=data.get('tls',{})
    if tls!=old.get('tls',{}) and tls.get('enabled'):
        require(tls.get('certificate_path')==certdir+'/fullchain.crt' and tls.get('private_key_path')==certdir+'/private.key'
                and not tls.get('private_key') and not tls.get('certificate_chain'),'请先明确选择复用受管证书。')
        name=tls.get('server_name','')
        require(hostname(name),'证书域名无效。')
        Path(target+'.tls').write_text(name)
    Path(target+'.changed').touch()
try: main()
except Bad as e: sys.exit(str(e))
except Exception: sys.exit('配置字段不符合预期。未显示原始数据，请检查设置或配置格式。')
