local threads = {}
function setup(t) table.insert(threads,t) end
function init(args)
  checked,wrong,expected=0,0,args[1]
  if args[2]=="echo" then wrk.method="POST"; wrk.body=expected end
end
function response(status,headers,body)
  checked=checked+1
  if status~=200 or body~=expected then wrong=wrong+1 end
end
function done(s,lat,requests)
  local c,w=0,0
  for _,t in ipairs(threads) do c=c+t:get("checked");w=w+t:get("wrong") end
  local e=s.errors
  io.write(string.format("TOTAL %d %d %d %d %d %d %d %d %d %d %d %d %d\n",
    s.duration,s.requests,c,w,e.connect,e.read,e.write,e.status,e.timeout,
    lat:percentile(50),lat:percentile(95),lat:percentile(99),lat:percentile(99.9)))
end
