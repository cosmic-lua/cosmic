--- The two-way tunnel of the proxies (internal/cosmic/tunnel.tl), between loopback connections.

local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local Tunnel = require("internal.cosmic.tunnel")

Test.policy{ loopback = { "127.0.0.1" } }

local WAIT <const> = Clock.seconds(20)

--- The two ends of one loopback connection.
local function ends(): Net.Conn, Net.Conn
  local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local outer = assert(Net.connect(listener.address, { timeout_ns = WAIT }))
  local inner = assert(listener:accept())
  outer:set_timeout(WAIT)
  return outer, inner
end

--- What `conn` sends until it ends, or until it holds `want`.
local function read_until(conn: Net.Conn, want?: string): string
  local got = ""
  while want == nil or got:find(want, 1, true) == nil do
    local data, _ = conn:read(4096)
    if data == nil or data == false then break end
    got = got .. data
  end
  return got
end

--- Runs `drive` on the outer ends of a tunnel whose first side has sent "first " already and is passed through
--- `filter`; returns why it ended, both its connections closed by then.
local function tunnelled(idle_ns: integer, filter: Tunnel.Filter?, drive: function(near: Net.Conn, far: Net.Conn)): string
  local ended = ""
  Poll.run(function()
    local near, near_inner = ends()
    local far, far_inner = ends()
    local tunnel = Poll.spawn(function()
      ended = Tunnel.run({ conn = near_inner, name = "from near", first = "first ", filter = filter },
        { conn = far_inner, name = "from far" }, idle_ns)
    end)
    drive(near, far)
    assert(tunnel:join(WAIT))
    -- Both are closed: what each end reads next is no timeout.
    for _, conn in ipairs({ near, far }) do
      local data, why = conn:read(16)
      assert(data == false or (data == nil and why.kind ~= "timeout"), tostring(why))
      local _, _ = conn:close()
    end
  end)
  return ended
end

--- A side that ends what it sends still hears the other.
local function test_each_side_ends_apart()
  local why = tunnelled(WAIT, nil, function(near: Net.Conn, far: Net.Conn)
    assert(near:write("up"))
    assert(near:shutdown("write"))
    assert(read_until(far) == "first up")
    assert(far:write("down"))
    assert(far:shutdown("write"))
    assert(read_until(near) == "down")
  end)
  assert(why == Tunnel.ENDED, why)
end

local function test_no_byte_either_way_ends_it()
  local why = tunnelled(Clock.ms(50), nil, function(_: Net.Conn, far: Net.Conn)
    assert(read_until(far) == "first ")
  end)
  assert(why == "idle for 50 milliseconds", why)
end

--- A filter that holds bytes gives them up as its side ends.
local function test_a_filter_holds_until_the_end()
  local held = ""
  local filter: Tunnel.Filter = {
    feed = function(data: string): string?, string
      held = held .. data
      if held:find("bad", 1, true) ~= nil then return nil, "bad bytes" end
      return "", ""
    end,
    ended = function(): string?, string
      if held == "" then return nil, "nothing held" end
      return "<" .. held .. ">", ""
    end,
  }
  local why = tunnelled(WAIT, filter, function(near: Net.Conn, far: Net.Conn)
    assert(near:write("up"))
    assert(near:shutdown("write"))
    assert(read_until(far) == "<first up>")
    assert(far:shutdown("write"))
  end)
  assert(why == Tunnel.ENDED, why)
  held = ""
  why = tunnelled(WAIT, filter, function(near: Net.Conn, far: Net.Conn)
    assert(near:write("bad"))
    assert(read_until(far) == "")
  end)
  assert(why == "bad bytes", why)
end

--- A filter's deadline ends the tunnel, though the other way still moves bytes, and none does once it is 0.
local function test_a_filter_has_a_deadline()
  local deadline = Clock.monotonic_ns() + Clock.ms(100)
  local filter: Tunnel.Filter = {
    feed = function(_: string): string?, string
      return if deadline == 0 then "passed" else "" end, ""
    end,
    deadline = function(): integer return deadline end,
    late = function(): string return "too late" end,
  }
  local why = tunnelled(WAIT, filter, function(near: Net.Conn, far: Net.Conn)
    assert(far:write("down"))
    assert(read_until(near) == "down")
    assert(read_until(far) == "")
  end)
  assert(why == "too late", why)
  deadline = 0
  why = tunnelled(Clock.ms(50), filter, function(_: Net.Conn, far: Net.Conn)
    assert(read_until(far) == "passed")
  end)
  assert(why == "idle for 50 milliseconds", why)
end
