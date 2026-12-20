"""Linux-only diagnostic. Args: Aurora checkout with applied patch, wrk executable, result directory."""
import http.client,json,os,re,signal,socket,subprocess,sys,time
from pathlib import Path
src,wrk,out=[Path(x).resolve() for x in sys.argv[1:]]
out.mkdir(exist_ok=True,parents=True)
sys.path.insert(0,str(src/'benchmarks'))
from compare_admission import listener_pollsets,reap
def ticks(pid):
    d={}
    for task in (Path('/proc')/str(pid)/'task').iterdir():
        try: q=(task/'stat').read_text().rsplit(')',1)[1].split()
        except FileNotFoundError:continue
        d[int(task.name)]=int(q[11])+int(q[12])
    return d
expected=None
with (out/'placement.jsonl').open('x') as table:
    for block in range(6):
        order=[1,2,4]; order=order[block%3:]+order[:block%3]
        for position,workers in enumerate(order):
            stem=f'{block}-{workers}';addr=('127.0.0.1',8080)
            with socket.socket() as g:
                g.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);g.bind(addr)
            with (out/(stem+'-server.log')).open('wb') as log:
                p=subprocess.Popen(['taskset','-c','3,4,5,6',str(src/'benchmarks/aurora_benchmark'),f'--workers={workers}','--in-flight=0'],stdout=log,stderr=subprocess.STDOUT)
                try:
                    for _ in range(200):
                        if p.poll() is not None:raise RuntimeError('server exited')
                        try:
                            c=http.client.HTTPConnection(*addr,timeout=1);c.request('GET','/json');resp=c.getresponse();body=resp.read();tid=resp.getheader('X-Probe-Tid');c.close()
                        except (ConnectionRefusedError,ConnectionResetError):
                            time.sleep(.025);continue
                        if resp.status!=200 or json.loads(body)!={'message':'Hello, World!'} or not tid or not tid.isdigit():raise RuntimeError((resp.status,body,tid))
                        break
                    else:raise RuntimeError('not ready')
                    if expected is None:expected=body
                    if body!=expected:raise RuntimeError('response encoding changed')
                    pre=listener_pollsets(p.pid,8080); phases={}
                    for label,duration in [('warm',1),('measure',2)]:
                        start=ticks(p.pid);t0=time.monotonic_ns()
                        cmd=['taskset','-c','1,2',str(wrk),'-t2','-c32',f'-d{duration}s','--latency','-s',str(Path(__file__).with_name('thread.lua').resolve()),'http://127.0.0.1:8080/json','--',expected.decode()]
                        r=subprocess.run(cmd,capture_output=True,text=True,timeout=15);t1=time.monotonic_ns();end=ticks(p.pid)
                        raw=r.stdout+r.stderr;(out/(stem+'-'+label+'.log')).write_text(raw);ln=re.findall(r'^TOTAL (.+)$',raw,re.M)
                        if r.returncode or len(ln)!=1:raise RuntimeError(raw)
                        v=list(map(int,ln[0].split())); counts={int(k):int(q) for k,q in re.findall(r'^TID (\d+) (\d+)$',raw,re.M)}
                        if len(v)!=13 or not v[1] or v[1]!=v[2] or sum(counts.values())!=v[1] or any(v[3:9]) or not counts.keys()<=start.keys()&end.keys():raise RuntimeError((v,counts,start,end))
                        phases[label]=dict(duration_us=v[0],requests=v[1],checked=v[2],errors=v[3:9],counts=counts,p50_us=v[9],p95_us=v[10],p99_us=v[11],p999_us=v[12],wall_ns=t1-t0,ticks={t:end[t]-start[t] for t in end.keys()&start.keys()})
                    post=listener_pollsets(p.pid,8080)
                finally:
                    if p.poll() is None:p.send_signal(signal.SIGINT)
                    reap(p)
                print(json.dumps(dict(block=block,position=position,workers=workers,pre=pre,post=post,phases=phases,exit=p.returncode)),file=table,flush=True)
