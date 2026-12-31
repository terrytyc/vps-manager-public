"""Share DNS address and loop checks between the editor and fresh installation."""
import ipaddress
import re
from urllib.parse import urlsplit


def hostname(name):
    return isinstance(name,str) and len(name)<=253 and re.fullmatch(r'(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}',name)


def dns_addr(raw, bootstrap=False, *, xray=False):
    if not isinstance(raw, str) or not re.fullmatch(r"[!-~]{1,4096}", raw):
        return False
    if xray and raw == 'localhost':
        return True
    if raw.startswith('sdns://'):
        return not (bootstrap or xray) and bool(re.fullmatch('sdns://[A-Za-z0-9_=-]+', raw))
    try:
        ip = ipaddress.ip_address(raw)
    except ValueError:
        # Xray stores a bare IP's port separately. Only AdGuard accepts IP:port.
        if xray and '://' not in raw:
            return False
        try:
            url = urlsplit(raw if '://' in raw else '//' + raw)
            if not url.hostname or '@' in url.netloc or url.fragment or url.port == 0 or url.netloc.endswith(':'):
                return False
        except ValueError:
            return False
        scheme = url.scheme.removesuffix('+local') if xray else url.scheme
        if scheme not in (('',) if bootstrap else ('', 'udp', 'tcp', 'https', 'h3', 'tls', 'quic')):
            return False
        if scheme not in ('https', 'h3') and (url.path or url.query):
            return False
        # Normalize only for validation. Keep the original URL in the profile.
        name = url.hostname.removesuffix('.') if xray else url.hostname
        try:
            ip = ipaddress.ip_address(name)
        except ValueError:
            return bool(scheme and (hostname(name) or xray and name == 'localhost'))
    return not (ip.is_unspecified or ip.is_multicast)


def dns_self_reference(raw, dns, tls):
    if raw.startswith('sdns://'):
        return False
    if '://' not in raw and not raw.startswith('[') and raw.count(':') > 1:
        raw = '[' + raw + ']'
    url = urlsplit(raw if '://' in raw else '//' + raw)
    upstream_name = url.hostname
    local = upstream_name in ('localhost', str(tls.get('server_name', '')).lower(), *dns.get('bind_hosts', []))
    try:
        addr = ipaddress.ip_address(upstream_name)
        if addr.version == 6 and addr.ipv4_mapped:
            addr = addr.ipv4_mapped
        local = local or addr.is_loopback
    except ValueError:
        pass
    ports = {'https': ('port_https', 443), 'h3': ('port_https', 443),
             'tls': ('port_dns_over_tls', 853), 'quic': ('port_dns_over_quic', 853)}
    key, default = ports.get(url.scheme, ('', 53))
    own = tls.get(key) if key and tls.get('enabled') else dns.get('port')
    return local and (url.port or default) == own
