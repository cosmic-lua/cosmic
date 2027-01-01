--- [`cosmic.net.srv`]: connections made by files, through the networks of the program that serves them.

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local NetSrv = require("cosmic.net.srv")
local Poll = require("cosmic.poll")
local Router = require("cosmic.net.router")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, requires = { "unix_socket" } }

--- A network that has one name, and leads to a listener of the test.
local class One is Router.Network
  mut port: integer
  --- Whether its dials wait until they are cancelled.
  mut stuck: boolean
  mut ended: boolean

  function claims(self, host: string): boolean
    local _ = self
    return host == "db.test" or host == "slow.test" or host == "10.1.2.3"
  end

  function lookup(self, host: string): string?
    local _ = self
    return if host == "db.test" then "10.1.2.3" else nil end
  end

  function carries_rest(self): boolean
    local _ = self
    return false
  end

  function ranges(self): {string}
    local _ = self
    return { "10.1.0.0/16", "*.test" }
  end

  function dial(self, _host: string, _port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    if self.stuck then
      local _, why = Clock.sleep(timeout_ns)
      self.ended = true
      return nil, why or Failure.new("too late")
    end
    return Net.dial("127.0.0.1", self.port, { timeout_ns = timeout_ns })
  end
end

local function same(got: any, want: any)
  assert(got == want, ("%q, not %q"):format(tostring(got), tostring(want)))
end

--- Calls `does` with the files at `at`, whose network leads to a listener that sends back what it gets.
local function served(tmp: string, does: function(at: string, network: One, listener: Net.Listener))
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local echo = Poll.spawn(function()
      while true do
        local conn = listener:accept()
        if conn == nil then return end
        Poll.spawn(function()
          local data = conn:read()
          while data is string do
            if not conn:write(data) then break end
            data = conn:read()
          end
          local _, _ = conn:close()
        end)
      end
    end)
    local network: One = { name = "the test", asks = false, port = listener.address.port!, stuck = false, ended = false }
    do
      local _files <close> = assert(Directory.serve(tmp .. "/net", NetSrv.tree(Router.new({ network }))))
      does(tmp .. "/net", network, listener)
    end
    echo:cancel()
  end)
end

local function open(path: string): integer
  return assert(sys.open(path, sys.O_RDWR, 0))
end

--- Writes `text` to the file `path`, and returns the answer that the same open file then has, or why there is none.
local function ask(path: string, text: string): string
  local fd = open(path)
  assert(sys.write(fd, text))
  local answer, why = sys.read(fd, 4096)
  local _, _ = sys.close(fd)
  return answer or why
end

--- Opens `clone`, and returns the descriptor of `ctl` and the folder of the connection.
local function cloned(at: string): integer, string
  local ctl = open(at .. "/tcp/clone")
  return ctl, at .. "/tcp/" .. assert(sys.read(ctl, 20)):gsub("\n", "")
end

local function test_a_connection(tmp: string)
  served(tmp, function(at: string, network: One)
    local port = tostring(network.port)
    same(table.concat(assert(Fs.list(at)), " "), "README cs dns iproute tcp")
    local ctl, line = cloned(at)
    same(Fs.read(line .. "/status"), "Closed\n")
    same(Fs.read(line .. "/remote"), "::!0\n")
    local early, why = sys.open(line .. "/data", sys.O_RDWR, 0)
    assert(early == nil and why:find("not connected", 1, true) ~= nil, why)
    assert(sys.write(ctl, "connect db.test!5432\n"))
    same(Fs.read(line .. "/status"), "Established\n")
    same(Fs.read(line .. "/remote"), "127.0.0.1!" .. port .. "\n")
    assert(Fs.read(line .. "/local")!:find("^127%.0%.0%.1!%d+\n$") ~= nil)
    local data = open(line .. "/data")
    for _, word in ipairs({ "one", "two" }) do
      assert(sys.write(data, word))
      same(sys.read(data, 100), word)
    end
    local again, used = sys.write(ctl, "connect db.test!1")
    assert(again == nil and used:find("in use", 1, true) ~= nil, used)
    -- It is there until its last file is closed. This close tells of the write that was refused.
    local _, _ = sys.close(ctl)
    assert(sys.write(data, "three"))
    same(sys.read(data, 100), "three")
    same(#assert(Fs.list(at .. "/tcp")), 2)
    assert(sys.close(data))
    same(table.concat(assert(Fs.list(at .. "/tcp")), " "), "clone")
  end)
end

local function test_what_no_network_takes_goes_out_directly(tmp: string)
  served(tmp, function(at: string, network: One)
    local ctl, line = cloned(at)
    assert(sys.write(ctl, "connect 127.0.0.1!" .. tostring(network.port)))
    local data = open(line .. "/data")
    assert(sys.write(data, "hello"))
    same(sys.read(data, 100), "hello")
    -- What was open ends with a hangup.
    assert(Fs.write(line .. "/ctl", "hangup"))
    same(Fs.read(line .. "/status"), "Closed\n")
    assert(sys.read(data, 100) == nil)
    assert(sys.close(data))
    assert(sys.close(ctl))
  end)
end

local function test_a_hangup_ends_a_connect(tmp: string)
  served(tmp, function(at: string, network: One)
    network.stuck = true
    local ctl, line = cloned(at)
    local why = ""
    local task = Poll.spawn(function()
      local _, refused = sys.write(ctl, "connect slow.test!1")
      why = refused or "none"
    end)
    while Fs.read(line .. "/status") ~= "Syn_sent\n" do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(Fs.write(line .. "/ctl", "hangup"))
    assert(task:join())
    assert(why:find("hung up", 1, true) ~= nil, why)
    assert(network.ended)
    -- The connection can be used again.
    network.stuck = false
    assert(sys.write(ctl, "connect db.test!1"))
    local _, _ = sys.close(ctl)
  end)
end

local function test_refused_commands(tmp: string)
  served(tmp, function(at: string)
    local ctl = cloned(at)
    for _, text in ipairs({ "announce *!80", "connect db.test", "connect db.test!0", "connect db.test!http", "connect db test!1" }) do
      local done, why = sys.write(ctl, text)
      assert(done == nil and (why:find("ctl takes", 1, true) or why:find("HOST!PORT", 1, true)) ~= nil, why)
    end
    -- A close tells of a write that was refused.
    local _, _ = sys.close(ctl)
  end)
end

local function test_names_and_routes(tmp: string)
  served(tmp, function(at: string)
    same(ask(at .. "/cs", "net!db.test!5432\n"), "/net/tcp/clone db.test!5432\n")
    same(ask(at .. "/cs", "tcp!::1!80"), "/net/tcp/clone ::1!80\n")
    assert(ask(at .. "/cs", "udp!db.test!53"):find("cs takes", 1, true) ~= nil)
    same(ask(at .. "/dns", "db.test ip"), "db.test ip 10.1.2.3\n")
    same(ask(at .. "/dns", "::1 ipv6\n"), "::1 ipv6 ::1\n")
    assert(ask(at .. "/dns", "db.test ipv6"):find("no address of that kind", 1, true) ~= nil)
    assert(ask(at .. "/dns", "slow.test ip"):find("only as it connects", 1, true) ~= nil)
    assert(ask(at .. "/dns", "db.test mx"):find("dns takes", 1, true) ~= nil)
    same(Fs.read(at .. "/iproute"), "10.1.0.0/16 the test\n*.test the test\n0.0.0.0/0 the system's network\n")
  end)
end

local function test_a_connect_whose_program_is_gone_ends(tmp: string)
  served(tmp, function(at: string, network: One)
    network.stuck = true
    local ctl, line = cloned(at)
    local task = Poll.spawn(function() local _, _ = sys.write(ctl, "connect slow.test!1") end)
    while Fs.read(line .. "/status") ~= "Syn_sent\n" do
      assert(Clock.sleep(Clock.ms(1)))
    end
    task:cancel()
    assert(task:join())
    while not network.ended do
      assert(Clock.sleep(Clock.ms(1)))
    end
    same(Fs.read(line .. "/status"), "Closed\n")
    local _, _ = sys.close(ctl)
  end)
end
