"""Validate a single configured endpoint. No external IP discovery services."""
import ipaddress
import json
import re
import signal
import socket
import ssl
import subprocess
import sys
import time

CHECK_SECONDS = 8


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
    deadline = time.monotonic() + CHECK_SECONDS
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
    # Keep the OS preference but try the other address family next. Reuse only
    # the validated DNS results and the original certificate name.
    endpoints = list(dict.fromkeys((af, kind, proto, remote) for af, kind, proto, _, remote in answers))
    for i, endpoint in enumerate(endpoints):
        if endpoint[0] != endpoints[0][0]:
            endpoints.insert(1, endpoints.pop(i))
            break
    import asyncio
    asyncio.run(connect(endpoints, context, host, deadline))


async def connect(endpoints, context, host, deadline):
    """Race at most two validated addresses of the same host, including TLS."""
    import asyncio

    pending = iter(enumerate(endpoints))
    failed = asyncio.Event()
    no_h2 = False

    async def worker(delay):
        nonlocal no_h2
        if delay:
            try:
                async with asyncio.timeout(delay):
                    await failed.wait()
            except TimeoutError:
                pass
        for i, (family, _, proto, remote) in pending:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return False
            # Reserve time for later pairs if both preferred addresses time out.
            # TCP and TLS share a slot.
            rounds = (len(endpoints) - i + 1) // 2
            budget = min(5, remaining / rounds)
            if i < 2:
                budget = max(budget, min(2, remaining / 2))
            try:
                async with asyncio.timeout(budget):
                    _, writer = await asyncio.open_connection(
                        remote[0], remote[1], family=family, proto=proto,
                        ssl=context, server_hostname=host)
                try:
                    tls = writer.get_extra_info('ssl_object')
                    if tls is not None and tls.selected_alpn_protocol() == 'h2':
                        return True
                    if tls is not None:
                        no_h2 = True
                finally:
                    # This probe sends no application data. Do not accumulate
                    # transports waiting for TLS close_notify on failed ALPN.
                    writer.transport.abort()
            except OSError:
                pass
            # An immediate failure is a reason to try alternatives now.
            failed.set()
        return False

    tasks = [asyncio.create_task(worker(0))]
    if len(endpoints) > 1:
        # A slow resolver may leave less than the usual stagger interval.
        delay = min(.25, max(0, deadline - time.monotonic()) / len(endpoints))
        tasks.append(asyncio.create_task(worker(delay)))
    try:
        for result in asyncio.as_completed(tasks):
            if await result:
                return
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
    if no_h2:
        sys.exit('目标未协商 HTTP/2，请更换已授权的 HTTPS 站点。')
    raise OSError


def timeout(*_):
    # The overall deadline must not be caught as a single-address socket timeout.
    sys.exit('目标检查超时，请检查网络和目标站点。')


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
        signal.alarm(CHECK_SECONDS)
        check(*args)
    else:
        sys.exit(1)
except (ValueError, OSError):
    sys.exit('请检查服务器 IP、目标解析、网络和证书。目标必须支持 TLS 1.3、X25519 和 HTTP/2。')
