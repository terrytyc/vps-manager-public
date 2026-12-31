"""Internal entry points for the bundled runtime and its command-line tools."""
import sys

TOOLS = ('cb_storage', 'agh_editor', 'profile_dns', 'light_agh', 'script_update')

def main(args):
    command, *argv = args
    if command in TOOLS:
        import runpy
        sys.argv[:] = args
        runpy.run_module('tools.' + command, run_name='__main__')
        return 0
    if command == "homepage":
        from pkgutil import get_data
        sys.stdout.buffer.write(get_data('tools', 'render_home.html'))
        return 0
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
    return 2

def run():
    try:
        return main(sys.argv[1:])
    except KeyboardInterrupt:
        return 130
    except (OSError, ValueError, RuntimeError) as error:
        print("执行失败",error,file=sys.stderr)
        return 1
