--- A probe of how a refused connect wakes a poll; never to land.
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local raw = require("internal.cosmic.socket")

Test.policy{ loopback = { "127.0.0.1" } }

--- One long wait for each refused connect, or 100 ms waits: how many
--- took over 500 ms, and the slowest.
local function loaded(which: integer)
  local host = if which % 2 == 0 then "::1" else "127.0.0.1" end
  local slice = if which % 4 < 2 then 3000 else 100 end
  local closed = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(closed.address.port)
  assert(closed:close())
  local until_ns = Clock.monotonic_ns() + Clock.seconds(17)
  local turns, late, slowest = 0, 0, 0
  local out: mut {string} = {}
  while Clock.monotonic_ns() < until_ns do
    turns = turns + 1
    local socket = assert(raw.start(Net.tcp(host, port)))
    local began = Clock.monotonic_ns()
    local looks = 0
    while true do
      looks = looks + 1
      local had = assert(sys.poll({ socket:fd() }, { sys.POLLOUT }, slice))
      if (had[1] or 0) ~= 0 or Clock.monotonic_ns() - began > Clock.seconds(6) then break end
    end
    local took = (Clock.monotonic_ns() - began) // 1000000
    slowest = math.max(slowest, took)
    if took > 500 then
      late = late + 1
      out[#out + 1] = tostring(took) .. " ms in " .. tostring(looks) .. " looks"
    end
    local _, _ = socket:close()
  end
  assert(false, ("mask %s slice %d: %d turns, %d late, slowest %d ms; %s"):format(host, slice, turns, late, slowest, table.concat(out, ", ")))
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
local function test_probe_12() loaded(12) end
local function test_probe_13() loaded(13) end
local function test_probe_14() loaded(14) end
local function test_probe_15() loaded(15) end
local function test_probe_16() loaded(16) end
local function test_probe_17() loaded(17) end
local function test_probe_18() loaded(18) end
local function test_probe_19() loaded(19) end
local function test_probe_20() loaded(20) end
local function test_probe_21() loaded(21) end
local function test_probe_22() loaded(22) end
local function test_probe_23() loaded(23) end
local function test_probe_24() loaded(24) end
local function test_probe_25() loaded(25) end
local function test_probe_26() loaded(26) end
local function test_probe_27() loaded(27) end
local function test_probe_28() loaded(28) end
local function test_probe_29() loaded(29) end
local function test_probe_30() loaded(30) end
local function test_probe_31() loaded(31) end
local function test_probe_32() loaded(32) end
local function test_probe_33() loaded(33) end
local function test_probe_34() loaded(34) end
local function test_probe_35() loaded(35) end
local function test_probe_36() loaded(36) end
local function test_probe_37() loaded(37) end
local function test_probe_38() loaded(38) end
local function test_probe_39() loaded(39) end
local function test_probe_40() loaded(40) end
local function test_probe_41() loaded(41) end
local function test_probe_42() loaded(42) end
local function test_probe_43() loaded(43) end
local function test_probe_44() loaded(44) end
local function test_probe_45() loaded(45) end
local function test_probe_46() loaded(46) end
local function test_probe_47() loaded(47) end
