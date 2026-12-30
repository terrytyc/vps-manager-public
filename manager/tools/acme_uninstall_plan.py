import os, re, shlex, sys
binary, src = sys.argv[1:]
home = os.path.dirname(binary)
seen=False
tz=False
with open(src, 'rb') as rows:
    for raw in rows:
        line = os.fsdecode(raw).strip()
        if re.match(r'CRON_TZ\s*=',line):
            tz=True
        if not line.startswith('#') and (binary in line.replace('"', '').replace("'", '') or '--acme-scheduled' in line):
            if seen or tz or not re.fullmatch(r'[0-5]?[0-9]\s+(?:[01]?[0-9]|2[0-3])(?:,(?:[01]?[0-9]|2[0-3]))*\s+\*\s+\*\s+\*\s+.+',line):
                sys.exit('发现自定义任务或重复的 ACME 任务，保留原状')
            seen=True
            if line.split()[5:]==['/bin/bash','/root/config_xray.sh','--acme-scheduled']:
                continue
            if '--acme-scheduled' in line:
                sys.exit('发现自定义任务，保留 ACME 程序及其任务')
        if not line.startswith('#') and binary in line.replace('"', '').replace("'", ''):
            fields = line.split(None, 5)
            args = shlex.split(fields[5]) if len(fields) == 6 else []
            if args[:4] == [binary, '--cron', '--home', home]:
                rest = args[4:]
                if rest[:2] == ['--config-home', home]:
                    rest = rest[2:]
                if rest in ([], ['>', '/dev/null'], ['>', '/dev/null', '2>&1'],
                            ['>>', '/root/log/acme.log', '2>&1']):
                    continue
            sys.exit('发现引用此 acme.sh 的自定义任务，保留程序和任务，请先人工核对')
        sys.stdout.buffer.write(raw)
