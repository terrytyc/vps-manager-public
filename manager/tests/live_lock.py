"""Queue read-only UI tests behind a manager operation. Never log screens."""
import fcntl
import time

LOCK = "/run/lock/xray-manager.lock"


def wait_idle():
    """Queue behind a running check without holding the lock over the PTY."""
    try:
        handle = open(LOCK, "rb")
    except FileNotFoundError:
        return
    with handle:
        deadline = time.monotonic() + 60
        while True:
            try:
                fcntl.flock(handle, fcntl.LOCK_SH | fcntl.LOCK_NB)
                return
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise RuntimeError("manager lock still busy after 60s") from None
                time.sleep(.1)


class ManagerBusy(RuntimeError):
    pass


def check_result(frame, where):
    if any(error in frame for error in ("command not found", "unbound variable", "Traceback",
                                        "Nginx 配置校验 失败", "自检发现异常")):
        raise RuntimeError(f"operation error on {where}")
    if ("等待 3 秒后管理锁仍被占用" in frame or
            "等待 3 秒后仍有维护或配置操作正在执行" in frame):
        raise ManagerBusy(f"manager lock busy on {where}")
    if "操作未完成" in frame:
        raise RuntimeError(f"operation error on {where}")
