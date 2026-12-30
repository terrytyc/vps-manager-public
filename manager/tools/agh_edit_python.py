import copy, ipaddress, json, re, sys, yaml
from pathlib import Path
from urllib.parse import urlsplit
mode, section, op, source, target, certdir = sys.argv[1:7]
class Bad(Exception): pass
def require(ok,text):
    if not ok: raise Bad(text)
def load(text):
    data=yaml.safe_load(text)
    require(isinstance(data,dict),'配置结构异常。')
    return data
class Block(yaml.SafeDumper):
    def increase_indent(self,flow=False,indentless=False):
        return super().increase_indent(flow,False)
def rewrite(text,old,new,paths):
    # 只替换变化的 YAML 节点，保留父级、未受管字段及其他区域的原始排版。
    root=yaml.compose(text,Loader=yaml.SafeLoader)
    edits=[]
    def at(obj,path):
        for name in path: obj=obj[name] if isinstance(name,int) else obj.get(name)
        return obj
    for path in paths:
        value=at(new,path)
        if at(old,path)==value: continue
        node=root
        for name in path:
            if isinstance(name,int):
                require(isinstance(node,yaml.SequenceNode),'账号列表格式异常。')
                node=node.value[name]
                continue
            pairs=[(k,v) for k,v in node.value if k.value==name]
            require(len(pairs)==1 and not node.flow_style,'存在重复字段、内联映射或缺少字段，请通过面板保存一次配置。')
            key,node=pairs[0]
        if path[0]=='users':
            # 仅替换选定账号的单一字段，保留其他账号、注释和未管理字段。
            require(isinstance(node,yaml.ScalarNode),'账号字段格式异常。')
            edits.append((node.start_mark.index,node.end_mark.index,json.dumps(value,ensure_ascii=False)))
            continue
        start,end=key.start_mark.index,node.end_mark.index
        original=text[start:end]
        extra=original[len(original.rstrip()):]
        chunk=yaml.dump({path[-1]:value},Dumper=Block,sort_keys=False,width=4096,allow_unicode=True).rstrip()
        edits.append((start,end,chunk.replace('\n','\n'+' '*key.start_mark.column)+extra))
    for start,end,chunk in sorted(edits,reverse=True):
        text=text[:start]+chunk+text[end:]
    require(load(text)==new,'候选配置改变了其他字段，已终止。')
    return text
def accounts(data):
    users=data.get('users')
    require(isinstance(users,list) and users,'未配置登录账号，未修改认证设置。')
    names=[]
    for user in users:
        name=user.get('name') if isinstance(user,dict) else None
        require(isinstance(name,str) and name.strip() and name.isprintable() and not name.startswith('$2'),
                '账号名称缺失或含不可显示字符。')
        require(isinstance(user.get('password'),str) and user['password'],'账号缺少密码设置。')
        names.append(name)
    require(len(set(names))==len(names),'存在重复用户名，无法安全选择。')
    if mode=='view':
        for name in names: print(name)
        return
    field,number=op.split(':')
    require(field in ('name','password','defaults') and number.isdecimal() and int(number)<len(users),'账号选择无效。')
    i=int(number)
    value=sys.stdin.read().removesuffix('\n')
    if field=='name':
        require(value and value.isprintable() and not value.startswith('$2') and ':' not in value and
                not any(c.isspace() for c in value),'用户名请使用可见文字，不要包含空格或冒号。')
        if names[i]==value: return []
        require(all(k==i or value.casefold()!=s.casefold() for k,s in enumerate(names)),'用户名已存在。')
        print(f'  用户名  {names[i]} → {value}')
    else:
        require(re.fullmatch(r'\$2[aby]\$12\$[./A-Za-z0-9]{53}',value),'密码摘要无效。')
        if field=='defaults':
            require(all(k==i or s.casefold()!='root' for k,s in enumerate(names)),'账号 root 已存在，请重新选择。')
            if names[i]=='root' and users[i]['password']==value: return []
            print(f'  将把 {names[i]} 恢复为 root，使用初装文件中的密码。')
            users[i].update(name='root',password=value)
            return [('users',i,'name'),('users',i,'password')]
        print(f'  将重置 {names[i]} 的登录密码。')
    users[i][field]=value
    return [('users',i,field)]
