"""Loopback A=2, B=1 atop a pre-initialized one-thread third-party vibe pool."""
import argparse, http.client, json, os, re, socket, subprocess, sys, tempfile, time
from pathlib import Path
src=Path(sys.argv[1]).resolve() / 'benchmarks'
sys.path.insert(0,str(src))
from compare_admission import listener_pollsets
def fdmap(p): return {f.name: os.readlink(f) for f in (Path('/proc')/str(p)/'fd').iterdir() if f.exists() or f.is_symlink()}
def reserve():
    s=socket.socket();s.bind(("127.0.0.1",0));return s
def wait(check,process,desc):
    until=time.monotonic()+7
    while time.monotonic()<until:
        if process.poll() is not None: raise RuntimeError(f"server exited before {desc}: {process.returncode}")
        try:
            if check():return
        except ConnectionRefusedError:pass
        time.sleep(.015)
    raise RuntimeError("timeout "+desc)
def get(port,label,keep=False):
    c=http.client.HTTPConnection('127.0.0.1',port,timeout=2)
    try:
        c.request('GET','/',headers={} if keep else {'Connection':'close'})
        r=c.getresponse();b=r.read().decode()
        if r.status!=200 or not re.fullmatch(label+r':\d+',b):raise RuntimeError((r.status,b))
        return c if keep else int(b.split(':')[1])
    finally:
        if not keep:c.close()
def stop(port):
    c=socket.create_connection(('127.0.0.1',port),timeout=2)
    c.sendall(b'GET /stop HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n');c.close()
def run(binary,hold,retry):
  with tempfile.TemporaryDirectory() as td,reserve() as a,reserve() as b:
    d=Path(td);pa=a.getsockname()[1];pb=b.getsockname()[1]
    if retry:a.listen()
    else:a.close()
    b.close()
    row=dict(binary=str(binary),hold=hold,retry=retry); held=None
    with (d/'log').open('wb') as log:
      p=subprocess.Popen([str(binary),str(pa),str(pb),td]+(['retry'] if retry else []),stdout=log,stderr=subprocess.STDOUT)
      try:
        wait(lambda:get(pb,"B"),p,"B ready")
        if retry:
            wait(lambda:(d/'bind-error').is_file(),p,"A bind failure")
            row["failed_bind"]=f"127.0.0.1:{pa}" in (d/"bind-error").read_text()
            if not row['failed_bind']:raise RuntimeError("missing failing endpoint")
            a.close();(d/'retry').touch()
        wait(lambda:get(pa,"A"),p,"A ready")
        row["pollsets"]=[listener_pollsets(p.pid,port) for port in (pa,pb)]
        row["tids"]=[sorted(set(get(port,label) for _ in range(32))) for port,label in ((pa,"A"),(pb,"B"))]
        if hold:held=get(pa,"A",True)
        t=time.monotonic();stop(pa);wait(lambda:(d/'A').exists(),p,"A stop")
        row['stop_ms']=round((time.monotonic()-t)*1000,3)
        row['A_after']=listener_pollsets(p.pid,pa);row['B_after']=get(pb,"B")
        if held:
            # Give an already granted idle connection a normal next request. The
            # stopped instance must not deliver another successful application reply.
            try:
                held.sock.settimeout(.75);held.request('GET','/',headers={'Connection':'close'})
                r=held.getresponse();row['retired_peer']='response '+str(r.status);r.read()
            except (TimeoutError,socket.timeout):row['retired_peer']='timeout'
            except (OSError,http.client.RemoteDisconnected):row['retired_peer']='closed'
            finally:held.close()
        stop(pb);p.wait(timeout=7)
        row["exit"]=p.returncode
      except Exception as e:row['error']=str(e)
      finally:
        if held:held.close()
        if p.poll() is None:p.kill();p.wait();row['killed']=True
    row['log']=(d/'log').read_text(errors='replace');return row
if __name__=="__main__":
    for tag in sys.argv[2:]:
        b=Path(tag).resolve()
        for retry,hold in ((False,False),(True,False),(True,True)):
            row=run(b,hold,retry);print(json.dumps(row),flush=True)
