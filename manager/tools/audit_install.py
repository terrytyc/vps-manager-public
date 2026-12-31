import sys,yaml
a,b=[yaml.safe_load(open(x,encoding='utf8')) for x in sys.argv[1:3]]
if not a.get('users') or not all('password' in u and 'name' in u for u in a['users']):sys.exit(1)
# 只允许末项在初装候选中变化，其余 DNS 设置照常比较。
fallback=a.get('dns',{}).get('fallback_dns')
if isinstance(fallback,list) and fallback and fallback[-1] in sys.argv[3:]:
    b['dns']['fallback_dns'][-1]=fallback[-1]
keys=set(a)|set(b)
print(' '.join(sorted(k for k in keys if k in b and k!='users' and a.get(k)!=b[k])))
if set(a)!=set(b):print('新增或缺失字段')
