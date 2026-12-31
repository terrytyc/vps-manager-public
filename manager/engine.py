"""Internal entry points. No dynamic import or arbitrary shell evaluation."""
import sys

def main(args):
    command, *argv = args
    if command == "guard":
        from security import main as guard
        return guard(argv)
    if command == "guard-profile":
        from security import profile
        return profile(argv)
    if command == "plan":
        from core.planner import dispatch
        return dispatch(argv)
    if command == "report":
        from core.result import render
        return render()
    if command == "contract":
        from core.models import COMPONENTS
        import json,dataclasses
        print(json.dumps(list(map(dataclasses.asdict, COMPONENTS)),ensure_ascii=False))
        return 0
    return 2

def run():
    try:
        return main(sys.argv[1:])
    except KeyboardInterrupt:
        return 130
    except (OSError, ValueError, RuntimeError) as error:
        print("执行失败",error,file=sys.stderr)
        return 1
