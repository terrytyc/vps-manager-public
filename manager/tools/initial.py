"""Read a private install profile as data. Never echo untrusted input on errors."""
import json
import os
import re
import stat
import sys

FIELDS = ('domain', 'id', 'short_id', 'private_key', 'vision_port', 'reality_port',
          'tls_port', 'reality_path', 'tls_path', 'domain_strategy', 'agh_password_hash', 'bark_token',
          'mode', 'server_ip', 'reality_target', 'adguard_home', 'bark_enabled')
SECTIONS = ('adguard_dns', 'xray_dns', 'security', 'maintenance', 'tuning')
PORT_HISTORY = ('last_vision_port', 'last_reality_port', 'last_tls_port')
MAX_BYTES = 256 * 1024


def unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError
    return obj


def read(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, encoding='utf-8') as handle:
        st = os.fstat(fd)
        if not (stat.S_ISREG(st.st_mode) and st.st_uid == os.geteuid() and st.st_nlink == 1
                and stat.S_IMODE(st.st_mode) in (0o400, 0o600) and 0 < st.st_size <= MAX_BYTES):
            raise ValueError
        text = handle.read(MAX_BYTES + 1)
        if len(text) > MAX_BYTES:
            raise ValueError
        data = json.loads(text, object_pairs_hook=unique)
    if not isinstance(data, dict) or data.keys() - set(FIELDS + SECTIONS + PORT_HISTORY) - {
            'reality_targets', 'tls_was_disabled'}:
        raise ValueError
    for key, value in data.items():
        if key == 'reality_targets':
            if not isinstance(value, list) or len(value) > 16:
                raise ValueError
            for host in value:
                if not (isinstance(host, str) and 1 <= len(host) <= 253 and
                        re.fullmatch(r'(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}', host)):
                    raise ValueError
        elif key in SECTIONS:
            if not isinstance(value, dict):
                raise ValueError
        elif key in ('adguard_home', 'bark_enabled', 'tls_was_disabled'):
            if type(value) is not bool:
                raise ValueError
        elif key.endswith('_port'):
            minimum = 1 if key in PORT_HISTORY else 0
            if type(value) is not int or not minimum <= value <= 65535:
                raise ValueError
        elif not isinstance(value, str) or len(value) > 1024 or not value.isprintable():
            raise ValueError
    if data.get('mode', 'full') == 'light':
        if (data.get('domain') or data.get('tls_port') or data.get('bark_token') or 'bark_enabled' in data or
                not (data.get('reality_target') or data.get('reality_targets'))):
            raise ValueError
    elif (data.get('mode', 'full') != 'full' or not data.get('domain') or
          any(k in data for k in ('adguard_home', 'server_ip', 'reality_target'))):
        raise ValueError
    if data.get('bark_enabled') and not data.get('bark_token'):
        raise ValueError
    if data.get('tls_was_disabled') and (data.get('mode') != 'light' or 'last_tls_port' not in data):
        raise ValueError
    for field, pattern in (
        ('bark_token', r'[A-Za-z0-9_-]{8,128}'),
        ('agh_password_hash', r'\$2[aby]\$12\$[./A-Za-z0-9]{53}'),
        ('short_id', r'(?:[0-9a-fA-F]{2}){1,8}'),
        ('private_key', r'[A-Za-z0-9_-]{43}'),
        ('reality_target', r'(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}'),
    ):
        if data.get(field) and not re.fullmatch(pattern, data[field]):
            raise ValueError
    return data


def section(data, key):
    if key not in data:
        return ''
    return json.dumps(data[key], ensure_ascii=True, allow_nan=False, separators=(',', ':'))


def main(action, path):
    try:
        data = read(path)
    except FileNotFoundError:
        if action == 'agh_install':
            data = {}
        elif action != 'load':
            return
        else:
            raise
    if action == 'targets':
        for name in dict.fromkeys([data.get('reality_target'), *data.get('reality_targets', [])]):
            if name:
                print(name)
    elif action == 'load':
        for field in FIELDS:
            if field == 'adguard_home':
                print(int(data.get(field, False)))
            elif field == 'bark_enabled':
                print(json.dumps(data.get(field, bool(data.get('bark_token')))))
            else:
                print(data.get(field, ''))
        for key in SECTIONS:
            print(section(data, key))
        for key in PORT_HISTORY:
            print(data.get(key, ''))
        print(int(data.get('tls_was_disabled', False)))
        print('end')
    elif action == 'agh_install':
        print(data.get('agh_password_hash', ''))
        print(section(data, 'adguard_dns'))
        print('end')
    elif action == 'agh':
        print(data.get('agh_password_hash', ''))
    elif action == 'bark':
        print(data.get('bark_token', ''))
    elif action == 'bark_notify':
        if data.get('bark_token'):
            print(data['bark_token'], json.dumps(data.get('bark_enabled', True)), sep='\t')
    else:
        raise ValueError


try:
    main(*sys.argv[1:])
except (ValueError, OSError, RecursionError):
    sys.exit('无法读取初装文件。请核对 JSON 字段、文件属主和 0400 或 0600 权限，不能使用链接。')
