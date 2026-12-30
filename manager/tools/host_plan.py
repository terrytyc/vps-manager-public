import os,sys,pathlib,re,stat,shutil
out,base=map(pathlib.Path,sys.argv[1:])
def read(rel):
    p=base/rel
    if not p.exists() or p.resolve()!=p or not p.is_file():return ''
    st=p.stat()
    if st.st_nlink!=1 or st.st_uid!=0 or st.st_mode&0o022:return ''
    return p.read_text()
def save(name,rel,old,new):
    if old!=new:
        (out/(name+'.orig')).write_text(old)
        (out/name).write_text(new)
        print('  拟整理  /'+rel)
# 只接受单条 DHCP 声明，存在附加路由、接口别名或其他 stanza 时留给管理员。
rel='etc/network/interfaces'
cfg=read(rel)
eth1=base/'sys/class/net/eth1'
eth0=base/'sys/class/net/eth0'
raw=[i.strip() for i in cfg.splitlines() if i.strip() and not i.lstrip().startswith('#')]
known=['auto lo','iface lo inet loopback','auto eth0','iface eth0 inet dhcp','auto eth1','iface eth1 inet dhcp']
simple=[i for i in raw if i!='source /etc/network/interfaces.d/*']==known
if simple and not eth1.exists() and eth0.exists() and not any((base/'etc/network/interfaces.d').glob('*')):
    new=''.join(i for i in cfg.splitlines(True) if i.strip() not in known[-2:])
    save('interfaces',rel,cfg,new)
# 保留镜像自身的调优文件。有相同设置时，脚本不重复写入。
pat=re.compile(r'^\s*([\w.]+)\s*=\s*([\w.-]+)\s*$')
def rows(s):
    return {m[1]:m[2] for line in s.splitlines() if (m:=pat.fullmatch(line))}
managed='etc/sysctl.d/99-xray.conf'
mk=read(managed)
vendor=read('etc/sysctl.d/99-osbuild-template.conf')
custom='etc/sysctl.d/sysctl.conf'
text=read(custom)
allowed={'net.core.default_qdisc':'fq','net.ipv4.tcp_congestion_control':'bbr','net.ipv4.tcp_fastopen':'3'}
def filterlines(s,other,oldnic):
    kept=[]
    for line in s.splitlines(True):
        m=pat.fullmatch(line)
        if m:
            k,v=m.groups()
            if allowed.get(k)==v==other.get(k):continue
            if oldnic and (k,v) in (('net.ipv4.conf.eth1.rp_filter','0'),('net.ipv4.neigh.eth1.delay_first_probe_time','1')):continue
        kept.append(line)
    return ''.join(kept)
save('legacy',custom,text,filterlines(text,{**rows(vendor),**rows(mk)},(out/'interfaces').exists()))
save('tuning',managed,mk,filterlines(mk,rows(vendor),False))
for f in ('maintenance.log','update.log','system.log','acme.log'):
    p=base/'root/log'/f
    if p.is_file() and p.resolve()==p and p.stat().st_nlink==1 and p.stat().st_uid==0 and stat.S_IMODE(p.stat().st_mode)!=0o600:
        (out/(f+'.mode')).write_text(str(stat.S_IMODE(p.stat().st_mode)))
        print('  限制为仅 root 可读写  /root/log/'+f)
