# 每个恢复点独立可搬移。压缩包按组件分开，清单记录实际路径、权限、摘要和计划。
import ctypes, datetime, hashlib, json, os, pathlib, re, secrets, shutil, stat, sys, tarfile, tempfile, unicodedata
P = pathlib.Path
base, op, *args = sys.argv[1:]
root = P(base or '/')
store = root/'root/bak/components'
policy = store/'policy.json'
os.umask(0o077)
trees = {
    'xray': ('etc/xray/config',),
    'nginx': ('etc/nginx/www',),
    'acme': ('etc/nginx/cert','root/.acme.sh'),
    'agh': ('var/lib/AdGuardHome/userfilters',),
    'bark': ('var/lib/bark-server',),
    'system': (),
}
files = {
    'xray': ('etc/xray/manager/settings.json','etc/systemd/system/xray.service','etc/logrotate.d/xray_nginx'),
    'nginx': ('etc/nginx/nginx.conf','etc/nginx/conf.d/xray_site.conf','etc/nginx/conf.d/bark.conf',
              'etc/systemd/system/nginx.service.d/override.conf','etc/logrotate.d/nginx','etc/xray/manager/bark-site.removed'),
    'acme': (),
    'agh': ('etc/AdGuardHome/AdGuardHome.yaml','etc/systemd/system/AdGuardHome.service'),
    'bark': ('etc/systemd/system/bark-server.service','etc/xray/manager/notify.json'),
    'system': ('etc/xray/manager/daily.json','etc/xray/manager/security.json','etc/xray/manager/tcp.original','etc/sysctl.d/99-xray.conf',
               'etc/sysctl.d/99-zz-xray-buffer.conf','etc/logrotate.d/xray_manager_jobs'),
}
names = dict(zip(trees,('Xray','Nginx','证书与 ACME','AdGuard Home','Bark','系统设置')))
required = {
    'xray': files['xray'][:2]+('etc/xray/config/01_reality_vision_443.json',),
    'nginx': files['nginx'][:2],
    'acme': ('etc/nginx/cert/.acme/active','root/.acme.sh/acme.sh'),
    'agh': files['agh'],
    'bark': ('var/lib/bark-server/bark.db',files['bark'][0]),
}
events = ('edit','install','update','restore','scheduled')
defaults = dict(edit=True,install=True,update=True,restore=True,scheduled=False,keep=7,dedup=True,components=list(trees))
stamp = re.compile(r'\d{8}-\d{6}\.[a-zA-Z0-9]{8}', re.ASCII)
hex64 = re.compile('[0-9a-f]{64}')
class Invalid(Exception): pass
class InvalidPlan(Invalid): pass
def need(ok,msg='备份内容或目标路径不符合规范'):
    if not ok: raise Invalid(msg)
def jsonstr(x):
    return json.dumps(x,ensure_ascii=False,sort_keys=True,separators=(',',':'))
def digest(s):
    return hashlib.sha256(jsonstr(s).encode()).hexdigest()
def clean(s):
    return isinstance(s,str) and len(s)<=40 and all(not unicodedata.category(c).startswith('C') for c in s)
def regular(path):
    return not path.is_symlink() and path.is_file() and path.stat().st_nlink==1
light_parts=('xray','agh','system')
def light_home(home):
    path=home/files['xray'][0]
    if not regular(path):return False
    try:data=json.loads(path.read_text())
    except (ValueError,RecursionError):return False  # 允许留存损坏的旧设置供核对。
    return isinstance(data,dict) and data.get('version')==2 and data.get('MODE')=='light'
def light_managed():
    if os.path.lexists(root/files['xray'][0]):return light_home(root)
    # 完整卸载后仍按原管理范围识别留存资料，避免把无关站点加入手动备份或恢复候选。
    if not regular(retained):return False
    try:saved=json.loads(retained.read_text())
    except (ValueError,RecursionError):return False
    return isinstance(saved,dict) and set(saved)==set(light_parts)
def owned(path,folder=False):
    s=path.lstat()
    need(s.st_uid==os.geteuid() and not s.st_mode&0o077 and (stat.S_ISDIR(s.st_mode) if folder else regular(path)),
        '备份路径必须由当前管理员独占，目录 700，文件 600')
def parents(p):
    need(p.is_absolute() and p.resolve(strict=False)==p, '目录含软链接，操作已停止')
def flush_dir(p):
    fd=os.open(p,os.O_DIRECTORY|os.O_NOFOLLOW)
    try:os.fsync(fd)
    finally:os.close(fd)
def atom(p,data):
    fd,t=tempfile.mkstemp(dir=p.parent,prefix='.writing-')
    try:
        with os.fdopen(fd,'w') as f:
            f.write(jsonstr(data)+'\n'); f.flush(); os.fsync(f.fileno())
        os.replace(t,p)
        flush_dir(p.parent)
    finally:
        P(t).unlink(missing_ok=True)
def check_policy(d):
    need(isinstance(d,dict) and set(d)==set(defaults) and all(type(d[k])==bool for k in (*events,'dedup')) and
         type(d['keep'])==int and 1<=d['keep']<=99 and type(d['components'])==list,'备份策略格式错误')
    choose(d['components'])
    return d
def read_policy():
    if not os.path.lexists(policy): return defaults.copy()
    owned(policy)
    return check_policy(json.loads(policy.read_text()))
def choose(a):
    need(len(a)>0 and len(a)==len(set(a)) and set(a)<=set(trees),'请选择有效组件')
    return [k for k in trees if k in a]
def monitored(c):
    return trees[c]+files[c]
# acme.sh 每次请求都会重写响应头。只排除工作目录下的这个文件。
acme_header='root/.acme.sh/http.header'
def exclude(c,name):
    return c=='acme' and (name in (acme_header,'etc/nginx/cert/.acme/reload.lock') or re.search(r'(^|/)acme\.sh\.log(?:\..*)?$',name))
def valid_path(c,name,typ,to=''):
    need(name and not any(unicodedata.category(ch).startswith('C') for ch in name))
    need(all(n not in ('','.','..') for n in name.split('/')))
    need(name in monitored(c) or any(name.startswith(t+'/') for t in trees[c]))
    need(not exclude(c,name) and (name not in files[c] or typ=='f') and (name not in trees[c] or typ=='d'))
    if name.startswith('var/lib/bark-server/'): need(name=='var/lib/bark-server/bark.db' and typ=='f')
    if typ=='l':
        ok={'etc/nginx/cert/private.key':'.xray-current/private.key','etc/nginx/cert/fullchain.crt':'.xray-current/fullchain.crt'}
        need((name in ok and to==ok[name]) or (name=='etc/nginx/cert/.xray-current' and re.fullmatch(r'\.xray-pair\.[a-zA-Z0-9]+',to)),
             '发现非受管软链接，未操作')
def data_only(c):
    return {'agh':files['agh'][0],'bark':required['bark'][0]}.get(c)
data_labels={'agh':'配置文件','bark':'注册库'}
def check_data_sources(cs):
    for c in cs:
        if c not in data_labels:continue
        p=root/data_only(c)
        if regular(p):need(p.stat().st_size>0,'本机 '+names[c]+' '+data_labels[c]+'为空，未创建备份。请先核对 '+names[c]+' 数据。')
def available():
    ret=[]
    for c in (light_parts if light_managed() else trees):
        if c=='system':
            ok=policy.is_file() or any(os.path.lexists(root/n) for n in files[c])
        elif data_only(c): ok=regular(root/data_only(c))
        else: ok=all(os.path.lexists(root/n) for n in required[c])
        if ok:ret.append(c)
    return ret
def scan(home,c,only=None,physical=None):
    # 核对暂存副本时仍按受管路径计算摘要和验证软链接。
    def walk(p,name):
        if exclude(c,name):return
        st=p.lstat()
        mode=stat.S_IMODE(st.st_mode)
        need(not mode&0o7000 and not p.is_mount(),'发现特殊权限或挂载点')
        if stat.S_ISREG(st.st_mode) and st.st_nlink==1: typ='f'
        elif stat.S_ISDIR(st.st_mode): typ='d'
        elif stat.S_ISLNK(st.st_mode): typ='l'
        else: raise Invalid('不支持硬链接或特殊文件')
        to=os.readlink(p) if typ=='l' else ''
        valid_path(c,name,typ,to)
        yield name,typ,mode,to
        if typ=='d':
            for child in sorted(p.iterdir()): yield from walk(child,name+'/'+child.name)
    if only is not None:need(only in monitored(c))
    for n in monitored(c):
        if only is not None and n!=only:continue
        p=physical or home/n
        parents(p.parent)
        if os.path.lexists(p): yield from walk(p,n)
def filehash(path):
    h=hashlib.sha256()
    with path.open('rb') as f:
        for block in iter(lambda:f.read(1024*1024),b''):h.update(block)
    return h.hexdigest()
def bark_state(home):
    # Bolt 启动会写一笔空事务。两份元页均有效且指向同一个根时，
    # 仅比较时忽略各自的事务号和校验字段，其他字节仍须完全一致。
    import struct
    db=home/'var/lib/bark-server/bark.db'
    if not regular(db):return None
    with db.open('rb') as f:
        start=f.read(80)
        if len(start)<80:return None
        size=struct.unpack_from('<I',start,24)[0]
        if size not in (4096,8192,16384,32768,65536):return None
        f.seek(0)
        buf=bytearray(f.read(size*2))
        if len(buf)!=size*2:return None
        for i in (0,1):
            off=i*size
            if struct.unpack_from('<QHHI',buf,off)!=(i,4,0,0):return None
            if struct.unpack_from('<III',buf,off+16)!=(0xed0cdaed,2,size):return None
            tx,checksum=struct.unpack_from('<QQ',buf,off+64)
            h=14695981039346656037
            for b in buf[off+16:off+72]:h=((h^b)*1099511628211)&0xffffffffffffffff
            if checksum!=h or tx%2!=i:return None
            buf[off+64:off+80]=bytes(16)
        if buf[32:48]!=buf[size+32:size+48]:return None
        sha=hashlib.sha256(buf)
        for block in iter(lambda:f.read(1024*1024),b''):sha.update(block)
    return digest([sha.hexdigest(),stat.S_IMODE(db.stat().st_mode),stat.S_IMODE(db.parent.stat().st_mode)])
def record(home,c,tar=None,only=None,physical=None):
    rows=[]
    for n,t,m,l in scan(home,c,only,physical):
        p=home/n if physical is None else physical/P(n).relative_to(only)
        if t=='f':
            before=p.stat()
            h=filehash(p)
            if tar:
                info=tar.gettarinfo(str(p),arcname=n)
                need(info.isreg())
                with open(p,'rb') as f:tar.addfile(info,f)
            after=p.stat()
            need((before.st_ino,before.st_size,before.st_ctime_ns)==(after.st_ino,after.st_size,after.st_ctime_ns),
                 names[c]+' 在备份期间发生变化，请重试')
        else:
            h=l
            if tar:tar.addfile(tar.gettarinfo(str(p),arcname=n))
        rows.append((n,t,m,h))
    return rows
def groups(rec):
    out={}
    for row in rec:
        k=next(part for part in bases if row[0]==part or row[0].startswith(part+'/'))
        out.setdefault(k,[]).append(row)
    return {k:digest(v) for k,v in out.items()}
bases=[p for c in trees for p in monitored(c)]
network_defaults={'net.core.default_qdisc':'fq','net.ipv4.tcp_congestion_control':'bbr'}
def valid_sys(d):
    need(isinstance(d,dict) and re.fullmatch(r'([01][0-9]|2[0-3]):[0-5][0-9]|off|none',d['time']),'计划时间异常')
    rules=d['ufw']
    need(type(rules)==list and all(isinstance(r,str) and re.fullmatch(r'[1-9][0-9]{0,4}/(tcp|udp)/[46]',r)
         and int(r.split('/')[0])<=65535 for r in rules) and rules==sorted(set(rules)),'受管防火墙规则清单异常')
    check_policy(d['policy'])
    net=d['network']
    need(isinstance(net,dict) and all(k in network_defaults and v==network_defaults[k] for k,v in net.items()),
         '备份中的网络参数不受支持')
    return d
def network_state():
    values={}
    for k in network_defaults:
        path=root/'proc/sys'/k.replace('.','/')
        if path.is_file():values[k]=path.read_text().strip()
    return values
def system_info(raw):
    d=json.loads(raw)
    d['policy']=read_policy()
    d['network']={k:v for k,v in network_state().items() if network_defaults[k]==v}
    return valid_sys(d)

def agh_target(d,home):
    # 仅在原始包与清单逐字节核验后转换暂存副本。目标机账号和权限不取自归档。
    rule=os.environ.get('CB_AGH_UNIT')
    if not rule:
        need(base,'缺少受管 AdGuard Home 服务模板')
        return
    conf,unit=files['agh']
    target=home/unit
    if target.exists():
        template=(rule+'\n').encode()
        legacy=(os.environ['CB_AGH_LEGACY']+'\n').encode()
        need(target.read_bytes() in (template,legacy),'AdGuard Home 备份含自定义服务单元，未恢复。')
        target.write_bytes(template)
        target.chmod(0o644)
    if (home/conf).exists():(home/conf).chmod(0o600)
    filters=home/trees['agh'][0]
    if filters.exists():
        filters.chmod(0o700)
        for p in filters.rglob('*'):p.chmod(0o700 if p.is_dir() else 0o600)
    d['parts']['agh']['roots']=groups(record(home,'agh'))

job_path='etc/logrotate.d/xray_manager_jobs'
# 当前脚本在不同主机上备份的受管现场可不同，恢复一律生成当前模板。
current_job=(os.environ['CB_JOB_RULE']+'\n').encode()
job_templates={(os.environ[k]+'\n').encode() for k in ('CB_JOB_RULE','CB_JOB_WEEKLY','CB_JOB_LEGACY')}
def job_digest(data,mode=0o644):
    return digest([(job_path,'f',mode,hashlib.sha256(data).hexdigest())])

def system_target(d,home):
    x=d['parts']['system']
    if x['roots']:
        local=root/job_path
        if os.path.lexists(local):
            parents(local.parent)
            need(regular(local) and local.read_bytes() in job_templates,
                 '本机维护日志轮转规则包含自定义内容，请先核对。')
        if job_path in x['roots'] or local.exists():
            target=home/job_path
            target.parent.mkdir(parents=True,exist_ok=True)
            target.write_bytes(current_job)
            target.chmod(0o644)
            x['roots']=groups(record(home,'system'))
    # 镜像提供的 BBR/fq 只记录生效值。目标机缺省时按 tuning_render 顺序补入受管模板。
    wanted=x['system']['network']
    if not wanted:return
    rel='etc/sysctl.d/99-xray.conf'
    target=home/rel
    lines=target.read_text().splitlines(True) if target.is_file() else []
    def setting(line):
        key,_,v=re.split('[#;]',line,maxsplit=1)[0].partition('=')
        return key.strip().lstrip('-').replace('/','.'),v.strip()
    supplied=set()
    for path in [root/'etc/sysctl.conf',*sorted((root/'etc/sysctl.d').glob('*.conf'))]:
        if path==root/rel or not path.is_file():continue
        for line in path.read_text(errors='replace').splitlines():
            k,v=setting(line)
            if k in wanted:
                need(v==wanted[k],f'{path.name} 已另行设置 {k}，请先核对')
                supplied.add(k)
    managed=dict(map(setting,lines))
    order=[*network_defaults,'net.ipv4.tcp_fastopen','net.core.somaxconn','net.core.netdev_max_backlog','net.ipv4.tcp_max_syn_backlog']
    edited=False
    for k in network_defaults:
        if k not in wanted:continue
        if k in managed:
            need(managed[k]==wanted[k],'受管调优文件与网络设置不一致')
        elif k not in supplied:
            later=order[order.index(k)+1:]
            i=next((j for j,line in enumerate(lines) if setting(line)[0] in later),len(lines))
            if i and not lines[i-1].endswith('\n'):lines[i-1]+='\n'
            lines.insert(i,k+' = '+wanted[k]+'\n')
            edited=True
    if edited:
        target.parent.mkdir(parents=True,exist_ok=True)
        target.write_text(''.join(lines))
        target.chmod(0o644)
        x['roots']=groups(record(home,'system'))
def validate_meta(d):
    need(d['format']==1 and stamp.fullmatch(d['id']) and d['kind'] in (*events,'manual') and clean(d['note']))
    need(type(d['created'])==int and type(d['parts'])==dict)
    for c in choose(d['parts']):
        x=d['parts'][c]
        if 'mode' in x:need(c=='xray' and x['mode']=='light')
        need(hex64.fullmatch(x['sha256']) and type(x['size'])==int and x['size']>0)
        need(set(x['roots'])<=set(monitored(c)) and all(hex64.fullmatch(v) for v in x['roots'].values()))
        if c=='system':
            inf=valid_sys(x['system'])
            if 'partial' in x:
                need(x['partial']=='retained' and (d['kind']=='manual' or
                     (inf['time']=='none' and files['system'][0] not in x['roots'])))
            if not x['roots']:
                need(not inf['network'] and inf['time']=='none' and not inf['ufw'],
                     '仅策略备份中的系统设置异常')
        elif x.get('partial')=='data':
            need(data_only(c) and any(data_only(c)==k or data_only(c).startswith(k+'/') for k in x['roots']))
        elif x.get('partial')=='retained':
            need(c in ('acme','nginx','agh','bark') and x['roots'] and d['kind']=='manual')
        else: need('partial' not in x and all(any(n==k or n.startswith(k+'/') for k in x['roots']) for n in required[c]))
    return d
def seal(p,d):
    validate_meta(d)
    atom(p/'manifest.json',{'metadata':d,'sha256':digest(d)})
def load(i):
    need(stamp.fullmatch(i),'恢复点编号无效')
    p=store/i
    owned(p,True); owned(p/'manifest.json')
    doc=json.loads((p/'manifest.json').read_text())
    d=doc['metadata']
    need(d['id']==i and doc['sha256']==digest(d),'恢复点清单校验失败')
    return validate_meta(d)
def listing(menu=False):
    if not store.exists():return []
    items=[]
    for p in store.iterdir():
        if stamp.fullmatch(p.name):
            try:items.append(load(p.name))
            except Exception:
                if menu:print('manifest',p.name,'skip','清单异常',sep='\t')
                else:print('  已略过异常恢复点 '+p.name,file=sys.stderr)
    return sorted(items,key=lambda d:(d['created'],d['id']),reverse=True)
def plan_issue(x,archive):
    # 计划以主机上的开关文件和定时时间为准，异常副本不能挤掉最后一个可恢复的计划。
    if x.get('partial')=='retained':return ''
    # 轮换只依据归档本身。目标机的自定义规则在恢复预览和提交时另行保护。
    if job_path in x['roots']:
        try:
            with tarfile.open(archive,'r:gz') as tar:
                entry=tar.getmember(job_path)
                if not entry.isfile() or entry.size not in {len(v) for v in job_templates}:
                    return '维护日志轮转规则包含自定义内容，请先核对。'
                with tar.extractfile(entry) as f:data=f.read()
                if data not in job_templates:return '维护日志轮转规则包含自定义内容，请先核对。'
                if job_digest(data,entry.mode)!=x['roots'][job_path]:return '维护日志轮转规则与清单不一致'
        except (KeyError,OSError,ValueError,tarfile.TarError,EOFError):
            return '维护日志轮转规则不可读'
    name=files['system'][0]
    at=x['system']['time']
    if name not in x['roots']:return '' if at=='none' else '缺少维护计划设置'
    if at=='none':return '管理参数中缺少维护计划时间'
    try:
        with tarfile.open(archive,'r:gz') as tar:
            entry=next((item for item in tar if item.name==name),None)
            if entry is None or not entry.isfile() or entry.mode!=0o600:return '维护计划文件或权限异常'
            with tar.extractfile(entry) as f:raw=f.read()
            if digest([(name,'f',entry.mode,hashlib.sha256(raw).hexdigest())])!=x['roots'][name]:
                return '维护计划文件与清单不一致'
            flags=json.loads(raw.decode('utf-8-sig'))
    except (OSError,ValueError,RecursionError,tarfile.TarError,EOFError):
        return '维护计划设置不可读'
    keys={'os','agh','xray','geo','acme'}
    if (type(flags)!=dict or set(flags) not in (keys,keys|{'bark'}) or
        not all(type(v)==bool for v in flags.values())):return '维护计划设置格式错误'
    return '' if any(flags.values())==(at!='off') else '维护计划时间与项目开关不一致'

def partfile(d,c,*,plan=''):
    ident=d['origins'][c] if d['id'].startswith('mix:') else d['id']
    p=store/ident/(c+'.tar.gz')
    owned(p)
    x=d['parts'][c]
    need(p.stat().st_size==x['size'] and filehash(p)==x['sha256'],names[c]+' 压缩包校验失败')
    if c=='system' and plan:
        issue=plan_issue(x,p)
        if issue:
            if plan=='restore':raise InvalidPlan(issue)
            print('  系统设置仅供核对，不能自动恢复  '+ident+'  '+issue,file=sys.stderr)
    return p
def unpack(d,c,home,*,plan=''):
    p=partfile(d,c,plan=plan)
    seen=set(); dirs=[]; total=0
    with tarfile.open(p,'r:gz') as t:
        for item in t:
            n=item.name
            typ='f' if item.isfile() else 'd' if item.isdir() else 'l' if item.issym() else ''
            need(typ and n not in seen and not item.issparse() and not item.mode&0o7000 and len(seen)<100000)
            seen.add(n); valid_path(c,n,typ,item.linkname)
            dest=home/n
            parents(dest.parent)
            need(not os.path.lexists(dest))
            dest.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
            if typ=='f':
                if n==data_only(c):need(item.size>0,names[c]+' 备份中的'+data_labels[c]+'为空。')
                total+=item.size
                need(total<=8*1024**3 and item.size>=0 and shutil.disk_usage(home).free>item.size+16*1024**2,'空间不足或归档过大')
                with t.extractfile(item) as stream, dest.open('xb') as f:shutil.copyfileobj(stream,f)
                dest.chmod(item.mode)
            elif typ=='d':
                dest.mkdir();dirs.append((dest,item.mode))
            else: dest.symlink_to(item.linkname)
    for dest,m in dirs:dest.chmod(m)
    x=d['parts'][c]
    need(groups(record(home,c))==x['roots'],names[c]+' 解包后内容校验失败')
    if c=='xray':need(light_home(home)==(x.get('mode')=='light'),'Xray 恢复点模式与管理参数不一致')
    if c=='bark':need(bark_state(home)==x['db_state'],'注册库校验异常')

def point_time(i):
    return f'{i[:4]}-{i[4:6]}-{i[6:8]} {i[9:11]}:{i[11:13]}:{i[13:15]}'

def list_points(menu):
    kinds=dict(manual='手动',edit='修改前',install='安装或卸载前',update='更新前',restore='恢复前',scheduled='定时')
    for d in listing():
        i=d['id']
        components=' '.join(choose(d['parts']))
        if menu:
            kind=kinds[d['kind']]
            if d['parts'].get('xray',{}).get('mode')=='light':kind+=' · 轻量'
            size=size_text(sum(x['size'] for x in d['parts'].values()))
            print(i,point_time(i),kind,size,components,d['note'],sep='\t')
        else:print(i,d['kind'],components,d['note'],sep='  ')

def size_text(n):
    for unit in ('B','KiB','MiB','GiB','TiB','PiB'):
        if n<1024 or unit=='PiB':
            return f'{n:.1f}'.removesuffix('.0')+' '+unit
        n/=1024

def volume_info(path):
    v=shutil.disk_usage(path)
    return size_text(v.free),int(v.free<1024**3 or v.free*10<v.total)

def space_report(deep):
    # 空间页仅额外核验系统包。首页只读大小，巡检核验所有包。
    location=store
    while not location.exists(): location=location.parent
    free,low=volume_info(location)
    sysfree,syslow='-',0
    if location.stat().st_dev!=root.stat().st_dev:
        sysfree,syslow=volume_info(root)
    counts=[0,0]; sizes=[0,0]; bad=0
    systems=[0,0]; system_sizes=[0,0]
    automatic=dict.fromkeys(trees,0)
    try: keep=read_policy()['keep']
    except Exception: keep=0
    for p in (store.iterdir() if store.exists() else ()):
        if not stamp.fullmatch(p.name): continue
        try:
            point=load(p.name)
            i=0 if point['kind']=='manual' else 1
            counts[i]+=1
            sizes[i]+=(p/'manifest.json').stat().st_size
            for c in sorted(point['parts'],key=lambda k:k!='system'):
                x=point['parts'][c]
                part=p/(c+'.tar.gz')
                owned(part)
                actual=part.stat().st_size
                sizes[i]+=actual
                need(actual==x['size'])
                if c=='system' and x['roots'] and op!='overview':
                    issue=scope_error(point,c)
                    try:partfile(point,c,plan='restore')
                    except InvalidPlan as exc:
                        issue=str(exc)
                        if deep:print('  系统设置仅供核对，不能自动恢复  '+p.name+'  '+issue,file=sys.stderr)
                    index=int(bool(issue))
                    systems[index]+=1
                    system_sizes[index]+=actual
                elif deep:partfile(point,c)
                if i and op=='space':automatic[c]+=1
        except Exception:
            bad+=1
            if deep: print('  备份校验异常  '+p.name,file=sys.stderr)
    if op=='overview':
        if bad: print('异常',str(bad)+' 个')
        elif not sum(counts): print('暂无')
        else: print(sum(counts),'个 ·',size_text(sum(sizes)))
        return
    fields=[counts[0],size_text(sizes[0]),counts[1],size_text(sizes[1]),keep,free,low,sysfree,syslow,bad]
    if op=='space':fields.append(' '.join(f'{c}:{n}' for c,n in automatic.items()))
    for number,size in zip(systems,system_sizes):fields.extend((number,size_text(size)))
    print(*fields,sep='|')

def restore_record(i):
    return store/('.restore-'+('mix' if i.startswith('mix:') else i)+'.json')
def require_settled(p):
    # 未完成交换时，恢复记录是原件所在位置的唯一索引。
    owned(p)
    need('publishing' not in json.loads(p.read_text()),'文件发布中断，请先按原范围重试，不能丢弃进度或删除恢复点。')
def retry_state(p):
    owned(p)
    return ('rollback:' if 'publishing' in json.loads(p.read_text()) else '')+filehash(p)
# 组合仅引用已有组件包，不生成中间恢复点。来源与组件严格一一对应。
def mix_ids(spec):
    need(isinstance(spec,str) and spec.startswith('mix:'),'组合恢复记录异常')
    items=spec[4:].split(',')
    refs={}
    for item in items:
        c,sep,i=item.partition('=')
        need(c in trees and c not in refs and sep and stamp.fullmatch(i),'组合来源或编号无效')
        refs[c]=i
    need(list(refs)==choose(refs),'组件顺序异常')
    return refs
def pending_mix():
    p=restore_record('mix')
    if not os.path.lexists(p):return ''
    owned(p)
    record=json.loads(p.read_text())
    need(type(record)==dict,'组合恢复记录异常')
    spec=record.get('mix')
    mix_ids(spec)
    return spec
def needs_unit(d,c):
    return d['parts'][c].get('partial')=='data' and not regular(root/required[c][1])
def mix_load(spec):
    refs=mix_ids(spec)
    need(pending_mix() in ('',spec),'请先处理上次未完成的组合恢复。')
    points={i:load(i) for i in set(refs.values())}
    parts={}
    for c,i in refs.items():
        need(not os.path.lexists(restore_record(i)),'该恢复点有未完成的单点恢复，请先处理。')
        x=points[i]['parts'].get(c)
        need(x and x.get('partial')!='retained',names[c]+' 在所选恢复点中不可用，请重新选择。')
        parts[c]=x
    return dict(id=spec,parts=parts,origins=refs)
retained_reason='卸载后留存资料'
def scope_error(d,c):
    x=d['parts'][c]
    if x.get('partial')=='retained':return retained_reason
    if c not in light_parts and light_managed():return '轻量模式不管理此组件'
    if c=='xray' and (os.path.lexists(root/files[c][0]) or regular(retained)) and light_managed()!=(x.get('mode')=='light'):
        return '部署模式不同，请先切换模式'
    if needs_unit(d,c):return '仅数据备份，缺少目标机服务单元'
    if c=='system' and x['roots']:
        if x['system']['time']=='none':
            if os.path.lexists(root/files[c][0]):return '备份缺少维护计划'
        elif files[c][0] not in x['roots']:return '缺少维护计划设置'
    return ''
def selectable(d,combined=False):
    for c in choose(d['parts']):
        if combined and c=='system' and not d['parts'][c]['roots']:continue
        reason=scope_error(d,c)
        if not reason:
            try:partfile(d,c,plan='restore')
            except InvalidPlan as e:reason=str(e)
            except (OSError,Invalid):reason='压缩包损坏'
        if reason:
            if combined:
                print(c,d['id'],'skip',reason,sep='\t')
                continue
            if reason==retained_reason:continue
            print('  已跳过 '+names[c]+' '+d['id']+'（'+reason+'）',file=sys.stderr)
        else:yield c
def choices():
    for d in listing(menu=True):
        i=d['id']
        if os.path.lexists(restore_record(i)):
            for c in choose(d['parts']):print(c,i,'skip','单点恢复未完成',sep='\t')
            continue
        for c in selectable(d,combined=True):
            x=d['parts'][c]
            print(c,i,d['kind'],x.get('partial',x.get('mode','full')),sep='\t')
def restore_scope(d,cs):
    # 范围只供选择器预填，后续仍须校验来源、当前状态和各组件压缩包。
    p=restore_record(d['id'])
    if not os.path.lexists(p):return cs
    owned(p)
    record=json.loads(p.read_text())
    need(type(record)==dict,'恢复记录异常')
    chosen=record.get('selected')
    need(type(chosen)==list and choose(chosen)==chosen and set(chosen)<=set(d['parts']),'上次勾选范围记录异常')
    print('  仅重试上次勾选的组件  '+'、'.join(names[c] for c in chosen),file=sys.stderr)
    if 'publishing' in record:return ['rollback:']+chosen
    need(set(chosen)<=set(cs),'上次选择的组件当前不可用，未缩小恢复范围。')
    return ['retry:']+chosen
def delete_state(i):
    spec=pending_mix()
    if spec:need(i not in mix_ids(spec).values(),'该恢复点用于尚未完成的组合恢复，请先继续恢复或放弃重试。')
    p=restore_record(i)
    if not os.path.lexists(p): return 'none'
    owned(p)
    return filehash(p)
deployment={'xray','nginx','acme'}
def rotating():
    spec=pending_mix()
    pinned=set(mix_ids(spec).values()) if spec else set()
    return [d for d in listing() if d['kind']!='manual' and d['id'] not in pinned
            and not os.path.lexists(restore_record(d['id']))]
def retention_candidates():
    # 没有组件超出份额时只读清单，避免每次自动备份都重算全部归档摘要。
    points=rotating()
    keep=read_policy()['keep']
    excess={c for c in trees if sum(c in d['parts'] for d in points)>keep}
    if not excess:print('none');return
    certs=[d for d in points if 'acme' in d['parts']]
    stack=bool(excess&deployment) and sum(deployment<=set(d['parts']) for d in certs)>1
    if 'acme' in excess or stack:
        for d in certs:print(d['id'],'stack' if stack and deployment<=set(d['parts']) else 'acme')
def prune_plan():
    keep=read_policy()['keep']
    counts=dict.fromkeys(trees,0)
    full=set()
    protected=scheduled=False
    xray_modes=set()
    plan={}
    for d in rotating():
        verified=set()
        expired=[]
        for c in d['parts']:
            try:partfile(d,c,plan='restore')
            except InvalidPlan as e:
                print('  保留系统设置副本供人工检查 '+d['id']+'  '+str(e),file=sys.stderr)
                continue
            except (OSError,Invalid):
                print('  保留损坏副本供人工检查 '+d['id']+' '+names[c],file=sys.stderr)
                continue
            counts[c]+=1
            # 若最近的副本只有配置或数据库，额外保护最后一份含服务单元的完整副本。
            complete=bool(d['parts'][c]['roots']) and not d['parts'][c].get('partial')
            if counts[c]>keep and (not complete or c in full):
                expired.append(c)
            if complete:
                verified.add(c)
                if c=='xray':
                    mode=d['parts'][c].get('mode','full')
                    if mode not in xray_modes and c in expired:expired.remove(c)
                    xray_modes.add(mode)
                # 没有计划的普通系统点可以保留，但不能挤掉最后一个能在已配置机器上恢复的副本。
                if (c=='system' and not scheduled and files[c][0] in d['parts'][c]['roots']
                    and d['parts'][c]['system']['time']!='none'):
                    scheduled=True
                    if c in expired:expired.remove(c)
        full.update(verified)
        # 额外保留最近一组同一时间的完整站点、证书和代理，以便整机恢复。
        if not protected and deployment<=verified:
            protected=True
            expired=[c for c in expired if c not in deployment]
        if d['id']==os.environ.get('CB_KEEP_STACK'):
            expired=[c for c in expired if c not in deployment]
        if d['id']==os.environ.get('CB_KEEP_CERT') and 'acme' in expired:expired.remove('acme')
        if expired:plan[d['id']]=expired
    return plan
def drop(d,comps):
    p=store/d['id']
    targets=[p/(c+'.tar.gz') for c in comps]
    need(all(regular(t) for t in targets))
    if set(comps)==set(d['parts']):
        need(set(p.iterdir())==set(targets+[p/'manifest.json']),'目录含未知文件，未删除')
        tmp=store/('.deleting-'+secrets.token_hex(12))
        p.rename(tmp)
        shutil.rmtree(tmp)
    else:
        for c in comps:del d['parts'][c]
        seal(p,d)
        for f in targets:f.unlink()
def prune(plan):
    for i,a in plan.items():drop(load(i),a)
def agh_reordered(d,folder,roots):
    # AGH 升级会重排 YAML 映射。只在自动去重时比较两份原文，恢复和摘要仍逐字节校验。
    name=data_only('agh')
    prior=d['parts']['agh']['roots']
    if name not in prior or name not in roots or {**prior,name:roots[name]}!=roots:return False
    def read(path,expected):
        with tarfile.open(path,'r:gz') as t:
            entry,=(m for m in t if m.name==name)
            need(entry.isfile() and 0<entry.size<=1024*1024)
            with t.extractfile(entry) as f:raw=f.read()
        need(digest([(name,'f',entry.mode,hashlib.sha256(raw).hexdigest())])==expected[name])
        return entry.mode,raw
    try:
        old,a=read(partfile(d,'agh'),prior)
        new,b=read(folder/'agh.tar.gz',roots)
        if old!=new or b'#' in a or sorted(a.splitlines(True))!=sorted(b.splitlines(True)):return False
        import yaml
        special=(yaml.tokens.AliasToken,yaml.tokens.AnchorToken,yaml.tokens.TagToken,yaml.tokens.DirectiveToken)
        for raw in (a,b):
            need(not any(isinstance(token,special) for token in yaml.scan(raw,Loader=yaml.SafeLoader)))
        def view(node):
            if node.id=='scalar':return node.tag,node.style,node.value
            if node.id=='sequence':return node.tag,[view(n) for n in node.value]
            need(node.tag=='tag:yaml.org,2002:map')
            pairs={}
            for key,value in node.value:
                need(key.tag=='tag:yaml.org,2002:str' and key.value not in pairs)
                pairs[key.value]=view(value)
            return pairs
        return view(yaml.compose(a,Loader=yaml.SafeLoader))==view(yaml.compose(b,Loader=yaml.SafeLoader))
    except Exception:
        return False  # 含重复键、引用、无法解析或校验失败时仍创建备份。
def capture(kind,note,sysinfo,selected,residual=False):
    import time
    need(kind in (*events,'manual') and clean(note))
    pol=read_policy()
    cs=choose(selected)
    check_data_sources(cs)
    need(set(cs)<=set(available())|({'nginx','acme','agh','bark'} if residual else set()),'可备份组件清单已变化或有组件不完整')
    now=time.time_ns()
    ident=datetime.datetime.fromtimestamp(now/1e9,datetime.timezone(datetime.timedelta(hours=8))).strftime('%Y%m%d-%H%M%S.')+secrets.token_hex(4)
    meta=dict(format=1,id=ident,created=now,kind=kind,note=note,parts={})
    tmp=P(tempfile.mkdtemp(dir=store,prefix='.building-'))
    try:
        for c in cs:
            arch=tmp/(c+'.tar.gz')
            with tarfile.open(arch,'x:gz',compresslevel=3,dereference=False) as t:
                rows=record(root,c,t)
            need((rows or (c=='system' and policy.is_file())) and rows==record(root,c),names[c]+' 有并发修改，请重试')
            x={'roots':groups(rows),'size':arch.stat().st_size,'sha256':filehash(arch)}
            if c=='xray' and light_home(root):x['mode']='light'
            if residual and (c=='system' or c not in available()):
                x['partial']='retained'
            elif data_only(c) and not all(os.path.lexists(root/n) for n in required[c]):
                x['partial']='data'
                print('  '+names[c]+' 缺少服务单元，仅保留配置或数据。恢复时保留目标机服务单元。',file=sys.stderr)
            if c=='system':
                x['system']=system_info(sysinfo) if rows else dict(time='none',ufw=[],network={},policy=pol)
                if (rows and x['system']['time']=='none' and files[c][0] not in x['roots']
                    and regular(retained) and not has_services()):
                    x['partial']='retained'
            if c=='bark':x['db_state']=bark_state(root)
            meta['parts'][c]=x
        # 重装清理可能已移走卸载标记。只在备份时根据本机留存数据认定一次。
        if kind=='install' and 'system' in cs and len(cs)>1 and not has_services():
            x=meta['parts']['system']
            if (x['system']['time']=='none' and files['system'][0] not in x['roots'] and
                all(v.get('partial')=='data' for k,v in meta['parts'].items() if k!='system')):
                guard=root/files['system'][1]
                if regular(guard):
                    try:cfg=json.loads(guard.read_text())
                    except (ValueError,RecursionError):cfg=None
                    if isinstance(cfg,dict) and cfg.get('installed') is False and cfg.get('mode')=='off':
                        x['partial']='retained'
        if kind!='manual' and pol['dedup']:
            same=True
            # 必须是同一完整的近期恢复点，不能因为各有零散旧副本而跳过组合备份。
            for d in listing():
                if d['kind']=='manual' or not (set(d['parts'])&set(cs)):continue
                if set(cs)<=set(d['parts']):
                    for c,x in meta['parts'].items():
                        y=d['parts'][c]
                        previous=y['roots']
                        if c=='bark' and x.get('db_state') and x['db_state']==y.get('db_state'):
                            previous={**previous,trees[c][0]:x['roots'][trees[c][0]]}
                        try:
                            if c=='agh' and x['roots']!=previous:
                                if agh_reordered(d,tmp,x['roots']):previous=x['roots']
                            else:partfile(d,c)
                        except (Invalid,OSError,tarfile.TarError,EOFError):same=False;break
                        if (x['roots']!=previous or x.get('system')!=y.get('system') or
                            x.get('partial')!=y.get('partial')):
                            same=False;break
                    if same:
                        print('same');return
                break
        seal(tmp,meta)
        need(not os.path.lexists(store/ident))
        tmp.rename(store/ident)
        try:
            with tempfile.TemporaryDirectory(dir=store,prefix='.verify-') as scratch:
                for c in cs:unpack(meta,c,P(scratch),plan='warn')
        except Exception:
            (store/ident).rename(tmp)
            raise
        print(ident)
    finally:
        if tmp.exists():shutil.rmtree(tmp)
def comparison(d,cs,sysinfo,source):
    state={}; diff={}; policy_change=None; network={}; db=None
    light=d['parts']['xray'].get('mode')=='light' if 'xray' in cs else light_managed()
    need(not light or set(cs)<=set(light_parts),'轻量 Xray 不可与网站、证书或 Bark 组合恢复')
    for c in cs:
        x=d['parts'][c]
        current=groups(record(root,c))
        state[c]=current
        changed=[n for n in monitored(c) if x['roots'].get(n)!=current.get(n)]
        if x.get('partial')=='data':
            changed=[n for n in changed if not n.startswith('etc/systemd/system/')]
        if c=='bark' and (op=='preview' or trees[c][0] in changed):
            db=bark_state(root)
            if db and db==x.get('db_state') and trees[c][0] in changed:changed.remove(trees[c][0])
        if c=='system':
            # The absence of protection settings in older archives is not an uninstall request.
            security_path='etc/xray/manager/security.json'
            if security_path not in x['roots'] and security_path in changed:
                changed.remove(security_path)
            current_info=state['runtime']=system_info(sysinfo)
            saved=x['system']
            if not x['roots']:changed=[]  # 卸载后单独留存的策略不能覆盖目标机的文件或计划。
            network=saved['network']
            if network:state['kernel']=network_state()
            # 受管规则只用于比较，应用时按本机 SSH 及服务重算。
            if x['roots'] and (any(current_info[k]!=saved[k] for k in ('time','ufw')) or
                               any(current_info['network'].get(k)!=v for k,v in network.items())):
                changed.append('@system')
            if saved['policy']!=current_info['policy']:
                policy_change={'before':current_info['policy'],'after':saved['policy']}
                changed.append('@policy')
        if changed:diff[c]=changed
    plan=dict(selected=cs,diff=diff,version=digest([d,state]),source=source,policy_change=policy_change,network=network,
                mode='light' if light else 'full',
                system_files='system' in cs and bool(d['parts']['system']['roots']),
                partial=[c for c in cs if d['parts'][c].get('partial')],
                time=d['parts'].get('system',{}).get('system',{}).get('time','none'))
    # 回退后重新启动 Bark 会写一笔空事务。仅重新预览时允许此差异，发布仍核对原始字节。
    if db and op=='preview':
        state['bark'][trees['bark'][0]]=db
        plan['retry_version']=digest([d,state])
    if op in ('apply','seed','seed-retained'):plan['before']=state
    return plan
def swap_paths(a,b):
    # 每个暂存区和目标都在同一目录下。新增、移除和替换均可用相同操作撤回。
    if not os.path.lexists(a):b.rename(a);return
    if not os.path.lexists(b):a.rename(b);return
    libc=ctypes.CDLL(None,use_errno=True)
    if libc.renameat2(-100,os.fsencode(a),-100,os.fsencode(b),2):
        err=ctypes.get_errno()
        raise OSError(err,os.strerror(err))
def erase(p):
    if p.is_symlink() or p.is_file():p.unlink()
    elif p.is_dir():shutil.rmtree(p)
def ensure_parent(p):
    parents(p)
    if p.exists():need(p.is_dir());return
    ensure_parent(p.parent)
    p.mkdir()
    p.chmod(0o700 if p.name in ('manager','AdGuardHome','root') else 0o755)
def rights(c,n,target):
    if c=='agh' and n!=files['agh'][1]:
        shutil.chown(target,user='adguardhome',group='adguardhome')
        if target.is_dir():
            for p in target.rglob('*'):shutil.chown(p,user='adguardhome',group='adguardhome')
    if c=='bark' and n=='var/lib/bark-server':
        for p in (target,target/'bark.db'):shutil.chown(p,user='bark-server',group='bark-server')
    if c=='xray' and n=='etc/xray/config':
        for p in [target,*target.rglob('*')]:shutil.chown(p,group='xray')
    if c=='acme' and n=='etc/nginx/cert':
        for p in target.glob('.xray-pair.*/private.key'):
            need(regular(p))
            if os.environ.get('CB_XRAY_REMOVED')!='1':shutil.chown(p,group='xray')
def sync_targets(paths):
    # 暂存文件、旧件与目录交换必须先于进度落盘。每个涉及的文件系统只刷一次。
    libc=ctypes.CDLL(None,use_errno=True)
    for folder in {p.stat().st_dev:p for p in paths}.values():
        fd=os.open(folder,os.O_DIRECTORY|os.O_NOFOLLOW)
        try:
            if libc.syncfs(fd):
                err=ctypes.get_errno()
                raise OSError(err,os.strerror(err))
        finally:os.close(fd)

def item_hash(c,n,p):
    if n=='@policy':
        if not os.path.lexists(p):return None
        owned(p)
        return filehash(p)
    return groups(record(root,c,only=n,physical=p)).get(n)

def exchanged(c,n,dst,obj,old,new):
    pair=item_hash(c,n,dst),item_hash(c,n,obj)
    if pair==(new,old):return True
    need(pair==(old,new),f'{dst} 或暂存副本已变化，保留现场，请核对 {obj.parent}。')
    return False

def rollback(d,state,cs):
    # 不依赖进程内的计数器。中断在交换之前、之后、甚至回退中途都按同一规则判断。
    p=restore_record(d['id'])
    owned(p)
    need(filehash(p)==state,'恢复进度已变化，请重新预览。')
    r=json.loads(p.read_text())
    need(r['phase']=='preparing' and r['selected']==cs and
         r['source']==digest([d['id'],{c:d['parts'][c] for c in cs}]),'恢复点或勾选范围已变化。')
    rows=r.pop('publishing')
    need(isinstance(rows,list) and rows)
    boxes=set(); seen=set(); undo=[]
    for c,n,name,old,new in rows:
        need(c in cs and (n in monitored(c) or (c,n)==('system','@policy')))
        need(re.fullmatch(r'\.component-[a-z0-9_]{8}',name) and n not in seen and old!=new)
        dst=policy if n=='@policy' else root/n
        parents(dst.parent)
        box=dst.parent/name
        owned(box,True)
        need(box not in boxes and stat.S_IMODE(box.stat().st_mode)==0o700 and
             all(x.name=='new' for x in box.iterdir()))
        boxes.add(box); seen.add(n)
        item=(c,n,dst,box/'new',old,new)
        if exchanged(*item):undo.append(item)
    # 整批核对通过后才开始回退，交换前再确认单项未变。
    for c,n,dst,obj,old,new in reversed(undo):
        if exchanged(c,n,dst,obj,old,new):swap_paths(obj,dst)
    sync_targets(boxes)
    r['rolled_back']=True
    atom(p,r)
    for box in boxes:erase(box)

def publish(d,home,plan,seed=False,retain=False):
    pending=[]; work=set()
    p=restore_record(d['id'])
    progress=None; keep=False
    if os.path.lexists(p):
        require_settled(p)
        progress=json.loads(p.read_text())
        need(progress['phase']=='preparing' and progress['source']==plan['source'] and
             progress['selected']==plan['selected'] and progress['op']==op,'恢复进度与当前计划不一致。')
    elif not base:
        need(plan['diff']=={'system':['@policy']},'未保存恢复进度，未写入。')
    try:
        for c,nodes in plan['diff'].items():
            for n in nodes:
                if n in ('@system','@policy'):continue
                # 新机由目标机安装程序生成单元，避免残缺单元被误认为已有服务。
                if seed and n.startswith('etc/systemd/system/'):continue
                if retain and n==trees['bark'][0] and regular(root/n/'bark.db'):continue
                src=home/n
                dst=root/n
                ensure_parent(dst.parent)
                box=P(tempfile.mkdtemp(dir=dst.parent,prefix='.component-'))
                work.add(box)
                obj=box/'new'
                if src.exists():
                    if src.is_dir():
                        shutil.copytree(src,obj,symlinks=True)
                        # 排除项仅属于当前机器，保持本机响应头、日志和正在使用的锁文件。
                        if c=='acme' and dst.exists():
                            for old in dst.rglob('*'):
                                if exclude(c,str(old.relative_to(root))) and regular(old):
                                    new=obj/old.relative_to(dst)
                                    new.parent.mkdir(mode=0o700,exist_ok=True,parents=True)
                                    if old.name=='reload.lock':os.link(old,new)
                                    else:shutil.copy2(old,new)
                    else:shutil.copy2(src,obj)
                    if not base:rights(c,n,obj)
                pending.append((c,n,dst,obj,plan['before'][c].get(n),d['parts'][c]['roots'].get(n)))
        change=plan['policy_change']
        if change:
            box=P(tempfile.mkdtemp(dir=store,prefix='.component-'))
            work.add(box)
            atom(box/'new',check_policy(change['after']))
            need(read_policy()==change['before'],'备份策略已变化，请重新预览')
            pending.append(('system','@policy',policy,box/'new',
                            item_hash('system','@policy',policy),filehash(box/'new')))
        if pending:
            sync_targets(work)
            keep=True
            if progress:
                rows=[[c,n,obj.parent.name,old,new] for c,n,_,obj,old,new in pending]
                atom(p,dict(progress,publishing=rows))
        for c,n,dst,obj,old,new in pending:
            need(item_hash(c,n,dst)==old,'发布期间目标已变化，请重新预览。')
            swap_paths(obj,dst)
        for c,n,dst,obj,old,new in pending:
            need(item_hash(c,n,dst)==new,names[c]+' 写入后内容不一致')
        sync_targets(work)
    except Exception:
        # 普通错误也按实际文件判断，避免在交换与记录之间中断时丢掉原件。
        if keep:
            failed=False
            for item in reversed(pending):
                _,_,dst,obj,_,_=item
                try:
                    if exchanged(*item):swap_paths(obj,dst)
                except (Invalid,OSError,ValueError,RuntimeError):
                    failed=True
                    work.discard(obj.parent)
                    print(f'  未能回退 {dst}，请核对现场及暂存目录 {obj.parent}',file=sys.stderr)
            if progress and not failed:
                sync_targets(work)
                atom(p,progress)
            keep=failed and bool(progress)
        raise
    else:
        if progress:
            progress['phase']='services'
            progress.pop('rolled_back',None)
            progress.pop('pausing',None)
            progress.pop('policy_change',None)
            atom(p,progress)
        keep=False
    finally:
        if not keep:
            for t in work:erase(t)
retained=root/'etc/xray/manager/uninstalled.json'
def has_services(light=False):
    paths=(*monitored('xray'),files['agh'][1])
    if not light:paths+=(*files['nginx'][1:3],files['bark'][0],required['acme'][1])
    return any(os.path.lexists(root/n) for n in paths)
def sealed_state(light=False):
    parents(retained.parent)
    state={c:groups(record(root,c)) for c in (light_parts if light else trees)}
    need(not has_services(light),
         '仍有服务或站点文件，不能作为完整卸载后的主机。')
    return state
def check_retained(mode=None):
    need(retained.exists(),'存在未登记的旧应用数据，请先核对后再执行整机恢复。')
    owned(retained)
    saved=json.loads(retained.read_text())
    light=isinstance(saved,dict) and set(saved)==set(light_parts)
    need(mode is None or (mode=='light')==light,'保留资料与恢复点的部署模式不同，请先核对。')
    state=sealed_state(light)
    need(saved==state,'卸载后保留文件有变化，未进行覆盖。请先核对。')
    return state
def main():
    parents(store)
    if os.path.lexists(store):owned(store,True)
    elif op in ('save','policy-write','retained-backup'):
        store.mkdir(mode=0o700,parents=True)
    # 不把中断现场备份成正常恢复点，也不允许其他恢复覆盖尚未核对的原件。
    if op in ('save','policy-write','preview','apply','recheck','seed','seed-retained'):
        for marker in store.glob('.restore-*.json'):require_settled(marker)
    if op=='bark-stamp':
        db=root/'var/lib/bark-server/bark.db'
        parents(db.parent)
        need(regular(db) and db.stat().st_size>0,'本机 Bark 注册库缺失、为空或文件异常。')
        # 空事务不代表设备变动。未识别格式时保守比较完整文件。
        print(bark_state(root) or filehash(db))
    elif op=='retained-seal':atom(retained,sealed_state(args==['light']))
    elif op=='retained-check':check_retained(*args)
    elif op=='retained-backup':
        state=check_retained()
        residual=[k for k in state if state[k]]
        if residual:capture('manual','卸载后保留数据',args[0],residual,True)
        else:print('empty')
    elif op=='choices':choices()
    elif op=='pending-mix':print(pending_mix())
    elif op in ('mix-state','abandon-mix'):
        spec=pending_mix()
        need(spec and spec==args[0],'组合恢复记录已变更，请重新进入菜单。')
        p=restore_record('mix')
        if op=='mix-state':print(retry_state(p))
        else:
            need(len(args)==2 and filehash(p)==args[1],'组合恢复进度已变更，记录已保留。')
            require_settled(p)
            p.unlink()
    elif op=='policy':print(jsonstr(read_policy()))
    elif op=='policy-write':
        need(len(args)==2 and args[1],'缺少预期备份策略，请重新打开菜单')
        new,old=args
        need(check_policy(json.loads(old))==read_policy(),'策略已被修改，请重新打开菜单')
        atom(policy,check_policy(json.loads(new)))
    elif op=='select':
        kind,*cs=args
        light=light_managed()
        if kind=='manual':
            cs=choose(cs or available())
            need(not light or set(cs)<=set(light_parts),'轻量模式只备份 Xray、AdGuard Home 与系统设置')
            check_data_sources(cs)
            print(' '.join(cs));return
        need(kind in events)
        pol=read_policy()
        if pol[kind]:
            if kind=='scheduled':cs=pol['components']
            need(set(cs)<=set(trees))
            if light:cs=[c for c in cs if c in light_parts]
            check_data_sources(cs)
            present=available()
            if 'bark' in cs and 'bark' not in present and os.path.lexists(root/files['bark'][1]):
                if kind=='edit':
                    raise Invalid('缺少 Bark 注册库，无法备份已有通知设置。请核对 Bark 数据，原设置已保留。')
                if kind=='scheduled':
                    print('  Bark 注册库不可用，定时备份未包含通知设置。',file=sys.stderr)
            if kind=='restore':
                # 空目录可直接补装。已有文件却无法备份时，不能静默跳过再覆盖。
                for c in cs:
                    if c not in present:
                        need(all(t=='d' for _,t,_,_ in scan(root,c)),
                             names[c]+' 已有文件但组件不完整，无法创建恢复前备份。请先核对现有文件。')
            print(' '.join(k for k in present if k in cs))
    elif op in ('overview','space','inventory-check'):space_report(op=='inventory-check')
    elif op=='available':
        if not args:print(' '.join(available()));return
        d=load(args[0])
        cs=list(selectable(d))
        if args[1:]==['restore']:cs=restore_scope(d,cs)
        need(cs,'该恢复点没有可用组件。')
        print(' '.join(cs))
    elif op=='list':
        list_points(args==['menu'])
    elif op=='retention':retention_candidates()
    elif op=='finish-restore':prune(prune_plan())
    elif op=='save':capture(*args[:3],args[3:])
    elif op=='prune':
        plan=prune_plan()
        if not args:
            for i,cs in plan.items():print(i,'、'.join(names[c] for c in cs))
        else:
            need(args[0]=='\n'.join(i+' '+'、'.join(names[c] for c in cs) for i,cs in plan.items()),'备份清单已变化')
            prune(plan)
    else:
        i,*rest=args
        restoring=op in ('preview','apply','recheck','seed','seed-retained')
        if (restoring or op=='rollback') and i.startswith('mix:'):
            d=mix_load(i)
        else:
            d=load(i)
            if restoring:
                spec=pending_mix()
                if spec:need(i not in mix_ids(spec).values(),'该恢复点正在组合恢复中，请先处理重试。')
        if op=='rollback':
            state,*parts=rest
            rollback(d,state,choose(parts))
        elif op=='unpack-cert':
            need('acme' in d['parts'] and rest[1:] in ([],['stack']))
            scratch=P(rest[0])
            parents(scratch);owned(scratch,True)
            for c in (('xray','nginx','acme') if len(rest)==2 else ('acme',)):unpack(d,c,scratch)
        elif op=='details':
            print('  恢复点      '+i)
            print('  北京时间    '+point_time(i))
            print('  备注        '+(d['note'] or '无'))
            for c in choose(d['parts']):
                x=d['parts'][c]
                print('  '+names[c]+'  '+str(x['size'])+' 字节')
                if c=='xray':print('    部署模式  '+('轻量' if x.get('mode')=='light' else '完整'))
                if x.get('partial')=='data':print('    仅配置或数据，不含服务单元。')
                if x.get('partial')=='retained':print('    卸载保留资料，仅用于人工核对或提取。')
                for n in sorted(x['roots']):print('    /'+n)
                if c=='system':
                    inf=x['system']
                    if not x['roots']:print('    仅备份策略，不含主机文件。')
                    issue=scope_error(d,c)
                    if not issue:
                        try:partfile(d,c,plan='restore')
                        except InvalidPlan as exc:issue=str(exc)
                        except (OSError,Invalid):issue='系统压缩包损坏'
                    if issue:print('    仅供核对，不能自动恢复  '+issue)
                    else:print('    每日维护  '+{'off':'已停用','none':'未配置'}.get(inf['time'],inf['time']))
                    for family in ('4','6'):
                        rules=[r[:-2] for r in inf['ufw'] if r.endswith('/'+family)]
                        print('    受管 IPv'+family+'  '+(', '.join(rules) or '无记录'))
                    if inf['network']:print('    网络调优  '+' / '.join(v for v in ('bbr','fq') if v in inf['network'].values()))
                    pol=inf['policy']
                    print(f"    自动备份  每个组件保留 {pol['keep']} 份，去重"+('开启' if pol['dedup'] else '关闭'))
        elif op=='retry-state' and os.path.lexists(restore_record(i)):print(retry_state(restore_record(i)))
        elif op in ('delete-state','retry-state'):print(delete_state(i))
        elif op=='abandon-single':
            state=delete_state(i)
            need(state!='none' and rest==[state],'恢复进度已变化，未清除。请重新选择。')
            require_settled(restore_record(i))
            restore_record(i).unlink()
        elif op=='delete':
            # 菜单确认期间可能建立新记录或完成另一轮重试，在管理锁内重新核对。
            state=delete_state(i)
            need(state==(rest[0] if rest else 'none'),'未完成的恢复记录已变化或未经确认，未删除。请重新选择。')
            if state!='none':require_settled(restore_record(i))
            drop(d,choose(d['parts']))
            if state!='none':restore_record(i).unlink()
        elif op=='verify':
            with tempfile.TemporaryDirectory(dir=store,prefix='.verify-') as tmp:
                for c in choose(d['parts']):unpack(d,c,P(tmp),plan='warn')
        elif restoring:
            tmp,info,*parts=rest
            cs=choose(parts)
            if i.startswith('mix:'):need(cs==list(d['parts']),'所选组件和组合来源不一致')
            need(set(cs)<=set(d['parts']),'恢复点不包含所选组件')
            for c in cs:
                reason=scope_error(d,c)
                need(not reason,names[c]+' '+reason+'，请重新选择。')
            source=digest([i,{c:d['parts'][c] for c in cs}])
            home=P(tmp)/'root'; plan=P(tmp)/'plan.json'
            parents(home)
            if op=='preview':
                home.mkdir()
                for c in cs:unpack(d,c,home,plan='restore')
                if 'agh' in cs:agh_target(d,home)
                if 'system' in cs:system_target(d,home)
                current=comparison(d,cs,info,source)
                atom(plan,current)
                # 空机可能尚无 jq。直接返回向导所需摘要，完整差异保留在计划中。
                print(current['mode'],int(current['system_files']),current['time'],current['source'],
                      int(bool(current['policy_change'])),int(bool(current['partial'])),
                      ' '.join(current['network']),' '.join(sorted(current['diff'])),sep='|')
            else:
                # 重算预览后的暂存文件摘要。来源仍以原始清单和选区为准。
                for c in cs:
                    partfile(d,c,plan='restore')
                    d['parts'][c]['roots']=groups(record(home,c))
                current=comparison(d,cs,info,source)
                prior=json.loads(plan.read_text())
                need(current['source']==prior['source'] and current['version']==prior['version'],
                     '恢复点、暂存文件或目标已变化，请重新预览')
                if op=='recheck':return
                if op=='seed-retained':check_retained(d['parts']['xray'].get('mode','full'))
                publish(d,home,current,op.startswith('seed'),op=='seed-retained')
        else:raise Invalid('操作无效')
try:main()
except Invalid as e:print('  '+str(e),file=sys.stderr);sys.exit(1)
except (OSError,ValueError,KeyError,TypeError,RuntimeError,tarfile.TarError,EOFError,shutil.Error) as e:
    print('  组件备份检查失败（'+type(e).__name__+'），请检查清单、空间、权限与文件布局。',file=sys.stderr)
    sys.exit(1)
