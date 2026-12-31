# The initial check must work before installing jq or PyYAML.
import ipaddress
import json
import os
import re
import sys

from tools.agh_dns_address import dns_addr, dns_self_reference

AGH_KEYS = ('upstream_dns', 'bootstrap_dns', 'fallback_dns')


def check(ok):
    if not ok:
        raise ValueError


def token(value):
    return isinstance(value, str) and 0 < len(value) <= 4096 and value.isprintable() and ' ' not in value


def check_adguard(values, mode):
    check(isinstance(values, dict) and values.keys() <= set(AGH_KEYS))
    dns = {'port': 53335}
    with os.fdopen(4, encoding='utf-8') as stream:
        site_name = stream.read().rstrip('\n')
    tls = {'enabled': mode == 'full', 'server_name': site_name if mode == 'full' else '', 'port_https': 1029}
    for key, items in values.items():
        check(isinstance(items, list) and (items or key == 'fallback_dns'))
        for item in items:
            check(dns_addr(item, key == 'bootstrap_dns'))
            if dns_self_reference(item, dns, tls):
                sys.exit('adguard_dns 不能指向 AdGuard Home 自身，请核对站点域名和 DNS 地址。')
        check(len(items) == len(set(items)))


def render_adguard(values):
    # Only replace these three lists in the known fresh-install template. Use quoted
    # scalars so colons, brackets, and URL parameters are never interpreted as YAML.
    template = sys.stdin.read()
    for key, items in values.items():
        field = '  ' + key + ':'
        body = '\n' + ''.join('    - ' + json.dumps(item) + '\n' for item in items) if items else ' []\n'
        template, count = re.subn('^' + field + r'\n(?:    - [^\n]+\n)+',
                                  lambda _: field + body, template, flags=re.MULTILINE)
        check(count == 1)
    sys.stdout.write(template)


def check_xray(data):
    # Validate the editor's saved format, including disabled servers, before render_dns
    # removes editor metadata or adds skipFallback for domain-specific rules.
    flags = {'disableCache', 'disableFallback', 'disableFallbackIfMatch', 'useSystemHosts'}
    common = {'clientIp', 'queryStrategy', 'tag'}
    server_flags = {'enabled', 'skipFallback', 'disableCache', 'finalQuery'}
    lists = {'domains', 'expectIPs', 'unexpectedIPs'}
    check(isinstance(data, dict) and isinstance(data['servers'], list))
    check(data.keys() <= flags | common | {'servers', 'hosts'})
    hosts = data.get('hosts', {})
    check(isinstance(hosts, dict))
    for name, target in hosts.items():
        check(token(name) and (token(target) or isinstance(target, list) and target and all(map(token, target))))

    def options(item, switches):
        check(all(type(item[key]) is bool for key in switches & item.keys()))
        if 'queryStrategy' in item:
            check(item['queryStrategy'] in ('UseIP', 'UseIPv4', 'UseIPv6'))
        if 'clientIp' in item:
            check(token(item['clientIp']))
            ipaddress.ip_address(item['clientIp'])
        if 'tag' in item:
            check(token(item['tag']))

    options(data, flags)
    general = False
    for item in data['servers']:
        if isinstance(item, str):
            item = {'address': item}
        check(isinstance(item, dict) and item.keys() <= server_flags | common | lists | {'address', 'port', 'timeoutMs'})
        check(dns_addr(item['address'], xray=True))
        options(item, server_flags)
        if 'port' in item:
            check(type(item['port']) is int and 1 <= item['port'] <= 65535)
        if 'timeoutMs' in item:
            check(type(item['timeoutMs']) is int and 0 <= item['timeoutMs'] <= 2147483647)
        for key in lists & item.keys():
            check(isinstance(item[key], list) and all(map(token, item[key])))
        if item.get('enabled', True) and not item.get('domains') and not item.get('skipFallback'):
            general = True
    check(general)


def main(action, mode='full'):
    if action == 'xray':
        data = json.load(sys.stdin)
        check_xray(data)
    elif action in ('check', 'render'):
        with os.fdopen(3, encoding='utf-8') as stream:
            values = json.load(stream)
        check_adguard(values, mode)
        if action == 'render':
            render_adguard(values)
        return
    else:
        import yaml
        check(action == 'agh')
        config = yaml.safe_load(sys.stdin)
        users = config['users']
        check(isinstance(users, list) and len(users) == 1 and users[0]['name'] == 'root')
        digest = users[0]['password']
        check(re.fullmatch(r'\$2[aby]\$12\$[./A-Za-z0-9]{53}', digest))
        dns = config['dns']
        check(not dns.get('upstream_dns_file'))
        servers = {key: dns[key] for key in AGH_KEYS}
        check_adguard(servers, mode)
        data = {'agh_password_hash': digest, 'adguard_dns': servers}
    print(json.dumps(data, separators=(',', ':')))


try:
    main(*sys.argv[1:])
except Exception:
    # A parser exception can contain a password or a URL. Do not print the input.
    if sys.argv[1] == 'xray':
        sys.exit('xray_dns 无效。请核对 DNS 地址、分流字段，并保留至少一个启用的通用 DNS。')
    if sys.argv[1] == 'agh':
        sys.exit('请检查 AdGuard Home 单个 root 账号、密码摘要及 DNS 设置。暂不支持外部上游文件。')
    sys.exit('adguard_dns 无效。请核对上游、引导和备用 DNS。暂不支持外部上游文件。')
