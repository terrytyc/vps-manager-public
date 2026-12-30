import collections, datetime, gzip, os, re, stat, sys, zlib
directory, name = sys.argv[1:]
summary = name == 'maintenance.log'
limit = 3 if summary else 30
header = '【VPS】维护日志'
empty = '暂无维护汇总。' if summary else '暂无日志记录。'
try:
    root = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
except FileNotFoundError:
    print(empty)
    sys.exit()
except OSError:
    sys.exit('无法读取日志目录，请检查路径和权限。')
info = os.fstat(root)
if os.geteuid() or info.st_uid or info.st_mode & 0o022:
    sys.exit('日志目录权限异常，请使用 root 核对。')

def recent(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=root)
    with os.fdopen(fd, 'rb') as raw:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid or st.st_nlink != 1 or st.st_mode & 0o077:
            raise PermissionError()
        if path == name:
            zone = datetime.timezone(datetime.timedelta(hours=8))
            modified = datetime.datetime.fromtimestamp(st.st_mtime, zone)
            print(f'当前文件  {name}  ·  {st.st_size:,} 字节  ·  修改于 {modified:%F %T}（北京时间）')
        with gzip.open(raw) if path.endswith('.gz') else raw as stream:
            if not summary:
                return [s.decode('utf8','replace').rstrip('\r\n') for s in collections.deque(stream, limit)]
            blocks = collections.deque(maxlen=limit)
            block = []
            for raw_line in stream:
                line = raw_line.decode('utf8','replace').rstrip('\r\n')
                if line == header:
                    if len(block) > 1: blocks.append('\n'.join(block).rstrip())
                    block = [line]
                elif block:
                    block.append(line)
            if len(block) > 1 and raw_line.endswith(b'\n'): blocks.append('\n'.join(block).rstrip())
            return list(blocks)

rows, archives = [], []
for suffix in ['', '.1'] + [f'.{i}.gz' for i in range(2,9)]:
    path = name + suffix
    try:
        part = recent(path)
        if suffix and part: archives.append(path)
        rows = (part + rows)[-limit:]
    except FileNotFoundError:
        continue
    except (OSError, EOFError, zlib.error):
        print(f'已跳过无法安全读取的日志  {path}', file=sys.stderr)
    if len(rows) == limit: break
if rows:
    unit = '次' if summary else '行'
    if archives: print('已合并轮转记录  ' + '、'.join(archives))
    print(f'{directory}/{name}  ·  最近 {len(rows)} {unit}  ·  北京时间\n')
    text = ('\n\n' if summary else '\n').join(rows)
    # 不允许第三方程序的输出在终端执行控制序列。
    print(re.sub(r'[\x00-\x08\x0b-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]', '', text))
else:
    print(empty)
