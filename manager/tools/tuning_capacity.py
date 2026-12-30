import os, pathlib, sys
root = pathlib.Path(sys.argv[1])
def text(path):
    try:
        return path.read_text().strip()
    except OSError:
        return ''
total = next((int(s.split()[1]) * 1024 for s in text(root/'proc/meminfo').splitlines()
              if s.startswith('MemTotal:')), 0)
if not total:
    sys.exit(1)
cpus = len(os.sched_getaffinity(0))
base = root/'sys/fs/cgroup'
groups = {base, base/'memory', base/'cpu', base/'cpu,cpuacct'}
for row in text(root/'proc/self/cgroup').splitlines():
    parts = row.split(':', 2)
    if len(parts) != 3 or '..' in parts[2].split('/'):
        continue
    _, controllers, path = parts
    subs = controllers.split(',') + [controllers] if controllers else ['']
    for sub in subs:
        if sub and not set(sub.split(',')) & {'memory', 'cpu'}:
            continue
        anchor = base/sub
        group = anchor/path.lstrip('/')
        groups.add(anchor)
        while group != anchor:
            groups.add(group)
            group = group.parent
for group in groups:
    for key in ('memory.max', 'memory.limit_in_bytes'):
        val = text(group/key)
        if val.isdecimal() and int(val) > 0:
            total = min(total, int(val))
    pair = text(group/'cpu.max').split() or [text(group/'cpu.cfs_quota_us'), text(group/'cpu.cfs_period_us')]
    if len(pair) == 2 and all(x.isdecimal() and int(x) > 0 for x in pair):
        cpus = min(cpus, max(1, int(pair[0]) // int(pair[1])))
print(total // 1048576, cpus)
