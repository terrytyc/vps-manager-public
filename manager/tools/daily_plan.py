import os, re, shlex, sys, time
main, action, *args = sys.argv[1:]
clock=r'(?:[01][0-9]|2[0-3]):[0-5][0-9]'
heading='# [xray-manager] 每日维护  '
command=f'/bin/bash {main} --daily'

def offsets(legacy=False):
    # 新表只需近期的冬夏偏移。核对固定小时旧表时也接受 Debian 13 发布以来
    # 本时区实际采用过的偏移，避免取消夏令时一年后把原计划当作手工改动。
    now=time.time()
    start=-366
    if legacy:
        released=time.mktime((2025,8,9,0,0,0,0,0,-1))
        start=min(start,int((released-now)//86400))
    return sorted({time.localtime(now+day*86400).tm_gmtoff//60 for day in range(start,367)})

def fixed(at, offset):
    hour, minute=map(int, at.split(':'))
    hour, minute=divmod((hour*60+minute+offset-480)%1440,60)
    return f'{minute} {hour} * * * {command}'

def guarded(at, minutes):
    # Debian cron 不按 CRON_TZ 调度。小时通配使回拨时两个真实小时都会核对北京时间。
    return rf'{minutes} * * * * if [ {at} = "$(TZ=Asia/Shanghai /bin/date +\%H:\%M)" ]; then {command}; fi'

def next_fixed(hour, minute, now):
    # Debian cron 对不足三小时的时钟跳变补跑固定时间任务，回拨时不重复运行。
    # 从当前时刻往前看三小时，即便查询发生在第二个重复时段，也能识别已执行的分钟。
    target=hour*60+minute
    latest=None
    for utc in range(now-180, now+2*1440+1):
        local=utc+time.localtime(utc*60).tm_gmtoff//60
        if latest is None or abs(local-latest-1)>=180:
            latest=local-1
        if local<=latest:
            continue
        # 取 (latest, local] 内的计划分钟，跳过的任务在跳变后首分钟补跑。
        if utc>now and (local-target)//1440 > (latest-target)//1440:
            return utc*60
        latest=local
    sys.exit('无法确定下一次维护时间，请核对服务器时区。')

def parse_job(line):
    parts=line.split()
    if (parts[2:]==['*','*','*','/bin/bash',main,'--daily']
            and re.fullmatch(r'[0-5]?[0-9]',parts[0])
            and re.fullmatch(r'(?:[01]?[0-9]|2[0-3])',parts[1])):
        return 'fixed'
    if (len(parts)>7 and re.fullmatch(clock,parts[7])
            and re.fullmatch(r'[0-5]?[0-9](?:,[0-5]?[0-9])*',parts[0])
            and line==guarded(parts[7],parts[0])):
        return parts[7]
    return None

if action in ('line','time'):
    lines=os.fdopen(3,'rb').read().splitlines()
    jobs=[(i,os.fsdecode(row)) for i,row in enumerate(lines)
          if not row.lstrip().startswith(b'#') and os.fsencode(main) in row and b'--daily' in row]
    if not jobs: sys.exit(1)
    if len(jobs)!=1: sys.exit(2)
    i,line=jobs[0]
    at=parse_job(line)
    if not at: sys.exit(2)
    if action=='line':
        print(line)
    elif at!='fixed':
        print(at)
    else:
        # 编辑旧表时保留原定北京时间。只有本时区确实能生成这行任务才信任注释。
        match=re.match(re.escape(heading)+f'({clock})（北京时间）',os.fsdecode(lines[i-2])) if i>=2 else None
        if match and any(line==fixed(match[1],off) for off in offsets(legacy=True)):
            print(match[1])
        else:
            minute,hour=map(int,line.split()[:2])
            hour,minute=divmod((hour*60+minute+480-time.localtime().tm_gmtoff//60)%1440,60)
            print(f'{hour:02d}:{minute:02d}')
    sys.exit(0)

if action=='render':
    at,prior=args
    zones=offsets()
    minutes=sorted({(int(at[-2:])+off)%60 for off in zones})
    current=guarded(at,','.join(map(str,minutes)))
    # 偏移窗口收窄时保留仍能覆盖当前分钟的旧表。只额外兼容半小时夏令时
    # 生成的规范双分钟行，拒绝其他多余分钟、重复或乱序，命令仍需逐字一致。
    valid_guards={current}
    if len(minutes)==1:
        first=minutes[0]%30
        valid_guards.add(guarded(at,f'{first},{first+30}'))
    if prior and (prior in valid_guards or any(prior==fixed(at,offset) for offset in offsets(legacy=True))):
        print(prior)
    elif len(zones)==1:
        print(fixed(at,zones[0]))
    else:
        print(current)
    sys.exit(0)

if action=='next':
    at,prior,stamp=args
    now=int(stamp)//60
    if prior:
        minute,hour=prior.split()[:2]
    else:
        # /etc/cron.d 的标准旧表只传入服务器本地 HH:MM。
        hour,minute=at.split(':')
    if hour=='*':
        # 北京时间固定 UTC+8，当前分钟已触发，只预报严格晚于当前时刻的下一次。
        h,m=map(int,at.split(':'))
        first=now+1
        print((first+(h*60+m-480-first)%1440)*60)
    else:
        print(next_fixed(int(hour),int(minute),now))
    sys.exit(0)

src, old, acme, logfile = args
seen=set()
custom_tz=False
def reject():
    sys.exit("发现自定义或重复的定时任务，保留原状，请核对 crontab -l")
def task(line):
    if not line or line.startswith('#'):
        return None
    text=line.replace('"','').replace("'","")
    if (('config_xray.sh' in text and re.search(r'--(?:maintenance|update-core|update-geo|update-os)\b',text))
            or ('AdGuardHome' in text and '--update' in text)):
        reject()
    if not (old in text or (acme in text and '--cron' in text)
            or (main in text and re.search(r'--(?:os-scheduled|acme-scheduled|daily|scheduled)\b',text))):
        return None
    fields=line.split(None,5)
    if len(fields)!=6 or fields[2:5]!=['*']*3 or not re.fullmatch(r'[0-5]?[0-9]',fields[0]):
        reject()
    hours=fields[1].split(',')
    if not all(re.fullmatch(r'(?:[01]?[0-9]|2[0-3])',h) for h in hours) or len(set(map(int,hours)))!=len(hours):
        reject()
    try:
        args=shlex.split(fields[5])
    except ValueError:
        reject()
    if len(hours)==1 and args in (['/bin/bash',old], ['/bin/bash',main,'--os-scheduled']):
        return 'os'
    if args==['/bin/bash',main,'--acme-scheduled']:
        return 'acme'
    home=os.path.dirname(acme)
    if args[:4]==[acme,'--cron','--home',home]:
        rest=args[4:]
        if rest[:2]==['--config-home',home]:
            rest=rest[2:]
        if rest in ([],['>','/dev/null'],['>','/dev/null','2>&1'],['>>',logfile,'2>&1']):
            return 'acme'
    reject()
# 只忽略不会改变执行环境的前置行。保留独立任务和注释的位置，避免改时间时重排整张表。
leading=[]
environment=False
with open(src,'rb') as tab, open(src+'.managed','wb') as managed, open(src+'.leading','wb') as prefix:
    for raw in tab:
        line=os.fsdecode(raw).strip()
        if line.startswith(heading):
            desc=next(tab,b'')
            job=next(tab,b'')
            if ('daily' in seen or custom_tz or not os.fsdecode(desc).startswith('# 更新项目  ')
                    or not parse_job(os.fsdecode(job).rstrip('\n'))):
                reject()
            seen.add('daily')
            managed.write(raw+desc+job)
            if environment:
                sys.stdout.buffer.writelines(leading)
            else:
                prefix.writelines(leading)
            leading.clear()
            continue
        if re.match(r'[A-Za-z_][A-Za-z_0-9]*\s*=',line):
            environment=True
        if re.match(r'CRON_TZ\s*=',line):
            custom_tz=True
        key=task(line)
        if not key:
            if 'daily' in seen: sys.stdout.buffer.write(raw)
            else: leading.append(raw)
        elif key in seen or custom_tz:
            reject()
        else:
            seen.add(key)
    sys.stdout.buffer.writelines(leading)
# 提示接管影响时只需要任务类别，不能把 root 任务原文带到界面。
if seen - {'daily'}:
    with open(src+'.independent', 'w') as info:
        print(*sorted(seen - {'daily'}), file=info)
