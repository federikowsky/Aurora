"""Checked loopback thread D-GC measurements; args: base, candidate, output dir."""
import http.client,json,re,signal,socket,subprocess,sys,time
from pathlib import Path
bins=[Path(x).resolve() for x in sys.argv[1:3]]; out=Path(sys.argv[3])
out.mkdir(parents=True,exist_ok=True)
with (out/'allocation.jsonl').open('x') as table:
    for block in range(5):
      for label in ('AB' if block%2==0 else 'BA'):
        binary=bins[label=='B']
        with socket.socket() as guard:guard.bind(('127.0.0.1',0));port=guard.getsockname()[1]
        p=subprocess.Popen(['taskset','-c','3',str(binary),str(port),'--DRT-gcopt=profile:1'],stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
        c=http.client.HTTPConnection('127.0.0.1',port, timeout=3)
        try:
            for _ in range(200):
                try:c.connect();break
                except ConnectionRefusedError:
                    if p.poll() is not None:raise RuntimeError('exited before bind')
                    time.sleep(.015)
            else:raise TimeoutError('no bind')
            address=c.sock.getsockname()
            for _ in range(256+4096+1):
                c.request('GET','/sample');r=c.getresponse()
                if r.status!=200 or r.read()!=b'ok' or c.sock is None or c.sock.getsockname()!=address:raise RuntimeError('wrong/reconnected')
            c.close();p.send_signal(signal.SIGINT);raw=p.communicate(timeout=6)[0].decode()
            (out/f'{block}-{label}.log').write_text(raw)
            row=re.findall(r'^RESULT (\d+) (\d+) (\d+) (\d+) (\d+) (\d+)$',raw,re.M)
            if p.returncode or len(row)!=1:raise RuntimeError(raw)
            checked,n,b,collections,owner_bytes,tid=map(int,row[0])
            print(json.dumps(dict(block=block,stage=label,checked=checked,operations=n,serving_bytes=b,collections=collections,owner_bytes=owner_bytes,serving_tid=tid,exit=p.returncode)),file=table,flush=True)
        finally:
            c.close()
            if p.poll() is None:p.kill();p.wait()
