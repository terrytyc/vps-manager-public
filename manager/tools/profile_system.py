"""Portable install settings only. Never replay arbitrary sysctl keys or cron text."""
import json
import os
import re
import stat
import sys


def schedule(data):
    names = ('os', 'agh', 'xray', 'geo', 'acme', 'bark')
    if not isinstance(data, dict) or data.keys() - {'time', 'items'}:
        raise ValueError
    at = data.get('time', '03:15')
    if not isinstance(at, str) or not re.fullmatch(r'(?:[01][0-9]|2[0-3]):[0-5][0-9]', at):
        raise ValueError
    if 'items' not in data:
        print(at, 'default')
        return
    items = data['items']
    if not isinstance(items, list) or any(item not in names for item in items) or len(set(items)) != len(items):
        raise ValueError
    print(at, *('true' if name in items else 'false' for name in names))


def tuning(data):
    if not isinstance(data, dict) or data.keys() - {'base', 'queue_depth', 'tcp_max_mib'}:
        raise ValueError
    base = data.get('base', 'queue_depth' in data)
    if type(base) is not bool or ('queue_depth' in data and not base):
        raise ValueError
    if 'queue_depth' in data:
        depth = data['queue_depth']
        if type(depth) is not int or depth not in (4096, 8192, 16384, 32768, 65536):
            raise ValueError
    if 'tcp_max_mib' in data:
        cap = data['tcp_max_mib']
        if type(cap) is not int or not 1 <= cap <= 2047:
            raise ValueError
    return data.get('queue_depth', 0), data.get('tcp_max_mib', 0), int(base)


def parameters(lines):
    values = {}
    for line in lines:
        if not line.strip() or line.lstrip().startswith('#'):
            continue
        name, sep, value = (s.strip() for s in line.partition('='))
        if not sep or not value or name in values:
            raise ValueError
        values[name] = value
    if not values:
        raise ValueError
    return values


def managed(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return {}
    with os.fdopen(fd, encoding='utf-8') as handle:
        st = os.fstat(fd)
        if not (stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.geteuid()
                and not st.st_mode & 0o022 and st.st_size <= 16384):
            raise ValueError
        return parameters(handle)


def export_tuning(directory, template):
    result = {}
    base = managed(os.path.join(directory, '99-xray.conf'))
    if base:
        depths = set()
        for name, value in base.items():
            if template.get(name) == 'DEPTH':
                depths.add(int(value))
            elif template.get(name) != value:
                raise ValueError
        if depths:
            result['queue_depth'], = depths
        else:
            # The host may already provide higher queues, or a backup may only supply BBR/fq.
            result['base'] = True
    buffers = managed(os.path.join(directory, '99-zz-xray-buffer.conf'))
    if buffers:
        if buffers.keys() != {'net.ipv4.tcp_rmem', 'net.ipv4.tcp_wmem'}:
            raise ValueError
        maxima = []
        for triple in buffers.values():
            low, default, high = map(int, triple.split())
            if not 0 <= low <= default <= high <= 2147483647:
                raise ValueError
            maxima.append(high)
        # Automatic tuning preserves a higher kernel limit on either side.
        limit, remainder = divmod(min(maxima), 1048576)
        if remainder:
            raise ValueError
        result['tcp_max_mib'] = limit
    tuning(result)
    print(json.dumps(result, separators=(',', ':')))


try:
    action = sys.argv[1]
    with os.fdopen(3, encoding='utf-8') as source:
        if action == 'maintenance':
            schedule(json.load(source))
        elif action == 'tuning':
            print(*tuning(json.load(source)))
        elif action == 'export':
            export_tuning(sys.argv[2], parameters(source))
        else:
            raise ValueError
except (ValueError, OSError, RecursionError):
    sys.exit({'maintenance': '请核对 maintenance 的北京时间和维护项目。',
              'tuning': '请核对 tuning 的队列和 TCP 缓冲上限。'}.get(action, '受管调优设置无法导出，请在 5 → 4 核对。'))
