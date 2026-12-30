"""Limit an optional AdGuard Home instance to local unencrypted DNS and HTTP."""
import os
import sys
if len(sys.argv) == 4 and sys.argv[3]:
    sys.path.append(sys.argv[3])
import yaml


class LocalDumper(yaml.SafeDumper):
    # Preserve AdGuard Home's nested list indentation for the read-only status parser.
    def increase_indent(self, flow=False, indentless=False):
        return super().increase_indent(flow, False)


try:
    path, action = sys.argv[1:3]
    if os.path.islink(path) or not os.path.isfile(path):
        raise ValueError
    with open(path, encoding='utf-8') as f:
        config = yaml.safe_load(f)
    http, dns, tls = config['http'], config['dns'], config['tls']
    if action == 'convert':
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
