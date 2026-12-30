import sys,yaml
a,b=[yaml.safe_load(open(x,encoding='utf8')) for x in sys.argv[1:]]
if not a.get('users') or not all('password' in u and 'name' in u for u in a['users']):sys.exit(1)
keys=set(a)|set(b)
print(' '.join(sorted(k for k in keys if k in b and k!='users' and a.get(k)!=b[k])))
if set(a)!=set(b):print('新增或缺失字段')
