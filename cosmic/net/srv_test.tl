--- [`cosmic.net.srv`]: connections made by files, through the networks of the program that serves them.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Connection = require("internal.cosmic.connection")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Entries = require("cosmic.service.entries")
local Failure = require("cosmic.failure")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local MountedNet = require("internal.cosmic.mounted_net")
local Mounts = require("internal.cosmic.mounts")
local Net = require("cosmic.net")
local NetSrv = require("cosmic.net.srv")
local Poll = require("cosmic.poll")
local ProxyEnv = require("internal.build.proxy_env_fixture")
local raw = require("internal.cosmic.socket")
local Router = require("cosmic.net.router")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
-- What a fake program is built from.
local _ = require("internal.build.net_child_fake")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, requires = { "unix_socket" } }

--- A connection that is no socket, as those of a tailnet are.
local class Wrapped is Connection.Carrier
  conn: Net.Conn
  skip?: function(Wrapped, n: integer): (true) | (nil, Failure)

  function read(self, most?: integer): (string | false) | (nil, Failure)
    return self.conn:read(most)
  end
  function write(self, data: string): (true) | (nil, Failure) return self.conn:write(data) end
  function close(self): (true) | (nil, Failure) return self.conn:close() end
  function abort(self): (true) | (nil, Failure) return self.conn:abort() end
  function shutdown(self, how: Stream.Shutdown): (true) | (nil, Failure)
    return self.conn:shutdown(how)
  end
  function set_timeout(self, limit: integer?) self.conn:set_timeout(limit) end
  function peer(self): (Net.Address) | (nil, Failure) return self.conn:peer() end
  function address(self): (Net.Address) | (nil, Failure) return self.conn:address() end
  function peer_user(self): (integer) | (nil, Failure) return self.conn:peer_user() end
  function peer_process(self): (integer) | (nil, Failure) return self.conn:peer_process() end
  function gone(self): boolean return self.conn:gone() end
  function wait_gone(self, limit?: integer): (true) | (nil, Failure)
    return self.conn:wait_gone(limit)
  end
end

--- A network that has one name, and leads to a listener of the test.
local class One is Router.Network
  mut port: integer
  --- Whether its dials wait until they are cancelled.
  mut stuck: boolean
  mut ended: boolean
  --- Whether its connections are no sockets.
  mut wraps: boolean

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
    local conn, why = Net.dial("127.0.0.1", self.port, { timeout_ns = timeout_ns })
    if conn == nil then return nil, why end
    if not self.wraps then return conn end
    local wrapped: Wrapped = { conn = conn, skip = nil }
    return Connection.over(wrapped)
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
    local network: One = { name = "the test", asks = false, port = listener.address.port!, stuck = false, ended = false, wraps = false }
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
      assert(done == nil and (why:find("Use connect or hangup", 1, true) or why:find("HOST!PORT", 1, true)) ~= nil, why)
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

--- Calls `does` with the files of `network` at `/net`, as another program would serve them. They have no `socket` if
--- `plain` is true, as where that program is on another computer.
local function mounted(tmp: string, plain: boolean, does: function(network: One))
  served(tmp, function(_: string, network: One)
    local tree = NetSrv.tree(Router.new({ network }))
    -- It is this program here that is to dial by them.
    Mounts.makes_net = false
    local _files <close> = assert(Directory.listen(Net.unix(tmp .. "/net.sock"), function(path: string, user: string): Directory.File?
      if plain and path:find("/socket$") ~= nil then return nil end
      return tree(path, user)
    end))
    local _mounted <close> = assert(Directory.mount("/net", Net.unix(tmp .. "/net.sock")))
    does(network)
  end)
end

--- Waits until no program has a connection of `/net` by its files.
local function has_no_connection()
  while #assert(Fs.list("/net/tcp")) > 1 do
    assert(Clock.sleep(Clock.ms(1)))
  end
end

--- Holds that `conn` leads to the listener of the test, both ways at once.
local function echoes(conn: Net.Conn)
  local sent = ("0123456789abcdef"):rep(1 << 14)
  local writer = Poll.spawn(function() assert(conn:write(sent)) end)
  local got: mut {string} = {}
  local size = 0
  while size < #sent do
    local part, why = conn:read()
    if not (part is string) then error("it ended: " .. tostring(why)) end
    got[#got + 1] = part
    size = size + #part
  end
  assert(writer:join())
  assert(table.concat(got) == sent)
end

local function test_a_dial_takes_the_socket(tmp: string)
  mounted(tmp, false, function(network: One)
    for _, wraps in ipairs({ false, true }) do
      network.wraps = wraps
      local conn <close> = assert(Net.dial("db.test", 5432, { timeout_ns = Clock.seconds(20) }))
      assert(conn.carrier == nil, "its bytes go through files")
      same(assert(conn:peer()).port, network.port)
      assert(assert(conn:address()).port ~= network.port)
      -- It needs no file any more.
      has_no_connection()
      echoes(conn)
      assert(conn:shutdown("write"))
      same(conn:read(), false)
    end
  end)
end

local function test_a_dial_without_the_socket(tmp: string)
  mounted(tmp, true, function(network: One)
    local conn <close> = assert(Net.dial("db.test", 5432))
    assert(conn.carrier ~= nil)
    same(assert(conn:peer()).port, network.port)
    echoes(conn)
    -- A read that ended early loses nothing.
    conn:set_timeout(Clock.ms(20))
    local none, why = conn:read()
    assert(none == nil and why.kind == "timeout", tostring(why))
    assert(not conn:gone())
    assert(conn:write("late"))
    conn:set_timeout(Clock.seconds(20))
    same(conn:read(2), "la")
    same(conn:read(), "te")
    -- Each byte goes to one of two readers.
    local got: mut {string} = {}
    local readers: mut {Poll.Task} = {}
    for _ = 1, 2 do
      readers[#readers + 1] = Poll.spawn(function()
        local one, _ = conn:read(1)
        if one is string then got[#got + 1] = one end
      end)
    end
    assert(conn:write("ab"))
    for _, reader in ipairs(readers) do
      assert(reader:join())
    end
    table.sort(got)
    same(table.concat(got), "ab")
    assert(conn:close())
    assert(conn:gone())
    has_no_connection()
  end)
end

local function test_what_a_dial_does_not_give_to_the_files(tmp: string)
  mounted(tmp, false, function(network: One)
    network.stuck = true
    -- The network takes none of these.
    for _, host in ipairs({ "127.0.0.1", "localhost" }) do
      local conn <close> = assert(Net.dial(host, network.port, { timeout_ns = Clock.seconds(20), addresses = { "127.0.0.1" } }))
      echoes(conn)
    end
    local _, why = Net.dial("db.test", 1, { public_only = true })
    assert(why!.message:find("public_only", 1, true) ~= nil)
    local direct, unknown = Net.dial("db.test", 1, { direct = true, addresses = { "127.0.0.1" }, timeout_ns = Clock.seconds(20) })
    assert(direct == nil and unknown.errno == sys.ECONNREFUSED, tostring(unknown))
    assert(not network.ended)
  end)
end

local function test_a_dial_that_fails(tmp: string)
  mounted(tmp, false, function(network: One)
    network.stuck = true
    local _, late = Net.dial("slow.test", 1, { timeout_ns = Clock.ms(50) })
    assert(late!.kind == "timeout", tostring(late))
    -- The other program gives up too.
    has_no_connection()
    assert(network.ended)
    -- An address that does not answer leaves time for the next.
    local second <close> = assert(Net.dial("slow.test", network.port, { timeout_ns = Clock.seconds(1), addresses = { "10.1.2.3", "127.0.0.1" } }))
    echoes(second)
    local _, refused = Net.dial("127.0.0.2.invalid", 1, { addresses = { "10.1.2.3", "192.0.2.1" }, timeout_ns = Clock.ms(50) })
    assert(refused ~= nil and refused.message:find("127.0.0.2.invalid:1", 1, true) == 1, tostring(refused))
  end)
end

local function test_the_program_that_serves_the_files_dials_directly()
  Poll.run(function()
    local network: One = { name = "the test", asks = false, port = 1, stuck = true, ended = false, wraps = false }
    local _files <close> = assert(Directory.serve("/net", NetSrv.tree(Router.new({ network }))))
    local conn, why = Net.dial("db.test", 1, { addresses = { "127.0.0.1" }, timeout_ns = Clock.seconds(20) })
    assert(conn == nil and why.errno == sys.ECONNREFUSED, tostring(why))
  end)
end

local function test_a_mount_over_a_connection_without_the_socket_fails(tmp: string)
  mounted(tmp, true, function(_: One)
    local _far <close> = assert(Directory.mount(tmp .. "/far", "tcp://db.test:564"))
    local text, why = Fs.read(tmp .. "/far/note")
    assert(text == nil and tostring(why):find("cannot be mounted over", 1, true) ~= nil, tostring(why))
    has_no_connection()
  end)
end

local function test_the_program_that_serves_the_files_dials_through_its_proxy(tmp: string)
  local asked = ""
  Net.with_loopback(function(conn: Net.Conn)
    asked = tostring((conn:read()))
    assert(conn:write("HTTP/1.1 403 Forbidden\r\n\r\n"))
  end, function(port: integer)
    ProxyEnv.with({ https_proxy = "http://127.0.0.1:" .. tostring(port) }, function()
      local _files <close> = assert(Directory.serve(tmp .. "/net", NetSrv.tree(Router.new({}))))
      local ctl = cloned(tmp .. "/net")
      assert(sys.write(ctl, "connect far.test!564") == nil)
      local _, _ = sys.close(ctl)
    end)
  end)
  assert(asked:find("CONNECT far.test:564 ", 1, true) == 1, asked)
end

local function test_a_peer_that_does_not_read_holds_no_close(tmp: string)
  mounted(tmp, true, function(network: One)
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    network.port = listener.address.port!
    local conn = assert(Net.dial("db.test", 1))
    local _peer <close> = assert(listener:accept())
    assert(not conn:gone())
    conn:set_timeout(Clock.ms(100))
    local sent, why = conn:write(("x"):rep(20 << 20))
    assert(sent == nil and why.kind == "timeout", tostring(why))
    local closing = Poll.spawn(function() assert(conn:close()) end)
    assert(closing:join(Clock.seconds(20)))
    has_no_connection()
    -- The end of the other end is seen without a read.
    local other = assert(Net.dial("db.test", 1))
    assert(assert(listener:accept()):close())
    assert(other:wait_gone(Clock.seconds(20)))
    same(other:read(), false)
  end)
end

local function test_a_connection_that_its_program_closed_ends(tmp: string)
  mounted(tmp, false, function(network: One)
    network.wraps = true
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    network.port = listener.address.port!
    local conn = assert(Net.dial("db.test", 1))
    local peer <close> = assert(listener:accept())
    -- The end of what it sends alone ends nothing.
    assert(conn:shutdown("write"))
    same(peer:read(), false)
    assert(peer:write("still"))
    same(conn:read(), "still")
    assert(conn:close())
    local deadline = Clock.monotonic_ns() + Clock.seconds(20)
    while peer:write("more") do
      assert(Clock.monotonic_ns() < deadline, "it is still there")
      assert(Clock.sleep(Clock.ms(20)))
    end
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

local function test_a_hangup_of_a_socket_that_was_given(tmp: string)
  served(tmp, function(at: string, network: One)
    for _, wraps in ipairs({ false, true }) do
      network.wraps = wraps
      local ctl, line = cloned(at)
      assert(sys.write(ctl, "connect db.test!1"))
      local fd = assert(sys.open(line .. "/socket", sys.O_RDONLY, 0))
      local channel = assert(Net.connect(Net.unix(assert(sys.read(fd, 4096)):match("^%S+")!)))
      assert(channel:wait_gone(Clock.ms(50)) == nil)
      local given = assert(raw.recvfds(channel.fd, 1))[1]!
      local _, why = sys.open(line .. "/data", sys.O_RDWR, 0)
      assert(why ~= nil and why:find("has the socket", 1, true) ~= nil, why)
      local conn <close> = Connection.new(given, Clock.seconds(20))
      assert(sys.write(ctl, "hangup"))
      same(conn:read(), false)
      assert(sys.write(ctl, "connect db.test!1"))
      local data = open(line .. "/data")
      assert(sys.write(data, "anew"))
      same(sys.read(data, 100), "anew")
      assert(channel:close())
      for _, one in ipairs({ fd, data, ctl }) do
        local _, _ = sys.close(one)
      end
    end
  end)
end

local function test_a_socket_of_a_connection_that_was_hung_up(tmp: string)
  served(tmp, function(at: string)
    local ctl, line = cloned(at)
    assert(sys.write(ctl, "connect db.test!1"))
    local fd = assert(sys.open(line .. "/socket", sys.O_RDONLY, 0))
    local path = assert(sys.read(fd, 4096)):match("^%S+")!
    assert(sys.write(ctl, "hangup"))
    assert(sys.write(ctl, "connect db.test!1"))
    local channel <close> = assert(Net.connect(Net.unix(path)))
    -- The path was for the first connection.
    assert(channel:wait_gone(Clock.seconds(20)))
    same(Fs.read(line .. "/status"), "Established\n")
    assert(sys.close(fd))
    assert(sys.close(ctl))
  end)
end

local function test_a_cancel_is_no_end_of_the_connection(tmp: string)
  mounted(tmp, true, function(_: One)
    local conn <close> = assert(Net.dial("db.test", 1))
    for _ = 1, 50 do
      local gone = false
      local task = Poll.spawn(function() gone = conn:wait_gone() == true end)
      assert(Clock.sleep(300000))
      task:cancel()
      assert(task:join())
      assert(not gone)
    end
  end)
end

--- The `/net` is of another process, because such a write lets no other task of this one run.
local function test_a_killed_task_writes_and_closes(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.net_child_fake"))
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local child <close> = assert(Child.start({ program, tmp .. "/net.sock" }, { stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(30) }))
    assert(Stream.lines(child.stdout_stream!):next() == "serves")
    local _mounted <close> = assert(Directory.mount("/net", Net.unix(tmp .. "/net.sock")))
    for _, limit in ipairs({ 0, Clock.seconds(20) }) do
      local held = false
      local task = Poll.spawn(function()
        local conn <close> = assert(Net.dial("db.test", listener.address.port!, { addresses = { "127.0.0.1" }, timeout_ns = if limit > 0 then limit else nil end }))
        -- As TLS does before it closes.
        local _ <close> = Defer.new(function() assert(conn:write("bye")) end)
        held = true
        assert(Clock.sleep(Clock.seconds(60)))
      end)
      while not held do
        assert(Clock.sleep(Clock.ms(1)))
      end
      task:kill()
      has_no_connection()
      local got <close> = assert(listener:accept())
      same(got:read(), "bye")
    end
    assert(child.stdin_stream!:close())
    assert(child:wait())
  end)
end

local function test_a_dial_ends_where_nobody_answers(tmp: string)
  -- It takes connections, as a stopped program does.
  local _mute <close> = assert(Net.listen(Net.unix(tmp .. "/mute.sock")))
  local _mounted <close> = assert(Directory.mount("/net", Net.unix(tmp .. "/mute.sock")))
  local _, why = Net.dial("db.test", 1, { timeout_ns = Clock.ms(50) })
  assert(why!.kind == "timeout", tostring(why))
end

local function test_what_this_computer_owns()
  for _, host in ipairs({ "localhost", "a.localhost.", "127.0.0.2", "::1", "::ffff:127.0.0.1", "0.0.0.0", "169.254.1.1", "fe80::1", "fe80::1%eth0" }) do
    assert(MountedNet.is_own(host), host)
  end
  for _, host in ipairs({ "localhost.example.com", "db", "10.0.0.1", "100.64.0.1", "2001:db8::1" }) do
    assert(not MountedNet.is_own(host), host)
  end
end

local function test_its_entries_are_as_in_each_service(tmp: string)
  served(tmp, function(at: string, _: One, _: Net.Listener)
    Entries.check(at .. "/tcp", {})
  end)
end
