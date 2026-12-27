"""Checked loopback A1/B/A2 on canonical servers. Args: Aurora path, base, candidate, wrk, output."""
import hashlib,http.client,json,os,re,signal,socket,subprocess,sys,time
from pathlib import Path
src,base,cand,wrk,out=[Path(x).resolve() for x in sys.argv[1:6]]
churn_run=len(sys.argv)>6 and sys.argv[6]=="churn"
sys.path.insert(0,str(src/'benchmarks')); from compare_admission import listener_pollsets, reap
out.mkdir(parents=True,exist_ok=True)
lua=Path(__file__).with_name('checked.lua')
orders=[('A1','B','A2'),('B','A2','A1'),('A2','A1','B')]
routes={'plain':('/','Hello, World!'),'json':('/json','{"message":"Hello, World!"}'),'echo':('/echo','e'*1024)}
if churn_run: routes={'keep':('/','Hello, World!'),'churn':('/','Hello, World!')}
meta=dict(mode="keep32-vs-close1" if churn_run else "canonical",binaries={str(p):hashlib.sha256(p.read_bytes()).hexdigest() for p in (base,cand,wrk,lua)},server_cpus=[3],client_cpus=[1,2],server_workers=1,client_threads=2,connections=32,warm_s=1,measure_s=2,blocks=5)
(out/'identity.json').write_text(json.dumps(meta,indent=2))
with (out/'results.jsonl').open('x') as table:
 for block in range(5):
  for key,(route,expected) in routes.items():
   for label in orders[block%3]:
    binary=cand if label=='B' else base
    with socket.socket() as g:g.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);g.bind(('127.0.0.1',8080))
    stem=f'{block}-{key}-{label}'
    with (out/(stem+'-server.log')).open('wb') as log:
     command=['taskset','-c','3',str(binary),'--workers=1','--in-flight=0']
     p=subprocess.Popen(command,stdout=log,stderr=subprocess.STDOUT); phases={}
     try:
      for _ in range(240):
       if p.poll() is not None:raise RuntimeError('server exited')
       c=http.client.HTTPConnection('127.0.0.1',8080,timeout=2)
       try:
        body=expected if key=='echo' else None;c.request('POST' if body else 'GET',route,body=body);r=c.getresponse();b=r.read()
        if r.status!=200:raise RuntimeError((r.status,b))
        if key=='json':
         if json.loads(b)!={'message':'Hello, World!'}:raise RuntimeError(b)
        elif b!=expected.encode():raise RuntimeError(b)
        target=b.decode();break
       except ConnectionRefusedError:time.sleep(.015)
       finally:c.close()
      else:raise TimeoutError('not ready')
      pollsets=listener_pollsets(p.pid,8080)
      for phase,duration in (('warm',1),('measure',2)):
       cmd=['taskset','-c','1,2',str(wrk),'-t2','-c32',f'-d{duration}s','--latency','-s',str(lua),f'http://127.0.0.1:8080{route}','--',target,key]
       if key=='churn':
        cmd[2]='1';cmd[4:6]=['-t1','-c1'];cmd[6:6]=['-H','Connection: close']
       proc=subprocess.run(cmd,capture_output=True,text=True,timeout=10)
       raw=proc.stdout+proc.stderr;(out/f'{stem}-{phase}.log').write_text(raw)
       v=list(map(int,re.search(r'^TOTAL (.+)$',raw,re.M)[1].split()))
       if proc.returncode or len(v)!=13 or not v[1] or v[1]!=v[2] or any(v[3:9]):raise RuntimeError((v,raw))
       phases[phase]=dict(duration_us=v[0],requests=v[1],checked=v[2],errors=v[3:9],p50_us=v[9],p95_us=v[10],p99_us=v[11],p999_us=v[12])
     finally:
      if p.poll() is None:p.send_signal(signal.SIGINT)
      use=reap(p)
    print(json.dumps(dict(block=block,stage=label,route=route,scenario=key if churn_run else route,phases=phases,pollsets=pollsets,exit=p.returncode,rss_kib=use.ru_maxrss,cpu_s=use.ru_utime+use.ru_stime)),file=table,flush=True)
