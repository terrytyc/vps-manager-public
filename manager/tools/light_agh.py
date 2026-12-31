"""Limit an optional AdGuard Home instance to local unencrypted DNS and HTTP."""
from functools import cache
import ipaddress
import json
import os
import re
import subprocess
import sys
from urllib.parse import urlsplit

LIGHT_HOSTS = {'127.0.0.1', 'localhost'}
DEFAULT_PORTS = {'plain': 53, 'https': 443, 'tls': 853, 'quic': 853}


def numeric_host(value):
    address = ipaddress.ip_address(value)
    if address.version == 6 and address.ipv4_mapped:
        return address.ipv4_mapped
    return address


def upstreams(servers):
    """Use the same Xray endpoint for listener removal and fallback checks."""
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
        scheme = target.scheme.removesuffix('+local')
        if scheme in ('', 'tcp', 'udp'):
            scheme = 'plain'
        elif scheme == 'h3':
            scheme = 'https'
        name = (target.hostname or '').lower().rstrip('.')
        try:
            name = str(numeric_host(name))
        except ValueError:
            pass  # Never resolve an unknown hostname.
        port = target.port or int(server.get('port') or DEFAULT_PORTS.get(scheme, 0))
        general = not server.get('domains') and server.get('skipFallback') is not True
        yield scheme, name, port, general, server.get('domains') or []


def dns_impact(draft, port, mode):
    hosts = LIGHT_HOSTS if mode == 'light' else LIGHT_HOSTS | {'::1'}
    local_general = other_general = local_rule = False
    for scheme, name, number, general, _ in upstreams(draft['servers']):
        local = scheme == 'plain' and name in hosts and number == port
        if general:
            if local:
                local_general = True
            else:
                other_general = True
        elif local:
            local_rule = True
    if local_general and not other_general:
        return 'only'
    if local_rule and (draft.get('disableFallbackIfMatch') is True or draft.get('disableFallback') is True):
        return 'rule'
    return 'shared' if local_general or local_rule else 'none'


def probe_groups(settings, inspect):
    """Prefer a concrete local rule. Never send expressions or DNS URLs as names."""
    target = settings['DOMAIN'].lower()
    name_pattern = re.compile(r'(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}')
    if settings.get('MODE') != 'light' or len(target) > 253 or not name_pattern.fullmatch(target):
        raise ValueError
    draft = settings.get('dns', {'servers': []})
    kind = dns_impact(draft, 53335, 'light')
    fallback = list(dict.fromkeys([target, 'example.com']))
    # Fallback controls installation dependencies, not which local rules to inspect.
    rules = [rule for scheme, host, port, _, domains in upstreams(draft['servers'])
             if scheme == 'plain' and host in LIGHT_HOSTS and port == 53335 for rule in domains]
    if not rules or (not inspect and kind != 'rule'):
        yield [kind, *fallback]
        return
    # A working split rule does not prove that the sole general resolver works.
    if kind == 'only':
        yield [kind, *fallback]
    exact, suffixes = [], []
    for rule in rules:
        rule = rule.lower().removesuffix('.')
        if rule.startswith('full:'):
            name = rule[5:]
            if len(name) <= 253 and name_pattern.fullmatch(name):
                exact.append(name)
        else:
            name = rule.removeprefix('domain:')
            if target == name or target.endswith('.' + name):
                exact.append(target)
            elif len(name) <= 253 and name_pattern.fullmatch(name):
                suffixes.append(name)
    if exact:
        # A concrete target must not be displaced by the first two rules.
        names = list(dict.fromkeys(exact))
        names.sort(key=lambda name: name != target)
        yield ['explicit', *names[:2]]
    else:
        # A suffix can have working subdomains and no A record of its own.
        yield ['rule', *(list(dict.fromkeys(suffixes))[:2] or fallback)]


# A new machine can preview DNS rules before python3-yaml is available.
if sys.argv[2] in ('impact', 'probe'):
    try:
        if sys.argv[2] == 'probe':
            with open(sys.argv[1], encoding='utf-8') as stream:
                for group in probe_groups(json.load(stream), sys.argv[3:] in (['patrol'], ['check'])):
                    print(*group, sep='\t')
        else:
            with os.fdopen(3) as stream:
                print(dns_impact(json.load(stream), int(sys.argv[1]), sys.argv[3]))
    except (OSError, ValueError, KeyError, TypeError, AttributeError, OverflowError):
        sys.exit(1)
    sys.exit()

if len(sys.argv) == 4 and sys.argv[3]:
    sys.path.append(sys.argv[3])
import yaml


class LocalDumper(yaml.SafeDumper):
    # Preserve AdGuard Home's nested list indentation for the read-only status parser.
    def increase_indent(self, flow=False, indentless=False):
        return super().increase_indent(flow, False)


@cache
def local_addresses():
    """Only a numeric destination on a wildcard listener needs an interface lookup."""
    try:
        rows = json.loads(subprocess.check_output(['ip', '-j', 'address', 'show'],
                                                  stderr=subprocess.DEVNULL, timeout=3))
        addresses = {numeric_host(a['local']) for row in rows for a in row.get('addr_info', [])}
        if addresses:
            return addresses
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, AttributeError):
        pass
    sys.exit('无法核对本机网卡地址，请检查 iproute2 和 DNS 设置后再切换。')


def bound_locally(name, binds):
    if name == 'localhost':
        return any(b.is_loopback or b.is_unspecified for b in binds)
    try:
        upstream_ip = numeric_host(name)
    except ValueError:
        return False
    if upstream_ip in binds:
        return True
    wildcard = any(b.is_unspecified and b.version == upstream_ip.version for b in binds)
    return wildcard and (upstream_ip.is_loopback or upstream_ip in local_addresses())


def check_dns_change(config, servers, previous_domain):
    """Compare active Xray upstreams to the listeners that the conversion removes."""
    dns, tls = config['dns'], config['tls']
    listeners = {}
    try:
        binds = {numeric_host(host) for host in dns['bind_hosts']}
        if dns.get('serve_plain_dns', True):
            listeners['plain'] = int(dns['port']), binds
        if tls.get('enabled'):
            if tls.get('port_https'):
                web = urlsplit('//' + config['http']['address'])
                listeners['https'] = int(tls['port_https']), {numeric_host(web.hostname)}
            for scheme, field in [('tls', 'port_dns_over_tls'), ('quic', 'port_dns_over_quic')]:
                if tls.get(field):
                    listeners[scheme] = int(tls[field]), binds
        if any(not hosts or not 1 <= port <= 65535 for port, hosts in listeners.values()):
            raise ValueError
    except (KeyError, TypeError, ValueError):
        sys.exit('无法确认 AdGuard Home 原 DNS 监听地址和端口，请核对后再切换。')
    known_names = {name.lower().rstrip('.') for name in (tls.get('server_name'), previous_domain) if name}
    for scheme, name, port, _, _ in upstreams(servers):
        if scheme not in listeners or port != listeners[scheme][0]:
            continue
        if scheme == 'plain' and port == 53335 and name in LIGHT_HOSTS:
            continue
        # No DNS lookup here. An unrelated name using the same port is not evidence of a dependency.
        if name in known_names or bound_locally(name, listeners[scheme][1]):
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
            with os.fdopen(4) as stream:
                check_dns_change(config, json.loads(draft)['servers'], stream.read().strip())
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
except (OSError, yaml.YAMLError, ValueError, KeyError, TypeError, AttributeError, OverflowError):
    sys.exit('轻量模式需要本机 AdGuard Home，面板 127.0.0.1:3000，DNS 127.0.0.1:53335，关闭 TLS。')
