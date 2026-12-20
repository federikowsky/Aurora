local clients = {}
function setup(t) table.insert(clients,t) end
function init(args) hist,wrong,checked,expected = {},0,0,args[1] end
function response(status,headers,body)
  checked=checked+1
  local id=headers["X-Probe-Tid"] or headers["x-probe-tid"]
  if status~=200 or body~=expected or not id or not string.match(id,"^%d+$") then wrong=wrong+1; return end
  hist[id]=(hist[id] or 0)+1
end
function done(s,lat,_)
  local c,w,counts=0,0,{}
  for _,t in ipairs(clients) do
    c=c+t:get("checked");w=w+t:get("wrong")
    for tid,v in pairs(t:get("hist")) do counts[tid]=(counts[tid] or 0)+v end
  end
  for tid,v in pairs(counts) do io.write(string.format("TID %s %d\n",tid,v)) end
  local e=s.errors
  io.write(string.format("TOTAL %d %d %d %d %d %d %d %d %d %d %d %d %d\n",
    s.duration,s.requests,c,w,e.connect,e.read,e.write,e.status,e.timeout,
    lat:percentile(50),lat:percentile(95),lat:percentile(99),lat:percentile(99.9)))
end
