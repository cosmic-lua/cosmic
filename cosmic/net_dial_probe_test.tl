--- A probe of how a refused connect wakes a poll; never to land.
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local raw = require("internal.cosmic.socket")

Test.policy{ loopback = { "127.0.0.1" } }

local function probe(host: string, mask: integer, turns: integer): string
  local closed = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(closed.address.port)
  assert(closed:close())
  local at_once, woken, late, never = 0, 0, 0, 0
  local slowest = 0
  local words: mut {string: integer} = {}
  for _ = 1, turns do
    local socket, why = raw.start(Net.tcp(host, port))
    if socket == nil then
      at_once = at_once + 1
      words[why] = (words[why] or 0) + 1
    else
      local began = Clock.monotonic_ns()
      local had = assert(sys.poll({ socket:fd() }, { mask }, 300))
      local took = Clock.monotonic_ns() - began
      slowest = math.max(slowest, took)
      if (had[1] or 0) == 0 then
        local again = assert(sys.poll({ socket:fd() }, { mask }, 0))
        if (again[1] or 0) ~= 0 then late = late + 1 else never = never + 1 end
      elseif took >= Clock.ms(290) then
        late = late + 1
      else
        woken = woken + 1
      end
      local _, refused = raw.connected(socket:fd())
      local then_why = "then " .. tostring(refused)
      words[then_why] = (words[then_why] or 0) + 1
      local _, _ = socket:close()
    end
  end
  local said: mut {string} = {}
  for word, count in pairs(words) do said[#said + 1] = word .. "=" .. tostring(count) end
  return ("%s mask %d: at once %d, woken %d, late %d, never %d, slowest %d us [%s]"):format(host, mask, at_once, woken,
    late, never, slowest // 1000, table.concat(said, ", "))
end

local function test_probe()
  local out: mut {string} = {}
  for _, mask in ipairs({ sys.POLLOUT, sys.POLLOUT | sys.POLLIN, sys.POLLIN }) do
    for _, host in ipairs({ "::1", "127.0.0.1" }) do
      out[#out + 1] = probe(host, mask, 2000)
    end
  end
  assert(false, table.concat(out, "\n"))
end
