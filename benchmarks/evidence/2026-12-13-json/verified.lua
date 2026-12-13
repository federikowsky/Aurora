local threads={}
function setup(thread) table.insert(threads,thread) end
function init(args)
 checked=0; wrong=0
 local mode=args[1]
 want="ok"
 if mode=="mapped" then
  wrk.method="POST"; wrk.body='{"name":"coffee","count":42}'
  wrk.headers["Content-Type"]="application/json"; want="42"
 end
end
function response(status,headers,body)
 checked=checked+1
 if status~=200 or body~=want then wrong=wrong+1 end
end
function done(summary,lat,requests)
 local c=0; local w=0
 for _,t in ipairs(threads) do c=c+t:get("checked");w=w+t:get("wrong") end
 io.write(string.format("checked=%d wrong=%d\n",c,w))
 io.write(string.format("p50_us=%d p95_us=%d p99_us=%d p999_us=%d\n",lat:percentile(50),lat:percentile(95),lat:percentile(99),lat:percentile(99.9)))
end
