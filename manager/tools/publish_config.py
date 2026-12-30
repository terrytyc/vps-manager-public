import ctypes, os, sys
rename = ctypes.CDLL(None, use_errno=True).renameat2
if rename(-100, os.fsencode(sys.argv[1]), -100, os.fsencode(sys.argv[2]), 2):
    raise OSError(ctypes.get_errno(), "无法原子交换配置目录")
