import pathlib, re, shlex, sys
root=pathlib.Path(sys.argv[1])
def fail(reason):
    print(reason)
    raise SystemExit(1)
def read(path):
    return (root/path).read_text(errors='replace')
def check():
    files=[root/'etc/default/grub', *sorted((root/'etc/default/grub.d').glob('*.cfg'))]
    for f in files:
        if not f.is_file(): continue
        for line in f.read_text(errors='replace').splitlines():
            if re.match(r'^\s*(?:export\s+)?GRUB_DEFAULT\s*=',line) and shlex.split(line.split('=',1)[1],comments=True)!=['0']:
                fail('GRUB 使用自定义启动项')
    env=root/'boot/grub/grubenv'
    if env.is_file() and re.search(r'(?m)^next_entry=\S',env.read_text(errors='replace')):
        fail('GRUB 有一次性启动项')
    text=read('boot/grub/grub.cfg')
    item=re.search(r'(?m)^\s*(menuentry|submenu)\s+',text)
    if not item or item[1]!='menuentry': fail('无法识别 GRUB 首个菜单项')
    defaults=re.findall(r'(?m)^\s*set\s+default=["\x27]?([^\s"\x27]+)',text[:item.start()])
    if '0' not in defaults or any(d not in ('0','${next_entry}','$next_entry') for d in defaults):
        fail('GRUB 默认启动项不是固定首项')
    entry=re.split(r'(?m)^\s*}\s*$',text[item.start():],maxsplit=1)[0]
    kernel=re.findall(r'(?m)^\s*linux(?:efi)?\s+(\S+)',entry)
    init=re.findall(r'(?m)^\s*initrd(?:efi)?\s+(.+)$',entry)
    if len(kernel)!=1 or len(init)!=1: fail('GRUB 启动文件不明确')
    m=re.fullmatch(r'(/(?:boot/)?)vmlinuz-([0-9][A-Za-z0-9.+_~-]{1,120})',kernel[0])
    if not m or m[1]+'initrd.img-'+m[2] not in init[0].split(): fail('内核与 initrd 不匹配')
    version=m[2]
    def nonempty(p): return p.is_file() and p.stat().st_size>0
    for name in ('vmlinuz','initrd.img'):
        real=root/'boot'/(name+'-'+version)
        if not nonempty(real): fail('默认内核或 initrd 缺失')
        for alias in (root/name,root/'boot'/name):
            if alias.is_symlink() and (not alias.exists() or not alias.samefile(real)):
                fail('启动链接与 GRUB 不一致')
    if not nonempty(root/'lib/modules'/version/'modules.dep'): fail('内核模块索引缺失')
    print(version)
try: check()
except (OSError,ValueError): fail('无法核对 GRUB 配置或引导文件')
