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

--- Probes with others at it beside.
local function loaded(which: integer)
  local out: mut {string} = {}
  local host = if which % 2 == 0 then "::1" else "127.0.0.1" end
  local until_ns = Clock.monotonic_ns() + Clock.seconds(40)
  while Clock.monotonic_ns() < until_ns do
    local said = probe(host, sys.POLLOUT, 2000)
    if said:find("late 0, never 0", 1, true) == nil or #out == 0 then out[#out + 1] = said end
  end
  assert(false, table.concat(out, "\n"))
end

local function test_probe_0() loaded(0) end
local function test_probe_1() loaded(1) end
local function test_probe_2() loaded(2) end
local function test_probe_3() loaded(3) end
local function test_probe_4() loaded(4) end
local function test_probe_5() loaded(5) end
local function test_probe_6() loaded(6) end
local function test_probe_7() loaded(7) end
local function test_probe_8() loaded(8) end
local function test_probe_9() loaded(9) end
local function test_probe_10() loaded(10) end
local function test_probe_11() loaded(11) end
