# Python 包只读载入匿名内存文件。保留 stdin，避免把脚本或凭证放入命令行。
vps_engine() {
    need python3
    local -a py=(python3)
    if [[ $1 == guard ]]; then py=(exec python3); fi
    "${py[@]}" -I -B -c '
import base64, hashlib, os, sys
with os.fdopen(3, "rb") as src:
    payload=base64.b64decode(src.read())
if hashlib.sha256(payload).hexdigest() != "@@{digest}":
    raise SystemExit("内置模块不完整，已停止执行")
with os.fdopen(os.memfd_create("vps-manager"),"w+b") as archive:
    archive.write(payload)
    archive.flush()
    sys.path.insert(0, "/proc/self/fd/"+str(archive.fileno()))
    import engine
    sys.exit(engine.run())' "$@" 3<<'VPS_MODULES'
@@{payload}
VPS_MODULES
}
