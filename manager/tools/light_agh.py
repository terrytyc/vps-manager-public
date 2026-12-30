"""Limit an optional AdGuard Home instance to local unencrypted DNS and HTTP."""
import ipaddress
import json
import os
import sys
from urllib.parse import urlsplit
if len(sys.argv) == 4 and sys.argv[3]:
    sys.path.append(sys.argv[3])
import yaml


class LocalDumper(yaml.SafeDumper):
    # Preserve AdGuard Home's nested list indentation for the read-only status parser.
    def increase_indent(self, flow=False, indentless=False):
        return super().increase_indent(flow, False)


def check_dns_change(dns, servers):
    """Check active plain DNS references against the original listener snapshot."""
    if not dns.get('serve_plain_dns', True):
        return
    try:
        port = int(dns['port'])
        binds = {ipaddress.ip_address(host) for host in dns['bind_hosts']}
        if not binds or not 1 <= port <= 65535:
            raise ValueError
    except (KeyError, TypeError, ValueError):
        sys.exit('无法确认 AdGuard Home 原 DNS 监听地址和端口，请核对后再切换。')
    for item in servers:
        server = {'address': item} if isinstance(item, str) else item
        if server.get('enabled') is False:
            continue
        address = server['address']
        if '://' not in address:
            if address.count(':') > 1 and not address.startswith('['):
                address = '[' + address + ']'
            address = '//' + address
        target = urlsplit(address)
        if target.scheme not in ('', 'tcp', 'udp', 'tcp+local', 'udp+local'):
            continue
        if (target.port or int(server.get('port') or 53)) != port:
            continue
        if target.hostname == 'localhost':
            bound = any(b.is_loopback or b.is_unspecified for b in binds)
        else:
            try:
                upstream_ip = ipaddress.ip_address(target.hostname)
            except ValueError:
                continue
            bound = upstream_ip in binds or (upstream_ip.is_loopback and any(
                b.is_unspecified and b.version == upstream_ip.version for b in binds))
        if port == 53335 and target.hostname in ('127.0.0.1', 'localhost'):
            continue
        if bound:
            sys.exit(f'Xray DNS 仍指向 AdGuard Home 的原监听（端口 {port}），未切换。'
                     '请先在 2 → 3 → 5 改用可用的备用 DNS，切换后可改为 tcp+local://127.0.0.1:53335。')


try:
    path, action = sys.argv[1:3]
    if os.path.islink(path) or not os.path.isfile(path):
        raise ValueError
    with open(path, encoding='utf-8') as f:
        config = yaml.safe_load(f)
    http, dns, tls = config['http'], config['dns'], config['tls']
    if action == 'convert':
        with os.fdopen(3) as stream:
            draft = stream.read().strip()
        if draft:
            check_dns_change(dns, json.loads(draft)['servers'])
        http['address'] = '127.0.0.1:3000'
        dns.update(bind_hosts=['127.0.0.1'], port=53335, serve_plain_dns=True)
        tls.update(enabled=False, server_name='', force_https=False,
                   port_https=0, port_dns_over_tls=0, port_dns_over_quic=0, port_dnscrypt=0,
                   certificate_chain='', private_key='', certificate_path='', private_key_path='')
        yaml.dump(config, sys.stdout, Dumper=LocalDumper, allow_unicode=True, sort_keys=False)
    elif not (action == 'check' and http['address'] == '127.0.0.1:3000'
              and dns['bind_hosts'] == ['127.0.0.1'] and dns['port'] == 53335
              and dns.get('serve_plain_dns', True) is True
              and tls['enabled'] is False and not any(tls.get(k) for k in
                  ('force_https','certificate_path','private_key_path','certificate_chain','private_key'))):
        raise ValueError
except (OSError, yaml.YAMLError, ValueError, KeyError, TypeError, AttributeError):
    sys.exit('轻量模式需要本机 AdGuard Home，面板 127.0.0.1:3000，DNS 127.0.0.1:53335，关闭 TLS。')
