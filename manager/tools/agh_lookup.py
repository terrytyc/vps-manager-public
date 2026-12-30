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
def remaining():
    seconds=deadline-time.clock_gettime(time.CLOCK_BOOTTIME)
    if seconds<=0:raise TimeoutError
    return min(seconds,3)
def receive(sock,n):
    data=bytearray()
    while len(data)<n:
        sock.settimeout(remaining())
        block=sock.recv(n-len(data))
        if not block: sys.exit('本机 DNS 提前关闭了连接')
        data.extend(block)
    return bytes(data)
def read_name(data,pos,names):
    # 压缩指针只能引用前文完整域名中的标签起点，不能指向自身或报文头。
    parts=[]
    start=pos
    while True:
        size=data[pos]
        if not size:
            tail=b'\0'
            end=pos+1
            break
        if size&0xc0==0xc0:
            offset=struct.unpack_from('!H',data,pos)[0]&0x3fff
            if offset not in names: raise ValueError
            tail=names[offset]
            end=pos+2
            break
        if size>63 or pos+1+size-start>=255: raise ValueError
        parts.append(pos)
        pos+=size+1
    names[pos]=tail
    for index in reversed(parts):
        tail=data[index:index+data[index]+1].lower()+tail
        if len(tail)>255: raise ValueError
        names[index]=tail
    return end,tail

def parse_reply(data):
    xid,flags,qd,an,ns,ar=struct.unpack_from('!2s5H',data)
    if xid!=tx or not flags&0x8000 or flags&0x7a40: raise ValueError
    if qd!=1 or data[12:12+len(question)].lower()!=question.lower(): raise ValueError
    names,aliases,addresses={},{},{}
    rcode,has_opt=flags&15,False
    pos,owner=read_name(data,12,names)
    pos+=4
    # 即使没有 A 应答或返回 NXDOMAIN，也要验证权威和附加区完整。
    for i in range(an+ns+ar):
        pos,rr=read_name(data,pos,names)
        kind,cls,ttl,size=struct.unpack_from('!HHIH',data,pos)
        pos+=10
        end=pos+size
        if end>len(data) or (i<an and cls!=1): raise ValueError
        if kind in (1,28):
            if size!=(4 if kind==1 else 16): raise ValueError
            if i<an and kind==1:
                addresses.setdefault(rr,[]).append(socket.inet_ntoa(data[pos:end]))
        elif kind in (2,5,12):  # NS、CNAME、PTR
            stop,dest=read_name(data,pos,names)
            if stop!=end: raise ValueError
            if i<an and kind==5 and aliases.setdefault(rr,dest)!=dest: raise ValueError
        elif kind==6:  # SOA 的两个域名后面是五个 32 位整数。
            stop,_=read_name(data,pos,names)
            stop,_=read_name(data,stop,names)
            if stop+20!=end: raise ValueError
        elif kind==41:  # EDNS 的高八位返回码在附加区，BADVERS 的低四位仍是 0。
            if has_opt or i<an+ns or rr!=b'\0': raise ValueError
            has_opt=True
            rcode|=(ttl>>24)<<4
            while pos<end:
                _,length=struct.unpack_from('!HH',data,pos)
                pos+=4+length
            if pos!=end: raise ValueError
        pos=end
    if pos!=len(data): raise ValueError
    # 只接受本次问题或其 CNAME 链末端的地址。
    visited=set()
    while owner in aliases:
        visited.add(owner)
        owner=aliases.pop(owner)
        if owner in visited: raise ValueError
    answers=list(dict.fromkeys(addresses.pop(owner,[])))
    if addresses or aliases: raise ValueError
    return rcode,answers
def no_address(reason):
    # 健康探测用 2 区分有效的无地址应答和超时、上游故障或无效报文。
    if light_probe:
        print(reason,file=sys.stderr)
        sys.exit(2)
    sys.exit(reason)
try:
    start=time.monotonic()
    deadline=time.clock_gettime(time.CLOCK_BOOTTIME)+3
    until=os.environ.get('XRAY_AGH_DEADLINE_CS')
    if until and sys.argv[3]=='health':
        deadline=min(deadline,int(until)/100)
    with socket.create_connection((server,int(port)),timeout=remaining()) as sock:
        sock.settimeout(remaining())
        sock.sendall(struct.pack('!H',len(query))+query)
        size=struct.unpack('!H',receive(sock,2))[0]
        data=receive(sock,size)
    elapsed=(time.monotonic()-start)*1000
    rcode,answers=parse_reply(data)
    if rcode:
        text={2:'上游解析失败 (SERVFAIL)',3:'域名不存在 (NXDOMAIN)',5:'请求被拒绝 (REFUSED)'}.get(rcode,f'返回错误码 {rcode}')
        if rcode in (3,5) and not answers: no_address(f'本机 DNS {text}')
        sys.exit(f'本机 DNS {text}')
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
