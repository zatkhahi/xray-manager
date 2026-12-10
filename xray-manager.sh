#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
if [[ ${1:-help} =~ ^(help|-h|--help)$ ]]; then
cat <<'EOF'
Xray Manager - native Ubuntu/Debian, VLESS REALITY
Usage: sudo bash xray-manager.sh COMMAND [ARGS]
  install [--transport raw|xhttp|both] [--address IP_OR_HOST]
          [--sni DOMAIN] [--raw-port 443] [--xhttp-port 8443]
          [--name android] [--path /PATH] [--mode auto] [--ufw]
  add-xhttp [--port 8443] [--sni DOMAIN] [--address IP_OR_HOST] [--path /PATH] [--mode auto] [--ufw]
  add-user NAME [--address IP_OR_HOST]
  list-users
  remove-user NAME [--yes]
  links NAME [--address IP_OR_HOST] [--qr]
  status
  logs [--follow]
  check
  help
Existing installations are managed in place. Install refuses to overwrite
an existing nonempty configuration. User changes restart Xray.
EOF
exit 0
fi
[[ $EUID == 0 ]] || { echo 'Run as root (sudo).' >&2; exit 1; }
if ! command -v python3 >/dev/null; then
  echo 'Install python3 first: sudo apt-get install python3' >&2; exit 1
fi
exec python3 - "$@" <<'PY'
import argparse, copy, datetime, fcntl, grp, ipaddress, json, os, pathlib, re, secrets, shutil, subprocess, sys, tempfile, time, uuid
from urllib.parse import urlencode, urlsplit, quote
P=pathlib.Path; C=P('/usr/local/etc/xray/config.json'); D=P('/root/xray-clients'); M=D/'.manager.json'
os.umask(0o077)
def fail(s): raise RuntimeError(s)
def run(*a, **kw): return subprocess.run(a, check=True, **kw)
def output(*a): return run(*a, stdout=subprocess.PIPE, text=True).stdout.strip()
def xray(): return shutil.which('xray') or '/usr/local/bin/xray'
def name(s):
    if not re.fullmatch(r'[A-Za-z0-9_-]{1,64}',s): fail('Invalid username')
    return s
def host(s):
    try: ipaddress.ip_address(s); return s
    except ValueError: pass
    if not re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?',s): fail('Invalid host')
    return s
def port(n):
    if not 1<=n<=65535: fail('Invalid port')
    return n
def read(): return json.loads(C.read_text())
def inbounds(c): return [i for i in c.get('inbounds',[]) if i.get('protocol')=='vless' and i.get('streamSettings',{}).get('security')=='reality' and i['streamSettings'].get('network','tcp') in ('raw','tcp','xhttp')]
def clients(i): return i['settings']['clients']
def label(c): return c.get('email') or c['id']
def network(i): return 'xhttp' if i['streamSettings'].get('network')=='xhttp' else 'raw'
def reality(i): return i['streamSettings']['realitySettings']
def users(c): return sorted({label(u) for i in inbounds(c) for u in clients(i)})
def available(n):
    port(n)
    if output('ss','-H','-ltn',f'sport = :{n}'): fail(f'Port {n} already occupied')
def keys(private=None):
    a=[xray(),'x25519']; a+=['-i',private] if private else []
    d={k.strip().lower().replace(' ',''):v.strip() for line in output(*a).splitlines() if ':' in line for k,v in [line.split(':',1)]}
    priv=d.get('privatekey',private); pub=next((v for k,v in d.items() if k.startswith(('publickey','password'))),None)
    if not pub or not re.fullmatch(r'[\w-]{43}',pub) or not priv: fail('Could not parse xray x25519 output')
    return priv,pub
def address(explicit=None):
    if explicit: return host(explicit)
    if M.exists(): return host(json.loads(M.read_text())['address'])
    for f in sorted(D.glob('*.txt')):
        try:
            u=urlsplit(f.read_text().strip());
            if u.scheme=='vless' and u.hostname: return host(u.hostname)
        except (ValueError,OSError): pass
    fail('Supply --address IP_OR_HOST (no saved server address found)')
def save_address(a):
    D.mkdir(mode=0o700,parents=True,exist_ok=True); D.chmod(0o700); M.write_text(json.dumps({'address':a})); M.chmod(0o600)
def tls(s):
    host(s)
    try:
        p=subprocess.run(['openssl','s_client','-connect',s+':443','-servername',s,'-verify_hostname',s,'-verify_return_error','-tls1_3','-alpn','h2'],stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=15)
        if p.returncode or 'ALPN protocol: h2' not in p.stdout or 'Verify return code: 0 (ok)' not in p.stdout: fail('Target TLS/HTTP2 validation failed: '+s)
    except subprocess.TimeoutExpired: fail('Target TLS validation timed out: '+s)
def apply(c, fresh=False):
    C.parent.mkdir(parents=True,exist_ok=True)
    fd,tmp=tempfile.mkstemp(suffix='.json',dir=C.parent); os.close(fd); t=P(tmp); backup=None
    try:
        t.write_text(json.dumps(c,indent=2)+'\n'); run(xray(),'run','-test','-format=json','-config',str(t))
        if C.exists():
            backup=C.with_name(C.name+'.backup.'+datetime.datetime.now().strftime('%Y%m%d-%H%M%S-%f')); shutil.copy2(C,backup); backup.chmod(0o600)
            st=C.stat(); os.chown(t,st.st_uid,st.st_gid); t.chmod(st.st_mode & 0o777)
        if fresh or not C.exists():
            user=output('systemctl','show','xray','-p','User','--value') or 'root'; group=output('systemctl','show','xray','-p','Group','--value') or output('id','-gn',user); os.chown(t,0,grp.getgrnam(group).gr_gid); t.chmod(0o640)
        old=C.stat() if C.exists() else None
        os.replace(t,C)
        try:
            run('systemctl','restart','xray'); time.sleep(2); run('systemctl','is-active','--quiet','xray')
            for i in inbounds(c):
                if 'xray' not in output('ss','-H','-ltnp',f"sport = :{i['port']}"): fail(f"Xray not listening on {i['port']}")
        except Exception:
            if backup:
                shutil.copy2(backup,C); os.chown(C,old.st_uid,old.st_gid); C.chmod(old.st_mode & 0o777); subprocess.run(['systemctl','restart','xray'])
            else: C.unlink(missing_ok=True); subprocess.run(['systemctl','stop','xray'])
            raise
        if backup: print('Backup:',backup)
    finally: t.unlink(missing_ok=True)
def link(i,u,a):
    r=reality(i); s=i['streamSettings']; n=network(i); sn=r.get('serverNames') or []; ids=r.get('shortIds') or []
    if not sn or not ids: fail('Missing SNI or short ID')
    q=dict(encryption='none',security='reality',type='tcp' if n=='raw' else 'xhttp',sni=sn[0],fp='chrome',pbk=keys(r['privateKey'])[1],sid=ids[0])
    if u.get('flow'): q['flow']=u['flow']
    if n=='xhttp':
        xs=s.get('xhttpSettings',{}); q.update(path=xs.get('path','/'),mode=xs.get('mode','auto'))
        if xs.get('host'): q['host']=xs['host']
    a=f'[{a}]' if ':' in a else a
    return f"vless://{u['id']}@{a}:{i['port']}?{urlencode(q)}#{quote(label(u)+'-'+n+'-'+str(i['port']))}"
def export(c,a,who=None,qr=False,show=False):
    save_address(a)
    for i in inbounds(c):
        for u in clients(i):
            if who is not None and label(u)!=who: continue
            nm=name(label(u)); v=link(i,u,a); f=D/f'{nm}--{network(i)}--{i["port"]}.txt'; f.write_text(v+'\n'); f.chmod(0o600)
            if shutil.which('qrencode'):
                p=f.with_suffix('.png'); run('qrencode','-s','8','-o',str(p),v); p.chmod(0o600)
                if qr: run('qrencode','-t','ansiutf8',v)
            print('Saved:',f)
            if show: print(v)
def firewall(n,enabled):
    if enabled:
        if shutil.which('ufw'): run('ufw','allow',f'{n}/tcp')
        else: print('Warning: UFW not installed')
    print(f'Allow TCP {n} in hosting firewall if applicable.')
def pathmode(p,m):
    p=p or '/'+secrets.token_hex(8)
    if not re.fullmatch(r'/[A-Za-z0-9/_-]*',p): fail('Invalid XHTTP path')
    return {'path':p,'mode':m}
def make(n,p,s,u,private,short,path,mode):
    cl={'id':u[1],'email':u[0]}; st={'network':n,'security':'reality','realitySettings':{'show':False,'target':s+':443','xver':0,'serverNames':[s],'privateKey':private,'shortIds':[short]}}
    if n=='raw': cl['flow']='xtls-rprx-vision'
    else: st['xhttpSettings']=pathmode(path,mode)
    return {'tag':f'vless-reality-{n}-{p}','listen':'0.0.0.0','port':p,'protocol':'vless','settings':{'clients':[cl],'decryption':'none'},'streamSettings':st}
def deps():
    pkgs=['curl','openssl','unzip','qrencode','ca-certificates','iproute2']
    missing=[p for p in pkgs if subprocess.run(['dpkg-query','-W','-f=${db:Status-Status}',p],capture_output=True,text=True).stdout!='installed']
    if missing:
        run('apt-get','-o','Acquire::Retries=1','-o','Acquire::http::Timeout=20','update',timeout=300)
        run('apt-get','-y','-o','DPkg::Lock::Timeout=30','install',*missing,timeout=300)
def install_core():
    if P(xray()).exists(): return
    with tempfile.TemporaryDirectory() as d:
        f=P(d)/'install.sh'; run('curl','-fsSL','--connect-timeout','10','--max-time','120','https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh','-o',str(f))
        run('bash',str(f),'install')
def common(p):
    p.add_argument('--path'); p.add_argument('--mode',choices=['auto','packet-up','stream-up','stream-one'],default='auto'); p.add_argument('--ufw',action='store_true')
parser=argparse.ArgumentParser(); sub=parser.add_subparsers(dest='cmd',required=True)
p=sub.add_parser('install'); p.add_argument('--transport',choices=['raw','xhttp','both'],default='both'); p.add_argument('--address'); p.add_argument('--sni',default='www.microsoft.com'); p.add_argument('--raw-port',type=int,default=443); p.add_argument('--xhttp-port',type=int,default=8443); p.add_argument('--name',default='android'); common(p)
p=sub.add_parser('add-xhttp'); p.add_argument('--port',type=int,default=8443); p.add_argument('--sni'); p.add_argument('--address'); common(p)
p=sub.add_parser('add-user'); p.add_argument('name'); p.add_argument('--address')
p=sub.add_parser('remove-user'); p.add_argument('name'); p.add_argument('--yes',action='store_true')
p=sub.add_parser('links'); p.add_argument('name'); p.add_argument('--address'); p.add_argument('--qr',action='store_true')
sub.add_parser('list-users'); sub.add_parser('status'); sub.add_parser('check'); p=sub.add_parser('logs'); p.add_argument('--follow',action='store_true')
a=parser.parse_args()
def main():
    if a.cmd=='logs': run('journalctl','-u','xray','-n','50','--no-pager',*(['-f'] if a.follow else [])); return
    if a.cmd=='status': subprocess.run(['systemctl','status','xray','--no-pager']); run('ss','-ltnp'); return
    if a.cmd=='install':
        if C.exists() and C.read_text().strip() not in ('','{}'): fail('Existing configuration found; use add-xhttp or add-user instead.')
        osinfo=P('/etc/os-release').read_text()
        if not re.search(r'^ID="?(ubuntu|debian)"?$',osinfo,re.M): fail('Ubuntu or Debian required')
        deps(); addr=a.address or output('curl','-4fsS','--max-time','10','https://api.ipify.org'); host(addr); name(a.name); tls(a.sni)
        transports=['raw','xhttp'] if a.transport=='both' else [a.transport]; ports=[a.raw_port if n=='raw' else a.xhttp_port for n in transports]
        if len(set(ports))!=len(ports): fail('Ports must be distinct')
        for p in ports: available(p)
        install_core(); private,_=keys(); short=secrets.token_hex(8); u=(a.name,str(uuid.uuid4()))
        c={'log':{'loglevel':'warning'},'inbounds':[make(n,p,a.sni,u,private,short,a.path,a.mode) for n,p in zip(transports,ports)],'outbounds':[{'protocol':'freedom','tag':'direct'}]}
        apply(c, fresh=True); run('systemctl','enable','xray'); export(c,addr,show=True)
        for p in ports: firewall(p,a.ufw)
        return
    c=read(); ins=inbounds(c)
    if not ins: fail('No supported REALITY inbounds')
    if a.cmd=='check': run(xray(),'run','-test','-format=json','-config',str(C)); return
    if a.cmd=='list-users':
        print('USERNAME\tTRANSPORT/PORT')
        for nm in users(c): print(nm+'\t'+', '.join(f'{network(i)}/{i["port"]}' for i in ins if any(label(u)==nm for u in clients(i))))
    elif a.cmd=='links':
        if a.name not in users(c): fail('Unknown user')
        export(c,address(a.address),a.name,a.qr,True)
    elif a.cmd=='add-user':
        nm=name(a.name); addr=address(a.address)
        if nm in users(c): fail('Username already exists')
        uid=str(uuid.uuid4())
        for i in ins:
            u={'id':uid,'email':nm}
            if network(i)=='raw': u['flow']='xtls-rprx-vision'
            clients(i).append(u)
            link(i,u,addr) # check export before committing
        apply(c); export(c,addr,nm,show=True)
    elif a.cmd=='remove-user':
        nm=a.name
        if nm not in users(c): fail('Unknown user')
        if not a.yes: fail('Removal revokes all matching accounts. Repeat with --yes.')
        for i in ins: i['settings']['clients']=[u for u in clients(i) if label(u)!=nm]
        apply(c)
        # Delete only files whose VLESS UUID is no longer present in any inbound.
        remaining={u['id'] for i in ins for u in clients(i)}
        for f in D.glob('*.txt'):
            try:
                v=next((l.strip() for l in f.read_text().splitlines() if l.strip().startswith('vless://')),None)
                if v and urlsplit(v).username not in remaining:
                    # Limit cleanup to removed user's actual UUIDs (recorded before mutation).
                    if urlsplit(v).username in removed_ids: f.unlink(); f.with_suffix('.png').unlink(missing_ok=True)
            except (ValueError,OSError): pass
        print('Removed:',nm,'(historical backups may still contain credentials)')
    elif a.cmd=='add-xhttp':
        available(a.port)
        if any(i.get('port')==a.port for i in c['inbounds']): fail('Port already configured')
        src=next((i for i in ins if network(i)=='raw'),ins[0]); addr=address(a.address); new=copy.deepcopy(src); new['port']=a.port; new['tag']=f'vless-reality-xhttp-{a.port}'; new['settings'].pop('fallbacks',None)
        for u in clients(new): u.pop('flow',None)
        st=new['streamSettings']; st.pop('rawSettings',None); st.pop('tcpSettings',None); st['network']='xhttp'; st['xhttpSettings']=pathmode(a.path,a.mode)
        if a.sni: tls(a.sni); r=reality(new); r.pop('dest',None); r['target']=a.sni+':443'; r['serverNames']=[a.sni]
        for u in clients(new): link(new,u,addr)
        c['inbounds'].append(new); apply(c); export({'inbounds':[new]},addr,show=True); firewall(a.port,a.ufw)
try:
    with open('/run/lock/xray-manager.lock','w') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        removed_ids={u['id'] for i in inbounds(read()) for u in clients(i) if label(u)==a.name} if a.cmd=='remove-user' else set()
        main()
except (Exception,KeyboardInterrupt) as e:
    print('ERROR:',e,file=sys.stderr); sys.exit(1)
PY
