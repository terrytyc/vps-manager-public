import os,pwd,stat,sys
path,mode,user=sys.argv[1:]
if mode not in ('create','check','guard'): sys.exit(1)
try:
    who=pwd.getpwnam(user)
    with open('/proc/self/mountinfo','rb') as f:
        base=os.fsencode(path)
        for line in f:
            dst=line.split()[4]
            if dst==base or dst.startswith(base+b'/'): sys.exit(1)
    fd=os.open(path,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
    entries=os.listdir(fd)
    if set(entries)-{'bark.db'} or (not entries and mode=='check'): sys.exit(1)
    files=[(fd,0o700)]
    if entries:
        db=os.open('bark.db',os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=fd)
        s=os.fstat(db)
        if not stat.S_ISREG(s.st_mode) or s.st_nlink!=1: sys.exit(1)
        files.append((db,0o600))
    for item,perm in files:
        meta=os.fstat(item)
        if meta.st_uid!=who.pw_uid or meta.st_gid!=who.pw_gid or meta.st_mode & 0o7022: sys.exit(1)
    for item,perm in files:
        if stat.S_IMODE(os.fstat(item).st_mode)!=perm:
            if mode!='create': sys.exit(1)
            os.fchmod(item,perm)
except (OSError,KeyError):
    sys.exit(1)
