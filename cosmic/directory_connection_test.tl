--- Files at the other end of a connection that the program has ([`Directory.mount_connection`], [`Directory.mount_websocket`]),
--- and mounts that connect at once ([`Directory.MountOptions.connect_ns`]).

local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Connection = require("internal.cosmic.connection")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local FsSrv = require("cosmic.fs.srv")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local type Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local TestSupport = require("internal.build.test_support_fixture")
local Tls = require("cosmic.tls")
local TlsFixture = require("internal.build.tls_fixture")
local WebSocket = require("cosmic.http.websocket")
local _ = require("internal.build.directory_child_fake")

-- Files and not their directory: on an older Linux, a test that sees a directory of the computer can make no Unix socket.
Test.policy{ loopback = { "127.0.0.1" }, grants = {
  { path = "testdata/tls/a.pem", letters = "r" }, { path = "testdata/tls/a.key", letters = "r" }, { path = "testdata/tls/ca.pem", letters = "r" },
} }

local LONG <const> = Clock.seconds(30)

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

local function wrapped(conn: Net.Conn): Net.Conn
  local carrier: Wrapped = { conn = conn, skip = nil }
  return Connection.over(carrier)
end

local record Held
  mut body: string
  events: Channel.Queue<string>
  --- How many have `event` open.
  mut open: integer
  --- How many slow writes have begun.
  mut slow: integer
  --- How many connections the server has.
  mut conns: integer
end

local function new_held(): Held
  return { body = "hello\n", events = Channel.new({ capacity = 8 }), open = 0, slow = 0, conns = 0 }
end

local function files(held: Held): Directory.At
  return function(path: string, _: string): Directory.File?
    if path == "" then
      return { names = function(): {string} return { "body", "event", "folder" } end }
    elseif path == "folder" then
      return { names = function(): {string} return { "inner" } end }
    elseif path == "folder/inner" then
      return { read = function(): string return "in a folder" end }
    elseif path == "body" then
      return {
        read = function(): string return held.body end,
        write = function(data: string): (true) | (nil, Failure)
          if data == "spam" then return nil, Failure.new("nobody wants spam") end
          if data == "slow" then
            held.slow = held.slow + 1
            local _, why = held.events:receive()
            if why ~= nil then return nil, why end
          end
          held.body = data
          return true
        end,
      }
    elseif path == "ctl" then
      return { append = function(data: string): (true) | (nil, Failure)
        held.slow = held.slow + 1
        local _, why = held.events:receive()
        if why ~= nil then return nil, why end
        held.body = held.body .. data
        return true
      end }
    elseif path == "event" then
      return {
        open = function(_: Directory.How): Directory.Open
          held.open = held.open + 1
          return {
            read = function(_: integer, _: integer): (string) | (nil, Failure)
              local event, why = held.events:receive()
              if event == nil then return nil, why end
              return if event == false then "" else event .. "\n" end
            end,
            close = function(_: boolean): true
              held.open = held.open - 1
              return true
            end,
          }
        end,
      }
    end
    return nil
  end
end

--- Runs `does` with a connection to a server of the files, which speaks TLS if `certs` is given.
local function connected(does: function(conn: Net.Conn, held: Held), certs?: Tls.Certs)
  Poll.run(function()
    local held = new_held()
    Net.with_loopback(function(conn: Net.Conn)
      if certs ~= nil then assert(conn:serve_tls(certs)) end
      held.conns = held.conns + 1
      Directory.answer(conn, files(held))
      held.conns = held.conns - 1
    end, function(port: integer)
      does(assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.ms(50) })), held)
    end)
  end)
end

--- Runs `does` with a connection to a web server that has the files at `/files`.
local function beside_a_web_server(does: function(conn: Net.Conn, held: Held), options?: WebSocket.AcceptOptions)
  local held: Held? = nil
  local troubles = assert(Server.serving({
    handle = function(request: Server.Request): Server.Reply
      return Directory.accept(request, files(held!), options)
    end,
  }, function(address: Net.Address)
    local its = new_held()
    held = its
    does(assert(Net.connect(address)), its)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- Uses the files of `mount`, which are at `at`, in each way, and then closes it.
local function use(tmp: string, at: string, mount: Directory.Served, held: Held)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  assert(table.concat(assert(Fs.list(at)), " ") == "body event folder")
  assert(Fs.read(at .. "/body") == "hello\n")
  local large = ("0123456789abcdef"):rep(100000)
  assert(Fs.write(at .. "/body", large))
  assert(held.body == large)
  assert(Fs.read(at .. "/body") == large)
  local sent, why = Fs.write(at .. "/body", "spam")
  assert(sent == nil and why.message:find("nobody wants spam", 1, true) ~= nil, tostring(why))

  -- A program that this one starts reads, writes and waits through this one.
  local function child(verb: string, file: string, data?: string): string
    local ran = assert(Child.run({ program, verb, at .. file, data or "" }, { stdout = "capture", stderr = "capture", timeout_ns = LONG }))
    assert(ran.ok, ran.stderr)
    return ran.stdout!
  end
  assert(child("read", "/body") == large .. "\n")
  assert(child("write", "/body", "of a child") == "")
  assert(held.body == "of a child")
  assert(child("write", "/body", "spam"):find("nobody wants spam", 1, true) ~= nil)
  local followed = ""
  local follows = Poll.spawn(function() followed = child("follow", "/event", "two") end)
  TestSupport.wait_for(function(): boolean return held.open == 1 end)
  assert(held.events:send("one"))
  assert(held.events:send("two"))
  assert(follows:join())
  assert(followed == "one\ntwo\n", followed)
  TestSupport.wait_for(function(): boolean return held.open == 0 end)

  -- A read that waits holds up no other, and a quiet connection stays.
  local waits = Poll.spawn(function()
    local event <close> = assert(Fs.open_read(at .. "/event"))
    assert(event:read(100) == "late\n")
  end)
  assert(Clock.sleep(Clock.ms(120)))
  assert(Fs.read(at .. "/body") == "of a child")
  assert(held.events:send("late"))
  assert(waits:join())

  -- What a task has open is closed when it is killed, by the next call at the latest.
  local task = Poll.spawn(function()
    local event <close> = assert(Fs.open_read(at .. "/event"))
    local _, _ = event:read(100)
  end)
  TestSupport.wait_for(function(): boolean return held.open == 1 end)
  assert(Clock.sleep(Clock.ms(5)))
  task:kill()
  assert(Fs.read(at .. "/body") == "of a child")
  TestSupport.wait_for(function(): boolean return held.open == 0 end)

  mount:close()
  assert(Fs.stat(at) == nil)
end

local function test_files_are_mounted_over_a_socket(tmp: string)
  connected(function(conn: Net.Conn, held: Held)
    local mount <close> = assert(Directory.mount_connection(tmp .. "/w", conn))
    use(tmp, tmp .. "/w", mount, held)
    assert(conn:read() == nil, "the connection is still open")
    TestSupport.wait_for(function(): boolean return held.conns == 0 end)
  end)
end

--- A cancel ends the wait for a program that is busy with what was written. The program goes on, and the mount too.
local function test_a_cancel_ends_the_wait_for_a_slow_write(tmp: string)
  connected(function(conn: Net.Conn, held: Held)
    local mount <close> = assert(Directory.mount_connection(tmp .. "/w", conn))
    assert(not mount.closed)
    for i, file in ipairs({ "body", "ctl" }) do
      held.body = ""
      local said = ""
      local writes = Poll.spawn(function()
        local how = if file == "ctl" then Fs.append else Fs.write end
        local done, why = how(tmp .. "/w/" .. file, "slow")
        if done == nil then said = tostring(why) end
      end)
      TestSupport.wait_for(function(): boolean return held.slow == i end)
      writes:cancel()
      local _, _ = writes:join()
      assert(said ~= "", file)
      assert(held.body == "", "it is not done yet")
      assert(Fs.read(tmp .. "/w/folder/inner") == "in a folder")
      assert(held.events:send("go on"))
      TestSupport.wait_for(function(): boolean return held.body == "slow" end)
      assert(Fs.read(tmp .. "/w/body") == "slow")
    end
    -- Also if it comes while the file is opened or written.
    for us = 0, 300, 60 do
      local writes = Poll.spawn(function() local _, _ = Fs.write(tmp .. "/w/body", "slow") end)
      assert(Clock.sleep(us * 1000))
      writes:cancel()
      local _, _ = writes:join()
      assert(held.events:send("go on"))
    end
  end)
end

local function test_files_are_mounted_over_a_connection_that_is_no_socket(tmp: string)
  connected(function(conn: Net.Conn, held: Held)
    local mount <close> = assert(Directory.mount_connection(tmp .. "/w", wrapped(conn)))
    -- Nothing would bring the answer to code that holds all tasks.
    local text, why: string?, Failure? = nil, nil
    coroutine.wrap(function() text, why = Fs.read(tmp .. "/w/body") end)()
    assert(text == nil and tostring(why):find("only by a task of Poll.run", 1, true) ~= nil, tostring(why))
    use(tmp, tmp .. "/w", mount, held)
    TestSupport.wait_for(function(): boolean return held.conns == 0 end)
  end)
end

local function test_files_are_mounted_over_tls(tmp: string)
  local certs = Tls.certs(Tls.static({ TlsFixture.pair("a") }))
  local client = assert(Tls.client({ ca = assert(Fs.read("testdata/tls/ca.pem")) }))
  for _, wraps in ipairs({ false, true }) do
    connected(function(conn: Net.Conn, held: Held)
      local its = if wraps then wrapped(conn) else conn end
      assert(its:start_tls(client, "localhost"))
      local at = tmp .. (if wraps then "/wrapped" else "/w" end)
      local mount <close> = assert(Directory.mount_connection(at, its))
      use(tmp, at, mount, held)
    end, certs)
  end
end

local function test_files_are_mounted_over_a_websocket(tmp: string)
  for _, way in ipairs({ "socket", "wrapped", "compressed" }) do
    beside_a_web_server(function(conn: Net.Conn, held: Held)
      local its = if way == "wrapped" then wrapped(conn) else conn end
      local socket = assert(WebSocket.client(its, "127.0.0.1", "/files", { compress = if way == "compressed" then "shared" else nil end }))
      assert((socket.codec ~= nil) == (way == "compressed"))
      local mount <close> = assert(Directory.mount_websocket(tmp .. "/" .. way, socket))
      use(tmp, tmp .. "/" .. way, mount, held)
    end, { compress = "shared" })
  end
end

local function test_a_part_of_a_connection_is_mounted(tmp: string)
  connected(function(conn: Net.Conn, _: Held)
    local mount <close> = assert(Directory.mount_connection(tmp .. "/w", conn, { part = "folder" }))
    assert(Fs.read(tmp .. "/w/inner") == "in a folder")
    assert(not mount.closed)
  end)
  connected(function(conn: Net.Conn, held: Held)
    local mount, why = Directory.mount_connection(tmp .. "/w", conn, { part = "none" })
    assert(mount == nil and why.errno == sys.ENOENT, tostring(why))
    assert(Fs.stat(tmp .. "/w") == nil)
    TestSupport.wait_for(function(): boolean return held.conns == 0 end)
  end)
end

--- A server that is silent, one that says something else and one that has gone fail the mount, which closes the connection.
local function test_a_connection_without_files_fails_the_mount(tmp: string)
  for _, says in ipairs({ "nothing", "words", "end" }) do
    local ended = false
    Net.with_loopback(function(conn: Net.Conn)
      if says == "end" then return end
      if says == "words" then assert(conn:write("HTTP/1.1 400 Bad Request\r\n\r\n")) end
      while true do
        local data = conn:read()
        if data == nil or data == false then break end
      end
      ended = true
    end, function(port: integer)
      local conn = assert(Net.connect(Net.tcp("127.0.0.1", port)))
      local mount, why = Directory.mount_connection(tmp .. "/w", conn, { connect_ns = if says == "nothing" then Clock.ms(50) else LONG end })
      assert(mount == nil)
      if says == "nothing" then
        assert(why.kind == "timeout" and why.message:find("did not answer in time", 1, true) ~= nil, tostring(why))
      else
        assert(why.errno == sys.ECONNREFUSED, tostring(why))
      end
      assert(conn:read() == nil, "the connection is still open")
      assert(Fs.stat(tmp .. "/w") == nil)
      if says ~= "end" then TestSupport.wait_for(function(): boolean return ended end) end
    end)
  end
end

local function test_a_connection_that_ends_fails_each_call(tmp: string)
  Poll.run(function()
    local held = new_held()
    for _, wraps in ipairs({ false, true }) do
      Net.with_loopback(function(conn: Net.Conn)
        local _ = Poll.spawn(function() Directory.answer(conn, files(held)) end)
        assert(held.events:receive() == "end")
      end, function(port: integer)
        local conn = assert(Net.connect(Net.tcp("127.0.0.1", port)))
        local mount <close> = assert(Directory.mount_connection(tmp .. "/w", if wraps then wrapped(conn) else conn end))
        assert(Fs.read(tmp .. "/w/body") == "hello\n")
        assert(held.events:send("end"))
        TestSupport.wait_for(function(): boolean return Fs.read(tmp .. "/w/body") == nil end)
        local text, why = Fs.read(tmp .. "/w/body")
        assert(text == nil and why.errno == sys.ECONNREFUSED, tostring(why))
        assert(not mount.closed)
      end)
    end
  end)
end

local function test_a_mount_can_connect_at_once(tmp: string)
  local address = Net.unix(tmp .. "/s.sock")
  -- Without the option nothing is asked. With it, nothing stays mounted, in a task and outside.
  local later = assert(Directory.mount(tmp .. "/w", address))
  later:close()
  local function fails(to: Net.Address | string)
    local mount, why = Directory.mount(tmp .. "/w", to, { connect_ns = LONG })
    assert(mount == nil and tostring(why):find("/w", 1, true) ~= nil, tostring(why))
    assert(Fs.stat(tmp .. "/w") == nil)
  end
  fails(address)
  Poll.run(function()
    fails(address)
    local free = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local port = tostring(free.address.port)
    assert(free:close())
    fails("tcp://127.0.0.1:" .. port)
    fails("ws://127.0.0.1:" .. port .. "/")

    local held = new_held()
    local server <close> = assert(Directory.listen(address, files(held)))
    local mount <close> = assert(Directory.mount(tmp .. "/w", address, { connect_ns = LONG }))
    assert(Fs.read(tmp .. "/w/body") == "hello\n")
    mount:close()
    local part, why = Directory.mount(tmp .. "/w", address, { part = "none", connect_ns = LONG })
    assert(part == nil and why.errno == sys.ENOENT, tostring(why))
    server:close()

    -- A listener that accepts nothing.
    local silent <close> = assert(Net.listen(Net.unix(tmp .. "/silent.sock")))
    local late, late_why = Directory.mount(tmp .. "/w", silent.address, { connect_ns = Clock.ms(50) })
    assert(late == nil and late_why.kind == "timeout", tostring(late_why))
  end)
end

local function test_a_mount_of_a_connection_needs_a_task(tmp: string)
  local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local conn <close> = assert(Net.connect(listener.address))
  local ran, raised = pcall(function()
    local _, _ = Directory.mount_connection(tmp .. "/w", conn)
  end)
  assert(not ran and tostring(raised):find("outside a task of Poll.run", 1, true) ~= nil, tostring(raised))
end

--- Accepts connections at `listener` and answers none.
local function ignores(listener: Net.Listener, conns: mut {Net.Conn}): Poll.Task
  return Poll.spawn(function()
    while true do
      local conn = listener:accept()
      if conn == nil then return end
      conns[#conns + 1] = conn
    end
  end)
end

local function test_a_mount_that_is_given_up_leaves_nothing(tmp: string)
  for _, way in ipairs({ "cancel", "kill" }) do
    for _, over in ipairs({ "address", "socket", "wrapped" }) do
      -- The run ends only once every task has.
      Poll.run(function()
        local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
        local conns: mut {Net.Conn} = {}
        local accepts = ignores(listener, conns)
        local task = Poll.spawn(function()
          if over == "address" then
            local _, _ = Directory.mount(tmp .. "/w", listener.address, { connect_ns = LONG })
          else
            local conn = assert(Net.connect(listener.address))
            local _, _ = Directory.mount_connection(tmp .. "/w", if over == "wrapped" then wrapped(conn) else conn end)
          end
        end)
        TestSupport.wait_for(function(): boolean return #conns == 1 end)
        assert(conns[1]!:read(1) ~= nil)
        if way == "kill" then task:kill() else task:cancel() end
        while true do
          local data, why = conns[1]!:read()
          if data == false or (data == nil and why!.kind ~= "timeout") then break end
        end
        accepts:cancel()
      end)
    end
  end
  assert(Fs.stat(tmp .. "/w") == nil)
end

--- Fills what the other end of `conn`, which reads nothing, takes.
local function fill(conn: Net.Conn)
  conn:set_timeout(Clock.ms(20))
  local ended = false
  while not ended do
    local sent, _, errno = sys.write(conn.fd, ("x"):rep(65536))
    ended = sent == nil
    assert(sent ~= nil or errno == sys.EAGAIN)
  end
end

local function test_a_peer_that_does_not_read_holds_up_no_mount(tmp: string)
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local conns: mut {Net.Conn} = {}
    local accepts = ignores(listener, conns)
    for _, wraps in ipairs({ false, true }) do
      local conn = assert(Net.connect(listener.address))
      fill(conn)
      local mount, why = Directory.mount_connection(tmp .. "/w", if wraps then wrapped(conn) else conn end, { connect_ns = Clock.ms(50) })
      assert(mount == nil and why.kind == "timeout", tostring(why))
    end
    accepts:cancel()
  end)
end

--- A server that stops to read while a write is under way does not hold up the close of the mount.
local function test_a_mount_closes_beside_a_write_that_waits(tmp: string)
  for _, wraps in ipairs({ false, true }) do
    connected(function(conn: Net.Conn, held: Held)
      local mount <close> = assert(Directory.mount_connection(tmp .. "/w", if wraps then wrapped(conn) else conn end))
      local event = assert(sys.open(tmp .. "/w/event", sys.O_RDONLY))
      assert(held.open == 1)
      fill(conn)
      local writes = Poll.spawn(function()
        local wrote = Fs.write(tmp .. "/w/body", "never there")
        assert(wrote == nil)
      end)
      assert(Clock.sleep(Clock.ms(20)))
      mount:close()
      assert(writes:join(LONG))
      local _, _ = sys.close(event)
    end)
  end
end

local function test_a_mount_that_fails_after_it_connected_hangs_up(tmp: string)
  connected(function(conn: Net.Conn, held: Held)
    local taken <close> = assert(Directory.mount_connection(tmp .. "/w", conn))
    local again = assert(conn:peer())
    local busy <const> = 16
    local one, one_why = Directory.mount(tmp .. "/w", again, { connect_ns = LONG })
    assert(one == nil and one_why.errno == busy, tostring(one_why))
    local two, two_why = Directory.mount_connection(tmp .. "/w", assert(Net.connect(again)))
    assert(two == nil and two_why.errno == busy, tostring(two_why))
    TestSupport.wait_for(function(): boolean return held.conns == 1 end)
    local near = assert(Directory.mount(tmp .. "/near", again, { connect_ns = LONG }))
    TestSupport.wait_for(function(): boolean return held.conns == 2 end)
    near:close()
    TestSupport.wait_for(function(): boolean return held.conns == 1 end)
    assert(not taken.closed)
  end)
end

local function test_a_wrong_use_of_connect_ns_raises(tmp: string)
  Poll.run(function()
    local address = Net.unix(tmp .. "/none.sock")
    local ran, raised = pcall(function()
      local _, _ = Directory.mount(tmp .. "/w", address, { connect_ns = -5 })
    end)
    assert(not ran and tostring(raised):find("connect_ns", 1, true) ~= nil, tostring(raised))
    local said = ""
    coroutine.wrap(function()
      local _, why = pcall(function()
        local _, _ = Directory.mount(tmp .. "/w", address, { connect_ns = LONG })
      end)
      said = tostring(why)
    end)()
    assert(said:find("in a coroutine that is no task", 1, true) ~= nil, said)
  end)
end

--- A call that waits as its mount closes does not connect again.
local function test_a_mount_that_closes_ends_what_waits(tmp: string)
  Poll.run(function()
    local address = Net.unix(tmp .. "/s.sock")
    local opens = 0
    local server <close> = assert(Directory.listen(address, function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return { "slow" } end } end
      return { open = function(_: Directory.How): Directory.Open
        opens = opens + 1
        local _, _ = Clock.sleep(LONG)
        return {}
      end }
    end))
    local mount <close> = assert(Directory.mount(tmp .. "/w", address))
    local task = Poll.spawn(function()
      assert(Fs.read(tmp .. "/w/slow") == nil)
    end)
    TestSupport.wait_for(function(): boolean return opens == 1 end)
    mount:close()
    assert(task:join(Clock.seconds(10)))
    assert(opens == 1, "it asked again")
    server:close()
  end)
end

local function test_a_disk_connects_at_once_too(tmp: string)
  Poll.run(function()
    local address = Net.unix(tmp .. "/s.sock")
    for _, cache in ipairs({ false, true }) do
      local options: Directory.MountOptions = { disk = true, cache = cache, connect_ns = LONG }
      local none, why = Directory.mount(tmp .. "/w", address, options)
      assert(none == nil and why.errno == sys.ECONNREFUSED, tostring(why))
      local server <close> = assert(FsSrv.listen(address))
      local mount <close> = assert(Directory.mount(tmp .. "/w", address, options))
      assert(Fs.write(tmp .. "/w" .. tmp .. "/new", "made there"))
      assert(Fs.read(tmp .. "/new") == "made there")
      assert(Fs.read(tmp .. "/w" .. tmp .. "/new") == "made there")
      assert(Fs.remove(tmp .. "/new"))
      mount:close()
      server:close()
    end
  end)
end
