--- What `cosmic tailscale` commands do that share a node
--- ([`cmd/cosmic/tailnet_run.tl`]), a proxy over a stand-in
--- for the tailnet here: names ending in `.ts.net` reach an echo server.

local Failure = require("cosmic.failure")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local NetProxy = require("cosmic.net.proxy")
local Router = require("cosmic.net.router")
local type Tailscale = require("cosmic.tailscale")
local bare = require("internal.build.bare")
local sys = require("cosmic.sys")
local tailnet = require("cmd.cosmic.tailnet")
local type pipe = require("internal.build.sandbox_connect")
local shared = require("cmd.cosmic.tailnet_run")
local unix_socket = require("internal.build.unix_socket")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- How long a test waits for what never fails to come.
local WAIT <const> = Clock.seconds(8)

--- Greets, as an ssh server does, then echoes.
local function far_side(conn: Net.Conn)
  if conn:write("hello\n") == nil then return end
  while true do
    local data, _ = conn:read(4096)
    if data == nil or data == false then return end
    if conn:write("re " .. data) == nil then return end
  end
end

--- A stand-in for the node.
local record Stand is Router.Node
end

--- A stand-in for a node a command starts.
local record Joined is shared.Joining
end

--- Runs `body` in a run, with a state whose socket is served; what
--- it dialed is in `dialed`.
local function with_node(tmp: string, body: function(state: string, dialed: {string}))
  unix_socket.skip_if_refused(tmp)
  local root = assert(Fs.absolute(tmp))
  local dialed: mut {string} = {}
  Net.with_loopback(far_side, function(far: integer)
    local near: Stand = {
      lookup = function(_: Stand, name: string): string?
        return if name:find("%.ts%.net$") ~= nil then "100.64.0.1" else nil end
      end,
      dial = function(_: Stand, _: string, port: integer): (Net.Conn) | (nil, Failure)
        local asked = tostring(port)
        dialed[#dialed + 1] = asked
        return Net.connect(Net.tcp("127.0.0.1", far), { timeout_ns = WAIT })
      end,
      suffix = function(_: Stand): string return "example.ts.net" end,
      whois = function(_: Stand, _: string, _at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
        return false
      end,
    }
    local listener = assert(shared.listen(root .. "/state"))
    local serving = Poll.spawn(function()
      while true do
        local conn, _ = listener:accept()
        if conn == nil then return end
        local _ = Poll.spawn(function()
          local held <close> = conn
          NetProxy.serve(held, { dial = Router.new({ Router.tailnet{ node = near } }):dialer() })
        end)
      end
    end)
    body(root .. "/state", dialed)
    assert(listener:close())
    assert(serving:join(WAIT))
  end)
end

local function test_connect_joins_input_and_output(tmp: string)
  with_node(tmp, function(state: string, dialed: {string})
    local said: mut {string} = {}
    local out: mut {string} = {}
    local sent = false
    local finished = false
    local io: pipe.Io = {
      getenv = function(_: string): string? return nil end,
      err = function(_: string) end,
      read = function(): string?, string
        if sent then return "", "" end
        sent = true
        return "ping", ""
      end,
      write = function(data: string): boolean, string
        out[#out + 1] = data
        return true, ""
      end,
      finish = function(): boolean, string
        finished = true
        return true, ""
      end,
    }
    local err = function(line: string) said[#said + 1] = line end
    assert(shared.connect(state, "hub.example.ts.net", 22, err, io) == 0, table.concat(said, "; "))
    assert(table.concat(out) == "hello\nre ping" and finished and dialed[1] == "22", table.concat(out))
    assert(shared.connect(state, "example.com", 22, err, io) == bare.undone)
    assert(said[1]!:find("example.com:22: example.com is no name of the tailnet", 1, true) ~= nil, said[1])
    assert(shared.connect(state .. "/none", "hub.example.ts.net", 22, err, io) == bare.undone)
    assert(said[2]!:find("start `cosmic tailscale proxy`", 1, true) ~= nil, said[2])
  end)
end

--- One process at a time holds a node: its socket is refused to a second,
--- and left by one that was killed it is taken.
local function test_the_socket_is_one_processes_alone(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local state = tmp .. "/state"
  assert(not shared.running(state))
  local listener = assert(shared.listen(state))
  assert(shared.running(state))
  assert((assert(Fs.stat(state)).mode & 0x1ff) == 448)
  assert((assert(Fs.stat(state .. "/proxy.sock")).mode & 0x1ff) == 384)
  local second, why = shared.listen(state)
  assert(second == nil and shared.taken(why!), tostring(why))
  -- Moved aside while it closes, so the file is left with no listener.
  assert(sys.rename(state .. "/proxy.sock", state .. "/aside"))
  assert(listener:close())
  assert(sys.rename(state .. "/aside", state .. "/proxy.sock"))
  local third = assert(shared.listen(state))
  assert(third:close())
  -- A holder is known before it has made its socket.
  local lock = assert(sys.open(state .. "/lock", sys.O_RDWR))
  assert(sys.flock(lock, "exclusive", 0))
  local fourth, early = shared.listen(state)
  assert(fourth == nil and shared.taken(early!), tostring(early))
  assert(sys.close(lock))
end

--- Nodes a test makes: each joins once `ready`, and fails where `broken`.
local record Farm
  mut ready: boolean
  mut broken: boolean
  mut made: integer
  mut closed: integer
end

local function maker(farm: Farm, far: integer): shared.Make
  return function(_: shared.Node, _: function(line: string)): shared.Joining
    farm.made = farm.made + 1
    local node: Joined = {
      lookup = function(_: Joined, name: string): string?
        return if name:find("%.ts%.net$") ~= nil then "100.64.0.1" elseif name == "nas.corp.test" then "192.168.1.5"
          elseif name == "192.0.2.1" then name else nil end
      end,
      dial = function(_: Joined, _: string, _: integer): (Net.Conn) | (nil, Failure)
        return Net.connect(Net.tcp("127.0.0.1", far), { timeout_ns = WAIT })
      end,
      up = function(_: Joined): (true) | (nil, Failure)
        while not farm.ready do
          if not Clock.sleep(Clock.ms(5)) then return nil, Failure.new("cancelled") end
        end
        if farm.broken then return nil, Failure.new("no such key") end
        return true
      end,
      close = function(_: Joined) farm.closed = farm.closed + 1 end,
      suffix = function(_: Joined): string return "example.ts.net" end,
      whois = function(_: Joined, _: string, _at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
        return false
      end,
    }
    return node
  end
end

--- What the far side greets with, reached through `hold`.
local function greeting(hold: shared.Held): string
  local conn <close> = assert(hold:reach("hub.example.ts.net", 22, WAIT))
  conn:set_timeout(WAIT)
  local data, why = conn:read(6)
  assert(data is string, tostring(why))
  return data
end

--- A second command waits for the first's node to join, goes through
--- it, and starts its own once the first has ended.
local function test_two_commands_share_a_node(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local farm: Farm = { ready = false, broken = false, made = 0, closed = 0 }
  Net.with_loopback(far_side, function(far: integer)
    local quiet = function(_: string) end
    local of: shared.Node = { hostname = "laptop", state = tmp .. "/state" }
    local first = shared.hold(of, quiet, maker(farm, far))
    local second = shared.hold(of, quiet, maker(farm, far))
    local a = Poll.spawn(function() assert(first:take(), first.why) end)
    while farm.made == 0 do assert(Clock.sleep(Clock.ms(1))) end
    local taken = false
    local b = Poll.spawn(function()
      assert(second:take(), second.why)
      taken = true
    end)
    local early, _ = b:join(Clock.ms(200))
    assert(early == nil and not taken and farm.made == 1, "it waits for the node to join")
    farm.ready = true
    assert(a:join(WAIT))
    assert(b:join(WAIT))
    assert(second.borrowed and not first.borrowed and farm.made == 1)
    assert(greeting(first) == "hello\n" and greeting(second) == "hello\n")
    local outside, why = second:reach("example.com", 80, WAIT)
    assert(outside == nil and tostring(why):find("nothing else is reached here", 1, true) ~= nil, tostring(why))
    local tunnel <close> = assert(second:reach("hub.example.ts.net", 22, WAIT))
    tunnel:set_timeout(WAIT)
    assert(tunnel:read(6) == "hello\n")
    first:close()
    assert(farm.closed == 1)
    local after, ended = tunnel:read(6)
    assert(not after is string and (ended == nil or ended.kind ~= "timeout"), "a tunnel ends with its node")
    -- Both ask at once, and one node is started for them.
    local also = Poll.spawn(function() assert(greeting(second) == "hello\n") end)
    assert(greeting(second) == "hello\n")
    assert(also:join(WAIT))
    assert(not second.borrowed and farm.made == 2, tostring(farm.made))
    second:close()
    assert(farm.closed == 2 and not shared.running(of.state!))
  end)
end

--- A command that shares a node learns that it has an exit node, though it
--- was started again with one meanwhile; once that process has ended too,
--- its own node leaves public hosts unreached, never sends them direct.
local function test_a_shared_exit_node_is_remembered(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local farm: Farm = { ready = true, broken = false, made = 0, closed = 0 }
  Net.with_loopback(far_side, function(far: integer)
    local quiet = function(_: string) end
    local of: shared.Node = { hostname = "laptop", state = tmp .. "/state" }
    local near = maker(farm, far)(of, quiet)
    local function holder(exit: boolean): function()
      local listener = assert(shared.listen(of.state!))
      local serving = Poll.spawn(function()
        while true do
          local conn, _ = listener:accept()
          if conn == nil then return end
          local _ = Poll.spawn(function()
            local held <close> = conn
            NetProxy.serve(held, { dial = Router.new({ Router.tailnet{ node = near, exit = exit } }):dialer() })
          end)
        end
      end)
      return function()
        assert(listener:close())
        assert(serving:join(WAIT))
      end
    end
    local direct: mut {string} = {}
    local stop = holder(false)
    local hold = shared.hold(of, quiet, maker(farm, far))
    assert(hold:take(), hold.why)
    local dial = NetProxy.or_direct(shared.way(hold), function(host: string, _: integer, _: integer): (Net.Conn) | (nil, Failure)
      direct[#direct + 1] = host
      return nil, Failure.new("direct")
    end)
    local _, _ = dial("example.com", 80, WAIT)
    assert(hold.borrowed and not hold.carried and #direct == 1)
    stop()
    stop = holder(true)
    assert(assert(dial("example.com", 80, WAIT)):close())
    assert(hold.borrowed and hold.carried and #direct == 1)
    -- Local by its address alone, so it is the machine's to reach.
    local _, _ = dial("nas.corp.test", 80, WAIT)
    assert(direct[2] == "nas.corp.test")
    stop()
    assert(greeting(hold) == "hello\n" and not hold.borrowed)
    local _, ended = dial("example.com", 80, WAIT)
    assert(ended!.message:find("has ended", 1, true) ~= nil and #direct == 2, tostring(ended))
    local _, _ = dial("localhost", 80, WAIT)
    assert(direct[3] == "localhost")
    hold:close()
  end)
end

local function test_a_node_that_cannot_join_is_told(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local farm: Farm = { ready = true, broken = true, made = 0, closed = 0 }
  Poll.run(function()
    local hold = shared.hold({ hostname = "laptop", state = tmp .. "/state" }, function(_: string)
    end, maker(farm, 1))
    assert(not hold:take() and hold.why == "no such key", hold.why)
    hold:close()
    assert(farm.closed == 1 and not shared.running(tmp .. "/state"))
  end)
end

--- Two connections under way as the node's holder ends, the second lost
--- after the first has found the node again: both are made.
local function test_a_dial_under_way_is_made_again(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local farm: Farm = { ready = true, broken = false, made = 0, closed = 0 }
  local state = tmp .. "/state"
  Net.with_loopback(far_side, function(far: integer)
    local holder = assert(shared.listen(state))
    local parked: mut {Net.Conn} = {}
    local serving = Poll.spawn(function()
      local probe = assert(holder:accept())
      assert(probe:read(3) == "\5\1\0")
      assert(probe:write("\5\0"))
      assert(probe:close())
      local asked = assert(holder:accept())
      assert(asked:read(20) == "CONNECT 192.0.2.1:9 ")
      assert(asked:write("HTTP/1.1 403 Forbidden\r\n\r\n"))
      assert(asked:close())
      for _ = 1, 2 do
        local conn = assert(holder:accept())
        parked[#parked + 1] = conn
      end
    end)
    local hold = shared.hold({ hostname = "laptop", state = state }, function(_: string) end, maker(farm, far))
    assert(hold:take() and hold.borrowed, hold.why)
    local a = Poll.spawn(function() assert(greeting(hold) == "hello\n") end)
    local b = Poll.spawn(function() assert(greeting(hold) == "hello\n") end)
    assert(serving:join(WAIT))
    assert(holder:close())
    assert(parked[1]!:close())
    -- Whichever was dropped has joined a node by the time the other is.
    while hold.borrowed do assert(Clock.sleep(Clock.ms(1))) end
    assert(parked[2]!:close())
    assert(a:join(WAIT))
    assert(b:join(WAIT))
    assert(farm.made == 1)
    hold:close()
  end)
end

--- A command waiting for another's node: cancelled, it ends; and where
--- the other ends without a node, it starts its own, whose hostname is
--- kept as the default.
local function test_waiting_for_another_command(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local farm: Farm = { ready = true, broken = false, made = 0, closed = 0 }
  local state = tmp .. "/cosmic/tailnet/laptop"
  assert(Env.with("XDG_DATA_HOME", tmp, function()
    Poll.run(function()
      local holder = assert(shared.listen(state))
      local first = shared.hold({ hostname = "laptop", state = state }, function(_: string) end, maker(farm, 1))
      local waiting = Poll.spawn(function() assert(not first:take()) end)
      local early, _ = waiting:join(Clock.ms(50))
      assert(early == nil)
      first:close()
      assert(waiting:join(WAIT))
      assert(farm.made == 0)
      local second = shared.hold({ hostname = "laptop", state = state, kept = true }, function(_: string)
      end,
        maker(farm, 1))
      assert(not second:take(Clock.ms(50)) and second.why:find("not joined", 1, true) ~= nil, second.why)
      assert(shared.last() == nil)
      -- Each asks a holder that takes the connection and says nothing.
      local ending = Poll.spawn(function()
        for _ = 1, 2 do
          local conn, _ = holder:accept(Clock.ms(500))
          if conn ~= nil then assert(conn:close()) end
        end
        assert(holder:close())
      end)
      assert(second:take(WAIT), second.why)
      assert(ending:join(WAIT))
      assert(not second.borrowed and farm.made == 1 and shared.last() == "laptop")
      second:close()
    end)
  end))
end

--- The proxy's port asks for its password; the node's socket does not.
local function test_the_socket_of_a_proxy_asks_for_no_password(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local farm: Farm = { ready = true, broken = false, made = 0, closed = 0 }
  local state = tmp .. "/state"
  Net.with_loopback(far_side, function(far: integer)
    local node = maker(farm, far)({ hostname = "laptop" }, function(_: string) end)
    local opts: NetProxy.Options = { dial = Router.new({ Router.tailnet{ node = node } }):dialer(), password = "sesame" }
    local port = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local doors = assert(tailnet.doors({ listen = port.address, shown = "", hostname = "laptop", state = state,
      ephemeral = false }, port, function(_: string) end))
    assert(#doors == 2)
    for _, listener in ipairs(doors) do
      local _ = Poll.spawn(function()
        local conn <close> = assert(listener:accept())
        tailnet.answer(conn, opts)
      end)
    end
    local own <close> = assert(NetProxy.through(shared.socket(state))("hub.example.ts.net", 22, WAIT))
    assert(own:read(6) == "hello\n")
    local other, why = NetProxy.through(port.address)("hub.example.ts.net", 22, WAIT)
    assert(other == nil and tostring(why):find("Proxy Authentication", 1, true) ~= nil, tostring(why))
    for _, listener in ipairs(doors) do
      assert(listener:close())
    end
  end)
end

local function test_a_proxy_is_refused_a_node_in_use(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local state = tmp .. "/state"
  local held = assert(shared.listen(state))
  local said: mut {string} = {}
  local code = tailnet.standard.serve({ listen = Net.tcp("127.0.0.1", 0), shown = "127.0.0.1:0", hostname = "laptop",
    state = state, ephemeral = false }, function(line: string) said[#said + 1] = line end)
  assert(code == bare.undone and said[1]!:find("another `cosmic tailscale` command runs this node", 1, true) ~= nil,
    table.concat(said, "; "))
  assert(held:close())
end

local function test_the_last_hostname_is_kept(tmp: string)
  assert(Env.with("XDG_DATA_HOME", tmp, function()
    assert(shared.last() == nil)
    assert(Fs.mkdirs(tmp .. "/cosmic/tailnet", 448))
    shared.remember("laptop")
    assert(shared.last() == "laptop")
  end))
end
