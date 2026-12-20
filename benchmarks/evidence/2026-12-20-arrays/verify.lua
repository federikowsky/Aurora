local threads = {}
function setup(t) table.insert(threads, t) end
function init(args)
  checked, wrong, expected = 0, 0, "ok"
  local n = tonumber(args[1])
  if n then
    local items, sum = {}, 0
    for i = 1, n do items[i] = tostring(i-8); sum = sum + i*(i-8) end
    wrk.method = "POST"
    wrk.body = "[" .. table.concat(items, ",") .. "]"
    wrk.headers["Content-Type"] = "application/json"
    expected = string.format("%d:%d", n, sum)
  end
end
function response(status, _, body)
  checked = checked + 1
  if status ~= 200 or body ~= expected then wrong = wrong + 1 end
end
function done(s, lat, _)
  local c,w = 0,0
  for _,t in ipairs(threads) do c=c+t:get("checked"); w=w+t:get("wrong") end
  local e = s.errors
  io.write(string.format("ROW %d %d %d %d %d %d %d %d %d %d %d %d %d\n",
    s.duration, s.requests, c, w, e.connect, e.read, e.write, e.status, e.timeout,
    lat:percentile(50), lat:percentile(95), lat:percentile(99), lat:percentile(99.9)))
end
