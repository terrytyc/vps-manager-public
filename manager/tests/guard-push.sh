#!/bin/bash
# Isolated disposable guest only. A loopback-only receiver replaces the mobile push backend.
set -Eeuo pipefail
[[ $(id -u) = 0 && $(hostname) = vpsmgrlab && -s /root/first-id ]] || exit 2
cd /root
umask 077
test ! -e /usr/local/bin/bark-server
test ! -e /etc/systemd/system/bark-server.service
test ! -e /etc/xray/manager/notify.json
guard(){ ./config_xray.sh --guard "$@"; }
guard status --json | jq -e '.config.mode=="observe" and .config.notify.dedup and .config.notify.interval==1800' >/dev/null
(
    # shellcheck source=/dev/null
    source <(sed '/^main "\$@"$/d; /^SELF=/d' ./config_xray.sh)
    bark_ensure_user
    install -d -m 700 -o "$BARK_USER" -g "$BARK_USER" "$BARK_DATA"
    bark_render_unit >"$BARK_UNIT"
    chmod 644 "$BARK_UNIT"
)
echo '{"token":"testdevicekey","enabled":false}' >/etc/xray/manager/notify.json
cat >/usr/local/bin/bark-server <<'PY'
#!/usr/bin/python3 -I
import json
from http.server import BaseHTTPRequestHandler,HTTPServer
from pathlib import Path
class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        block=json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert self.path=="/push" and block["device_key"]=="testdevicekey"
        if Path('paused').exists():
            self.send_error(503)
            return
        with open('received','a') as out:
            print(block['title'],flush=True,file=out)
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"code":200}')
HTTPServer(('127.0.0.1',8111),Handler).serve_forever()
PY
chmod 755 /usr/local/bin/bark-server
systemctl daemon-reload
systemctl start bark-server
log=/var/log/guard-login-test.jsonl
out=/var/lib/bark-server/received
: >"$log"
guard set custom path "$log"
guard set custom enabled on
guard set notify login on
sleep 2
emit(){ printf '{"ip":"%s","result":"success"}\n' "$1" >>"$log"; }
count(){
    local got=0
    for _ in {1..10}; do
        sleep 1
        [[ ! -s $out ]] || got=$(wc -l <"$out")
        if [[ $got == "$1" ]]; then sleep 2; [[ $(wc -l <"$out") == "$1" ]]; return; fi
    done
    echo "FAIL expected $1 received $got"
    exit 1
}
emit 192.0.2.35
emit 192.0.2.35
emit ::ffff:192.0.2.35
emit 192.0.2.36
count 2
guard status --json | jq -e '[.events[]|select(.action=="login" and .source=="custom" and .ip=="192.0.2.35")]|length==3' >/dev/null
echo 'PASS 4 successes from 2 IPs, two separate local deliveries'
systemctl restart vps-guard
emit 192.0.2.35
count 2
echo 'PASS restart retained cooldown'
guard set notify interval 2s
emit 192.0.2.35
emit 192.0.2.35
count 3
emit 192.0.2.35
count 4
echo 'PASS shorter time window & expiry'
guard set notify dedup off
emit 192.0.2.35
emit 192.0.2.35
count 6
guard set notify login off
emit 192.0.2.35
count 6
echo 'PASS independent dedup and master switches'
guard set notify interval 30m
guard set notify dedup on
guard set notify login on
touch /var/lib/bark-server/paused
emit 192.0.2.48
sleep 4
rm /var/lib/bark-server/paused
emit 192.0.2.48
count 7
guard set notify login off
guard check
echo 'PASS failed push did not suppress next login'
