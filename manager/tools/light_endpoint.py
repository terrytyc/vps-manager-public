"""Validate a single configured endpoint. No external IP discovery services."""
import ipaddress
import json
import re
import signal
import socket
import ssl
import subprocess
import sys


def address(value):
    if '%' in value:
        raise ValueError
    ip = ipaddress.ip_address(value)
    if ip.is_unspecified or ip.is_multicast or ip.is_loopback or ip.is_link_local or ip.is_reserved:
        raise ValueError
    return ip


def interfaces():
    try:
        rows = json.loads(subprocess.check_output(['ip', '-j', 'address', 'show', 'scope', 'global'],
                                                   stderr=subprocess.DEVNULL, timeout=3))
        return {ipaddress.ip_address(a['local']) for r in rows for a in r.get('addr_info', [])}
    except (OSError, KeyError, ValueError, subprocess.SubprocessError):
        return set()


def check(server, host):
    ip = address(server)
    if len(host) > 253 or not re.fullmatch(r'(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}', host):
        sys.exit('请输入完整目标主机名，不带协议、端口和路径。')
    local = interfaces() | {ip}
    answers = socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM)
    if not answers or any(not address(a[4][0]).is_global or address(a[4][0]) in local for a in answers):
        sys.exit('目标必须是独立的公网 HTTPS 站点，不能指回本机。')
    context = ssl.create_default_context()
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.set_ecdh_curve('X25519')
    context.set_alpn_protocols(['h2'])
    # The OS chooses the preferred address. Only the supplied host is contacted.
    family, kind, proto, _, remote = answers[0]
    with socket.socket(family, kind, proto) as raw:
        raw.settimeout(5)
        raw.connect(remote)
        with context.wrap_socket(raw, server_hostname=host) as connection:
            if connection.selected_alpn_protocol() != 'h2':
                sys.exit('目标未协商 HTTP/2，请更换已授权的 HTTPS 站点。')


def timeout(*_):
    raise TimeoutError


try:
    action, *args = sys.argv[1:]
    if action == 'ip':
        address(*args)
    elif action == 'detect':
        ips = [ip for ip in interfaces() if ip.is_global and not ip.is_multicast]
        for version in (4, 6):
            candidates = [ip for ip in ips if ip.version == version]
            if candidates:
                if len(candidates) == 1:
                    print(candidates[0])
                break
    elif action == 'check':
        signal.signal(signal.SIGALRM, timeout)
        signal.alarm(8)
        check(*args)
    else:
        sys.exit(1)
except (ValueError, OSError):
    sys.exit('请检查服务器 IP、目标解析、网络和证书。目标必须支持 TLS 1.3、X25519 和 HTTP/2。')
