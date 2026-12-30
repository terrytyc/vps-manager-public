"""Small, disposable main-menu snapshot. Never used for management decisions."""
from contextlib import contextmanager
import fcntl
import json
import os
import re
import stat
import sys
import tempfile
import time

NAME = 'overview.json'
LIMIT = 8192
INVALID = (OSError, KeyError, TypeError, ValueError, RecursionError)
SERVICE = r'active|inactive|activating|deactivating|failed|reloading|refreshing|maintenance|unknown'
FIELDS = {
    'xray_state': SERVICE + '|removed',
    'nginx_state': SERVICE,
    'agh_state': SERVICE + '|paused',
    'bark_state': SERVICE + '|paused|absent|missing|unmanaged|unhealthy',
    'ufw_state': 'active|inactive|unknown',
    'acme_state': 'active|disabled|unknown|absent',
    'domain': r'[A-Za-z0-9.-]{1,253}|未部署|读取失败|配置不完整',
    'listeners': r'[0-9]+/[0-9]+ (?:已监听|待检查)|未部署|待核对|Xray 已卸载|Xray 卸载状态异常',
    'geo': r'v?[0-9]+(?:\.[0-9]+)*|无数据|待核对',
    'daily': r'(?:[01][0-9]|2[0-3]):[0-5][0-9]|未启用|待核对',
    'expiry': r'|invalid|error|0|[1-9][0-9]{0,11}',
    'backups': r'暂无|待核对|异常 [0-9]+ 个|[0-9]+ 个 · [0-9]+(?:\.[0-9]+)? (?:[KMGTPE]i)?B',
}
for component in ('xray', 'nginx', 'agh', 'bark', 'acme'):
    FIELDS[component + '_version'] = r'|v?[0-9][A-Za-z0-9.+_~-]*'
LIGHT_FIELDS = dict(FIELDS, mode='light', server_ip=r'[0-9A-Fa-f:.]{2,45}|待核对',
                    agh_state=FIELDS['agh_state'] + '|absent')


def check(ok):
    if not ok:
        raise ValueError('invalid overview')


def validate(values):
    check(isinstance(values, dict))
    fields = LIGHT_FIELDS if 'mode' in values else FIELDS
    check(values.keys() == fields.keys())
    for key, pattern in fields.items():
        value = values[key]
        check(isinstance(value, str) and len(value) <= (253 if key == 'domain' else 64))
        check(re.fullmatch(pattern, value))


def load(boot):
    fd = os.open(NAME, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, encoding='utf-8') as f:
        st = os.fstat(fd)
        check(stat.S_ISREG(st.st_mode) and st.st_uid == os.geteuid() and st.st_nlink == 1)
        check(stat.S_IMODE(st.st_mode) == 0o600 and st.st_size <= LIMIT)
        data = json.loads(f.read(LIMIT + 1))
    check(isinstance(data, dict) and data.get('schema') == 1)
    check(type(data.get('dirty', False)) is bool and isinstance(data.get('boot'), str))
    # Generation is a probe's monotonic start time, scoped to this boot.
    generation = data.get('generation', 0)
    check(type(generation) is int and generation >= 0)
    if data['boot'] != boot:
        generation = 0
    check(generation <= time.monotonic_ns())
    data['generation'] = generation
    # A write may invalidate a probe even before the first snapshot exists.
    if data.get('dirty') and 'values' not in data:
        return data
    check(type(data['updated']) is int and 0 < data['updated'] <= int(time.time()) + 60)
    validate(data['values'])
    return data


def previous(boot):
    try:
        return load(boot)
    except INVALID:
        return {}


def save(data):
    f = tempfile.NamedTemporaryFile(dir='.', prefix='.overview.', delete=False, mode='w', encoding='utf-8')
    try:
        with f:
            json.dump(data, f, ensure_ascii=False, separators=(',', ':'))
            f.write('\n')
        os.replace(f.name, NAME)
    finally:
        if os.path.exists(f.name):
            os.unlink(f.name)


@contextmanager
def snapshot_lock(directory, state_dir, action, policy):
    # An inherited FD 9 can be unlocked, shared or exclusive. Never convert it.
    lock = '/run/lock/xray-manager.lock'
    fd = None
    if action != 'invalidate' and state_dir == '/etc/xray/manager' and os.path.exists(lock):
        fd = os.open(lock, os.O_RDONLY | os.O_NOFOLLOW)
    deadline = time.monotonic() + (2 if policy == 'finish' else 1)
    held = False
    try:
        while True:
            try:
                if action != 'begin':
                    fcntl.flock(directory, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    held = True
                if fd is not None:
                    fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                manager_busy = held or action == 'begin'
                if held:
                    fcntl.flock(directory, fcntl.LOCK_UN)
                    held = False
                # Only action completion waits for another management task.
                if policy == 'urgent' or (manager_busy and policy != 'finish') or time.monotonic() >= deadline:
                    yield False
                    return
                time.sleep(0.04)
        yield True
    finally:
        if held:
            fcntl.flock(directory, fcntl.LOCK_UN)
        if fd is not None:
            os.close(fd)


def mark_missed_refresh(directory, boot, generation):
    # A prolonged management job can outlive a patrol. Mark only older
    # snapshots for another probe, without waiting on a busy writer.
    try:
        fcntl.flock(directory, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return
    try:
        if not os.path.lexists('uninstalled.json'):
            old = previous(boot)
            if generation > old.get('generation', 0):
                save(dict(old, schema=1, boot=boot, generation=generation, dirty=True))
    finally:
        fcntl.flock(directory, fcntl.LOCK_UN)


def main():
    action, path, started, state_dir, policy = sys.argv[1:]
    directory = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    st = os.fstat(directory)
    check(st.st_uid == os.geteuid() and stat.S_IMODE(st.st_mode) == 0o700)
    os.fchdir(directory)
    check(not os.path.lexists('uninstalled.json'))
    with open('/proc/sys/kernel/random/boot_id', encoding='ascii') as f:
        boot = f.read().strip()
    if action == 'load':
        data = load(boot)
        stale = data.get('dirty') or not data['generation'] or time.time() - data['updated'] >= 86400
        print(data['updated'], int(bool(stale)), data['generation'])
        for key in data['values']:
            print(key, data['values'][key], sep='=')
        print('end')
        return
    check(action in ('begin', 'store', 'invalidate'))
    generation = time.monotonic_ns()
    if action == 'store':
        with os.fdopen(3, 'rb') as f:
            parts = f.read(LIMIT + 1).decode().split('\0')
        values = dict(zip(parts[::2], parts[1::2]))
        check(len(parts) == len(values) * 2 + 1 and parts[-1] == '')
        validate(values)
        generation = int(started)
        check(0 < generation <= time.monotonic_ns())

    # Only serialize the short read/compare/replace section, never the probes.
    with snapshot_lock(directory, state_dir, action, policy) as acquired:
        if not acquired:
            if policy == 'finish':
                mark_missed_refresh(directory, boot, generation)
            sys.exit(75)
        check(not os.path.lexists('uninstalled.json'))
        if action == 'begin':
            print(time.monotonic_ns())
            return
        old = previous(boot)
        if action == 'invalidate':
            save(dict(old, schema=1, boot=boot, generation=time.monotonic_ns(), dirty=True))
            return
        if generation <= old.get('generation', 0):
            sys.exit(76)  # Superseded by a later change or a newer sample.
        save(dict(schema=1, updated=int(time.time()), boot=boot, generation=generation, values=values))


try:
    main()
except INVALID:
    sys.exit(1)
