"""One legitimate in-flight HTTP handler remains suspended across two idle windows.
Compare before and during a requested graceful stop; validate response, return and process exit."""
import http.client,json,os,socket,subprocess,sys,tempfile,time
from pathlib import Path
src=Path(sys.argv[1]).resolve(); sys.path.insert(0,str(src/'tests/integration'))
base=Path(sys.argv[2]).resolve(); cand=Path(sys.argv[3]).resolve(); out=Path(sys.argv[4])
def wait(f,p):
    deadline=time.monotonic()+6
    while not f():
        if p.poll() is not None or time.monotonic()>deadline:raise RuntimeError('fixture readiness timeout')
        time.sleep(.005)
def good(port):
    c=http.client.HTTPConnection('127.0.0.1',port,timeout=2)
    try:
        try:c.request('GET','/',headers={'Connection':'close'});r=c.getresponse()
        except ConnectionRefusedError:return False
        return (r.status,r.read())==(200,b'ready')
    finally:c.close()
def ticks(p):
    stat=(Path('/proc')/str(p.pid)/'stat').read_text().rsplit(')',1)[1].split()
    return int(stat[11])+int(stat[12])
def window(p):
    before=ticks(p);start=time.monotonic_ns();time.sleep(.65);d=time.monotonic_ns()-start
    return {'ticks':ticks(p)-before,'ns':d}
with out.open('x') as table:
 for block in range(5):
  for workers in ((1,2) if block%2==0 else (2,1)):
   for stage in (('A1','B','A2'),('B','A2','A1'),('A2','A1','B'))[block%3]:
    binary=cand if stage=='B' else base
    with tempfile.TemporaryDirectory() as tmp,socket.socket() as g:
     root=Path(tmp);g.bind(('127.0.0.1',0));port=g.getsockname()[1];g.close()
     with (root/'log').open('wb') as l:
      p=subprocess.Popen(['taskset','-c','5,6',str(binary),str(port),str(workers),'retire-graceful',tmp],stdout=l,stderr=subprocess.STDOUT)
      c=http.client.HTTPConnection('127.0.0.1',port,timeout=3)
      try:
       wait(lambda:good(port),p);c.request('GET','/in-flight',headers={'Connection':'close'})
       wait(lambda:(root/'in-flight').exists(),p);idle=window(p)
       (root/'stop-first').touch();wait(lambda:(root/'draining').exists(),p);drain=window(p)
       t=time.monotonic_ns();(root/'release').touch();r=c.getresponse()
       if (r.status,r.read())!=(200,b'ready'):raise RuntimeError('incomplete response')
       wait(lambda:(root/'returned').exists(),p);release=time.monotonic_ns()-t
       (root/'restart').touch();wait(lambda:good(port),p);(root/'stop-second').touch()
       p.wait(timeout=6)
       if p.returncode!=0 or 'RETIRED 3' not in (root/'log').read_text():raise RuntimeError((root/'log').read_text())
       print(json.dumps(dict(block=block,stage=stage,workers=workers,idle=idle,drain=drain,release_to_return_ns=release,exit=p.returncode)),file=table,flush=True)
      finally:
       c.close()
       if p.poll() is None:p.kill();p.wait()
