import sys

import yaml


def load(path):
    with open(path, encoding='utf8') as stream:
        return yaml.safe_load(stream)


actual, template = map(load, sys.argv[1:])
users = actual.get('users')
if not users or not all('password' in u and 'name' in u for u in users):
    sys.exit(1)
# DNS 由程序配置校验和本机解析探测核对，允许用户自行调整上游和策略。
if not isinstance(actual.get('dns'), dict):
    sys.exit(1)
fields = template.keys() - {'users', 'dns'}
changes = sorted(k for k in fields if actual.get(k) != template[k])
if actual.keys() != template.keys():
    changes.append('新增或缺失字段')
print(' '.join(changes))
