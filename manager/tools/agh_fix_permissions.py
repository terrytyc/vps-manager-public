import os, stat, sys, pwd, grp
user, group, *roots = sys.argv[1:]
uid, gid = pwd.getpwnam(user).pw_uid, grp.getgrnam(group).gr_gid
def fail(*_):
    raise SystemExit("AdGuard Home 配置或数据目录含异常路径、链接或权限。")
for commit in (False, True):
    for base in roots:
        if os.path.realpath(base) != base or not os.path.isdir(base) or base == '/': fail()
        dev = os.stat(base).st_dev
        for _, dirs, files, parent in os.fwalk(base, topdown=False, onerror=fail):
            for name in dirs + files:
                st = os.stat(name, dir_fd=parent, follow_symlinks=False)
                if st.st_dev != dev: fail()
                if stat.S_ISDIR(st.st_mode): continue
                if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1: fail()
                if commit:
                    fd = os.open(name, os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK, dir_fd=parent)
                    try:
                        if not os.path.samestat(os.fstat(fd), st): fail()
                        os.fchown(fd, uid, gid)
                        os.fchmod(fd, 0o600)
                    finally:
                        os.close(fd)
            if commit:
                os.fchown(parent, uid, gid)
                os.fchmod(parent, 0o700)
