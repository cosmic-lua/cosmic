--- Files of a program over a WebSocket ([`Directory.accept`], [`Directory.mount`]).

local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local type Failure = require("cosmic.failure")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local TlsFixture = require("internal.build.tls_fixture")
local type WebSocket = require("cosmic.http.websocket")
local _ = require("internal.build.directory_child_fake")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls/", letters = "r" } } }

local LONG <const> = Clock.seconds(30)

local record Held
  mut body: string
  mut events?: Channel.Queue<string>
  --- How many have `event` open.
  mut open: integer
end

--- Runs `does` with the address of a web server that has the files `body` and `event`.
local function served(does: function(address: Net.Address, held: Held), options?: WebSocket.AcceptOptions, tls?: Tls.Certs)
  local held: Held = { body = "hello\n", events = nil, open = 0 }
  local function at(path: string): Directory.File?
    if path == "" then
      return { names = function(): {string} return { "body", "event", "folder" } end }
    elseif path == "folder" then
      return { names = function(): {string} return { "inner" } end }
    elseif path == "folder/inner" then
      return { read = function(): string return "in a folder" end }
    elseif path == "body" then
      return {
        read = function(): string return held.body end,
        write = function(data: string): true
          held.body = data
          return true
        end,
      }
    elseif path == "event" then
      return {
        open = function(_: Directory.How): Directory.Open
          held.open = held.open + 1
          return {
            read = function(_: integer, _: integer): (string) | (nil, Failure)
              local event, why = held.events!:receive()
              if event == nil then return nil, why end
              return if event == false then "" else event end
            end,
            close = function(): true
              held.open = held.open - 1
              return true
            end,
          }
        end,
      }
    end
    return nil
  end
  local troubles = assert(Server.serving({
    tls = tls,
    handle = function(request: Server.Request): Server.Reply
      if request.path ~= "/files" then return { status = 404, body = "" } end
      return Directory.accept(request, at, options)
    end,
  }, function(address: Net.Address)
    held.events = Channel.new({ capacity = 8 })
    does(address, held)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function url_of(address: Net.Address, path?: string): string
  return "ws://127.0.0.1:" .. tostring(address.port) .. (path or "/files")
end

--- Waits until `is` returns true.
local function wait_for(is: function(): boolean)
  local ends = Clock.monotonic_ns() + LONG
  while not is() do
    assert(Clock.monotonic_ns() < ends, "it took too long")
    assert(Clock.sleep(Clock.ms(1)))
  end
end

local function test_files_are_mounted_over_a_websocket(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  served(function(address: Net.Address, held: Held)
    local at = tmp .. "/w"
    local mount <close> = assert(Directory.mount(at, url_of(address)))
    assert(table.concat(assert(Fs.list(at)), " ") == "body event folder")
    assert(Fs.read(at .. "/body") == "hello\n")
    -- More than one message of a WebSocket has.
    local large = ("0123456789abcdef"):rep(200000)
    assert(Fs.write(at .. "/body", large))
    assert(held.body == large)
    assert(Fs.read(at .. "/body") == large)
    -- A program that this one starts has a connection of its own, outside of any task.
    held.body = "for a child"
    local ran = assert(Child.run({ program, "read", at .. "/body" }, { stdout = "capture", timeout_ns = LONG }))
    assert(ran.stdout == "for a child\n", ran.stdout)
    -- A read that waits holds up no other.
    local event <close> = assert(Fs.open_read(at .. "/event"))
    local got = ""
    local waits = Poll.spawn(function()
      local data, _ = event:read(100)
      got = if data is string then data else "" end
    end)
    assert(Clock.sleep(Clock.ms(5)))
    assert(Fs.read(at .. "/body") == "for a child")
    assert(held.events!:send("one"))
    assert(waits:join())
    assert(got == "one")
    mount:close()
    assert(Fs.stat(at) == nil)
    local text <close> = assert(Directory.mount(tmp .. "/part", url_of(address), { part = "folder" }))
    assert(Fs.read(tmp .. "/part/inner") == "in a folder")
    assert(not text.closed)
  end)
end

--- Files over TLS, for a program that trusts the server.
local function test_files_are_mounted_over_tls(tmp: string)
  -- Read at the first connection of a process, and no other test here uses TLS.
  assert(sys.setenv("SSL_CERT_FILE", Fs.absolute("testdata/tls/ca.pem")!))
  served(function(address: Net.Address, held: Held)
    local mount <close> = assert(Directory.mount(tmp .. "/w", "wss://localhost:" .. tostring(address.port) .. "/files"))
    local large = ("0123456789abcdef"):rep(200000)
    assert(Fs.write(tmp .. "/w/body", large))
    assert(held.body == large)
    assert(Fs.read(tmp .. "/w/body") == large)
    local event <close> = assert(Fs.open_read(tmp .. "/w/event"))
    local waits = Poll.spawn(function() assert(event:read(100) == "one") end)
    assert(Clock.sleep(Clock.ms(5)))
    assert(held.events!:send("one"))
    assert(waits:join())
    assert(not mount.closed)
  end, nil, Tls.certs(Tls.static({ TlsFixture.pair("a") })))
end

--- A client that waits for nothing answers no ping, and keeps what it has open.
local function test_a_silent_client_stays(tmp: string)
  served(function(address: Net.Address, held: Held)
    local mount <close> = assert(Directory.mount(tmp .. "/w", url_of(address)))
    local event <close> = assert(Fs.open_read(tmp .. "/w/event"))
    assert(Clock.sleep(Clock.ms(500)))
    assert(held.open == 1)
    assert(held.events!:send("one"))
    assert(event:read(100) == "one")
    assert(not mount.closed)
  end, { timeout_ns = Clock.ms(100) })
end

--- What a task has open is closed when it is killed.
local function test_a_killed_task_closes_its_files(tmp: string)
  served(function(address: Net.Address, held: Held)
    local mount <close> = assert(Directory.mount(tmp .. "/w", url_of(address)))
    for _, waits in ipairs({ true, false }) do
      local task = Poll.spawn(function()
        local event <close> = assert(Fs.open_read(tmp .. "/w/event"))
        if waits then local _, _ = event:read(100) end
        local _, _ = Clock.sleep(LONG)
      end)
      wait_for(function(): boolean return held.open == 1 end)
      assert(Clock.sleep(Clock.ms(5)))
      task:kill()
      wait_for(function(): boolean return held.open == 0 end)
    end
    assert(Fs.read(tmp .. "/w/body") == "hello\n")
    assert(not mount.closed)
  end)
end

--- What cannot wait has its answers too: a file that closes as its task is killed, and a coroutine beside a task that reads.
--- The server is in another process, or it could not answer meanwhile.
local function test_what_may_not_wait_has_answers(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  served(function(address: Net.Address, held: Held)
    local mount <close> = assert(Directory.mount(tmp .. "/w", url_of(address)))
    local body = tmp .. "/w/body"
    local killed = assert(Child.run({ program, "killed", body, "of a killed task" }, { stderr = "capture", timeout_ns = LONG }))
    assert(killed.ok and held.body == "of a killed task", killed.stderr)
    held.body = ("x"):rep(1000)
    local beside = assert(Child.run({ program, "beside", body, "100" }, { stdout = "capture", stderr = "capture", timeout_ns = LONG }))
    assert(beside.stdout == held.body .. "\n", beside.stderr)
    assert(not mount.closed)
  end)
end

--- The end of a server does not wait for a client that is silent. The next server at the address has the mount again.
local function test_a_server_ends_and_another_begins(tmp: string)
  local mount: Directory.Served? = nil
  local port = 0
  local began = 0
  served(function(address: Net.Address)
    port = address.port!
    mount = assert(Directory.mount(tmp .. "/w", url_of(address)))
    assert(Fs.read(tmp .. "/w/body") == "hello\n")
    began = Clock.monotonic_ns()
  end)
  assert(Clock.monotonic_ns() - began < Clock.seconds(10))
  Poll.run(function()
    local _, why = Fs.read(tmp .. "/w/body")
    assert(tostring(why):find("cannot connect", 1, true) ~= nil, tostring(why))
  end)
  assert(port > 0)
  mount!:close()
end

local function test_what_is_no_server_says_why(tmp: string)
  served(function(address: Net.Address)
    local mount <close> = assert(Directory.mount(tmp .. "/w", url_of(address, "/other")))
    local _, why = Fs.read(tmp .. "/w/body")
    assert(tostring(why):find("the server answered 404", 1, true) ~= nil, tostring(why))
    assert(not mount.closed)
    local ran, raised = pcall(function()
      local _, _ = Directory.mount(tmp .. "/x", "http://127.0.0.1/")
    end)
    assert(not ran and tostring(raised):find("ws://", 1, true) ~= nil, tostring(raised))
  end)
end
