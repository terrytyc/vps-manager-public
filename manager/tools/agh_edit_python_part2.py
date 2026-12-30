def main():
    text=Path(source).read_text(encoding='utf8')
    data=load(text)
    old=copy.deepcopy(data)
    if section=='account':
        paths=accounts(data)
    elif section=='filter':
        try: agh_filter(data,op,sys.stdin.read())
        except ValueError as exc:
            if not isinstance(exc,yaml.YAMLError) and str(exc).endswith('。') and str(exc).isprintable(): raise Bad(str(exc))
            raise
        paths=[('filters',)]
    else:
        paths=settings(data)
    if mode=='view': return
    if data==old:
        return
    Path(target).write_text(rewrite(text,old,data,paths),encoding='utf8')
    if data.get('users')!=old.get('users'):
        # 仅在初始管理员发生变化时清理已有的明文提示文件。
        def initial(cfg):
            return [(u.get('name'),u.get('password')) for u in cfg.get('users') or [] if u.get('name') in ('admin','root')]
        if initial(old)!=initial(data): Path(target+'.invalidate').touch()
    tls=data.get('tls',{})
    if tls!=old.get('tls',{}) and tls.get('enabled'):
        require(tls.get('certificate_path')==certdir+'/fullchain.crt' and tls.get('private_key_path')==certdir+'/private.key'
                and not tls.get('private_key') and not tls.get('certificate_chain'),'请先明确选择复用受管证书。')
        name=tls.get('server_name','')
        require(hostname(name),'证书域名无效。')
        Path(target+'.tls').write_text(name)
    Path(target+'.changed').touch()
try: main()
except Bad as e: sys.exit(str(e))
except Exception: sys.exit('配置字段不符合预期。未显示原始数据，请检查设置或配置格式。')
