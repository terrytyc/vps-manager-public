import os,re,secrets,socket,struct,sys,time
server,port=sys.argv[1].split()
endpoint=f'[{server}]:{port}' if ':' in server else f'{server}:{port}'
name=sys.argv[2]
light_probe=not name and sys.argv[3]=='health'
if light_probe:
    with os.fdopen(3) as stream:
        name=stream.read().rstrip('\n')
if len(name)>253 or not re.fullmatch(r'(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}',name):
    sys.exit('请输入完整域名，只允许英文字母、数字、连字符和点')
tx=secrets.token_bytes(2)
question=b''.join(bytes([len(x)])+x.encode('ascii') for x in name.split('.'))+b'\0\0\1\0\1'
query=tx+bytes.fromhex('01000001000000000000')+question
def receive(sock,n):
    data=bytearray()
    while len(data)<n:
        block=sock.recv(n-len(data))
        if not block: sys.exit('本机 DNS 提前关闭了连接')
        data.extend(block)
    return bytes(data)
def skip_name(data,pos):
    while data[pos]:
        size=data[pos]
        if size&0xc0==0xc0: return pos+2
        if size>63: raise ValueError
        pos+=size+1
    return pos+1
def no_address(reason):
    # 健康探测用 2 区分有效的无地址应答和超时、上游故障或无效报文。
    if light_probe:
        print(reason,file=sys.stderr)
        sys.exit(2)
    sys.exit(reason)
try:
    start=time.monotonic()
    with socket.create_connection((server,int(port)),timeout=3) as sock:
        sock.sendall(struct.pack('!H',len(query))+query)
        size=struct.unpack('!H',receive(sock,2))[0]
        data=receive(sock,size)
    elapsed=(time.monotonic()-start)*1000
    xid,flags,qd,an=struct.unpack_from('!2sHHH',data)
    if xid!=tx or not flags&0x8000 or flags&0x0200: raise ValueError
    pos=12+len(question)
    if qd!=1 or data[12:pos].lower()!=question.lower(): raise ValueError
    rcode=flags&15
    if rcode:
        text={2:'上游解析失败 (SERVFAIL)',3:'域名不存在 (NXDOMAIN)',5:'请求被拒绝 (REFUSED)'}.get(rcode,f'返回错误码 {rcode}')
        if rcode in (3,5) and an==0: no_address(f'本机 DNS {text}')
        sys.exit(f'本机 DNS {text}')
    answers=[]
    for _ in range(an):
        pos=skip_name(data,pos)
        kind,cls,ttl,size=struct.unpack_from('!HHIH',data,pos)
        pos+=10
        if pos+size>len(data): raise ValueError
        if kind==1 and cls==1 and size==4:
            addr=socket.inet_ntoa(data[pos:pos+size])
            if addr not in answers: answers.append(addr)
        pos+=size
    if not answers: no_address('本机 DNS 未返回 IPv4 地址，请检查域名、上游或过滤规则')
    if sys.argv[3]=='health' and answers==['0.0.0.0']:
        no_address('本机 DNS 仅返回 0.0.0.0，无可用 IPv4 地址，请检查上游或过滤规则。')
    print(f'本机查询\t{endpoint}  TCP  {elapsed:.1f} ms')
    print(f'查询域名\t{name}')
    print('A 记录\t'+'、'.join(answers[:8])+(f'，另有 {len(answers)-8} 条' if len(answers)>8 else ''))
    if '0.0.0.0' in answers: print('提示\t该域名可能已被过滤')
except socket.timeout: sys.exit('本机 DNS 查询超时，请检查服务和上游')
except OSError: sys.exit(f'无法查询本机 DNS {endpoint}，请检查监听地址与普通 DNS 端口')
except (ValueError,IndexError,struct.error): sys.exit('本机 DNS 返回的报文不完整或与请求不符')
