#!/usr/bin/env python3
"""Deterministic, offline, single-file release builder."""
import argparse, base64, hashlib, io, os, re, subprocess, tempfile, zipfile
from pathlib import Path
from core.registry import compile_tables
from engine import TOOLS
BASE=Path(__file__).resolve().parent
# Package only the runtime sources, independent of any other local files.
RUNTIME=(
    'engine.py',
    'core/__init__.py','core/planner.py','core/result.py',
    'security/__init__.py','security/events.py','security/host.py','security/monitor.py','security/rules.py',
    'tools/__init__.py','tools/agh_dns_address.py','tools/agh_filter.py',
    *(f'tools/{name}.py' for name in TOOLS),
)
def source(name):
    path=BASE/name
    if path.resolve(strict=True)!=path or not path.is_file():
        raise ValueError(f'Expected regular source file: {name}')
    return path
def packet():
    data=io.BytesIO()
    with zipfile.ZipFile(data, 'w') as z:
        for name in RUNTIME:
            content=source(name).read_bytes()
            compile(content,name,'exec')
            z.writestr(zipfile.ZipInfo(name),content,zipfile.ZIP_DEFLATED)
        z.writestr(zipfile.ZipInfo('tools/render_home.html'),source('templates/render_home.html').read_bytes(),zipfile.ZIP_DEFLATED)
    return data.getvalue()
def build():
    payload=packet()
    tables=compile_tables()
    tables['script_version']='VERSION_PLACEHOLDER'
    tables.update(payload=base64.encodebytes(payload).decode().rstrip(),digest=hashlib.sha256(payload).hexdigest())
    def include(match):
        name=match[1]
        if not re.fullmatch(r'tools/\w+\.py|templates/\w+\.(?:yaml|service|conf|html)',name):
            raise ValueError(f'Unexpected include: {name}')
        return source(name).read_text().removesuffix('\n')
    def expand(file):
        if not re.fullmatch(r'bootstrap\.sh|(?:components|core|operations|system|ui)/\w+\.sh',file):
            raise ValueError(f'Unexpected module: {file}')
        s=re.sub(r'^@@file (.+)$',include,source(file).read_text(),flags=re.M)
        return re.sub(r'@@\{(\w+)\}',lambda m:tables[m[1]],s)
    scripts=source('modules.list').read_text().splitlines()
    assert len(scripts)==len(set(scripts))
    text='\n'.join(expand(p) for p in scripts)
    version='v3-'+hashlib.sha256(text.encode()).hexdigest()[:12]
    assert text.count('SCRIPT_VERSION=VERSION_PLACEHOLDER')==1
    text=text.replace('SCRIPT_VERSION=VERSION_PLACEHOLDER','SCRIPT_VERSION='+version)
    assert not re.search(r'^@@file |@@\{',text,re.M)
    assert text.count('\nmain "$@"\n')==1
    subprocess.run(['bash','-n'],input=text.encode(),check=True)
    return text.encode()
def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('-o',type=Path,default=BASE/'dist/config_xray.sh')
    dest=parser.parse_args().o
    data=build()
    dest.parent.mkdir(exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=dest.parent,delete=False) as tmp:
        tmp.write(data)
        os.fchmod(tmp.fileno(),0o700)
    os.replace(tmp.name,dest)
    print(hashlib.sha256(data).hexdigest(),dest)
if __name__=='__main__':main()
