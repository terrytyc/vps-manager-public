"""Validate one public release and replace the installed manager under its lock."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time


def public_bytes(data):
    # Match the three release defaults in publishing/sync.py. Only compare in
    # memory. Never insert local defaults into a downloaded or published file.
    data = re.sub(rb'(?m)^(    local p path used=.* 18083) [0-9]{1,5} 53335 ', rb'\1 53335 ', data)
    data = re.sub(rb'(?m)^        addr=\$\{addr:-(?:\d{1,3}\.){3}\d{1,3}\}$',
                  b'        addr=' + b'$' + b'{addr:-8.8.8.8}', data)
    return re.sub(rb'(?m)(^  fallback_dns:\n    - 9\.9\.9\.10\n    - 149\.112\.112\.10\n)'
                  rb'    - (?:\d{1,3}\.){3}\d{1,3}$', rb'\g<1>    - 1.1.1.1', data)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def read_file(path, limit=8388608):
    st = path.lstat()
    require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.geteuid()
            and 0 < st.st_size <= limit, '更新文件路径、属主或大小异常。')
    return path.read_bytes()


def version(data):
    match = re.search(rb'(?m)^SCRIPT_VERSION=(v[0-9]+-[0-9a-f]{12})$', data)
    require(match and data.startswith(b'#!/usr/bin/env bash\n# VPS Manager '), '无法识别管理脚本版本。')
    return match[1].decode('ascii')


def candidate(path, expected):
    data = read_file(path)
    require(sha(data) == expected, '公开版 SHA-256 校验失败，请稍后重试。')
    version(data)
    require(b'\0' not in data and data.endswith(b'\nmain "$@"\n') and
            subprocess.run(['/bin/bash', '-n'], input=data, capture_output=True).returncode == 0,
            '公开版内容或语法校验失败。')
    return data


def guard_enabled(policy, unit):
    if not os.path.lexists(policy):
        require(not os.path.lexists(unit), '防护单元存在但缺少策略，请先核对安全防护。')
        return False
    obj = json.loads(read_file(policy))
    require(isinstance(obj, dict) and isinstance(obj.get('installed'), bool), '安全防护状态异常。')
    return obj['installed']


def sync_guard(target):
    for op in ('sync', 'check'):
        try:
            result = subprocess.run(['/bin/bash', str(target), '--guard', op], stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=180)
        except (OSError, subprocess.TimeoutExpired):
            return False
        if result.returncode:
            return False
    return True


def save(directory, prefix, data, suffix=''):
    fd, name = tempfile.mkstemp(dir=directory, prefix=prefix, suffix=suffix)
    path = Path(name)
    try:
        with os.fdopen(fd, 'wb') as stream:
            os.fchmod(fd, 0o700)
            stream.write(data)
            stream.flush()
            os.fsync(fd)
        require(read_file(path) == data, '写入脚本后校验失败。')
        return path
    except BaseException:
        path.unlink(missing_ok=True)
        raise


def commit(target, backup, policy, unit, original, new):
    enabled = guard_enabled(policy, unit)
    backup.mkdir(mode=0o700, exist_ok=True)
    st = backup.lstat()
    require(stat.S_ISDIR(st.st_mode) and st.st_uid == os.geteuid() and not st.st_mode & 0o022,
            '脚本备份目录异常，未更新。')
    staged = save(target.parent, '.manager-new-', new)
    try:
        prefix = time.strftime('config_xray.sh.%Y%m%d-%H%M%S.', time.gmtime())
        saved = save(backup, prefix, original, '.bak')
        print('  旧版备份  ' + str(saved), flush=True)
        require(read_file(target) == original, '正式脚本已变化，未替换。')
        os.replace(staged, target)
        if enabled and not sync_guard(target):
            restore = save(target.parent, '.manager-restore-', original)
            try:
                os.replace(restore, target)
            finally:
                restore.unlink(missing_ok=True)
            require(sync_guard(target), '已恢复旧脚本，但防护复查失败，请立即核对安全防护。')
            raise SystemExit('新版防护同步或检查失败，已恢复旧脚本及防护。')
    finally:
        staged.unlink(missing_ok=True)


def main(args):
    op, filename, work, *extra = args
    target = Path(filename)
    require(target.resolve(strict=True) == target, '请直接使用正式管理脚本。')
    original = read_file(target)
    checksum = read_file(Path(work) / 'release.sha256', 128)
    match = re.fullmatch(rb'([0-9a-f]{64})  config_xray\.sh\n?', checksum)
    require(match, '公开版 SHA-256 文件格式错误。')
    expected = match[1].decode()
    if op == 'compare':
        require(version(original) == extra[0], '脚本已变化，请退出并重新打开。')
        same = expected in (sha(original), sha(public_bytes(original)))
        print('same' if same else 'different', sha(original), expected)
        return
    new = candidate(Path(work) / 'release.sh', expected)
    if op == 'verify':
        print(version(new))
        return
    backup, policy, unit, before, confirmed = extra
    require(op == 'commit' and sha(original) == before and expected == confirmed,
            '确认期间脚本或版本发生变化，未更新。')
    commit(target, Path(backup), Path(policy), Path(unit), original, new)


if __name__ == '__main__':
    try:
        main(sys.argv[1:])
    except (ValueError, OSError):
        sys.exit('脚本更新失败，请检查文件、权限、磁盘空间和防护状态。')
