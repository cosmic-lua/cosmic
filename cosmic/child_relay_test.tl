--- [`Child.start`]'s `policy` with `connect` (cosmic/child/init.tl), on live
--- children: the network relay it starts for the grants (internal/cosmic/relay_main.tl,
--- this program's core on a database sealed for it), the proxy environment
--- the program is given, and what the relay does to a flow it is asked for.
--- The program is this program's core on a database sealed for it, which sends
--- an HTTP CONNECT and a SOCKS5 request to the relay and says what came back.
--- The servers are this test's own, at 127.0.0.2 of the worker's network,
--- which the relay (started by the start, in the worker's network) reaches
--- and the program (a network of its own) does not. They need a sandbox that nests
--- (`requires`): where the platform has none they are not applicable, and where
--- this host gives no user namespace, Landlock or seccomp each skips itself
--- (Test.skip).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Passage = require("cosmic.net.passage")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local RelayConfig = require("internal.cosmic.relay_config")
local Resolv = require("internal.cosmic.relay_resolv")
local Store = require("cosmic.store")
local Tailscale = require("cosmic.tailscale")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local DnsQuestion = require("internal.build.dns_question_fixture")
local sys = require("cosmic.sys")
local ChildPolicy = require("internal.build.child_policy_fixture")
local fixture = require("internal.build.child_policy_database_fixture")
local type Stream = require("cosmic.stream")
local type TsStatus = require("cosmic.tailscale.node")
local SyscallsFixture = require("internal.build.syscalls_fixture")

--- [`Store.seal`] reads the rows of every module it carries through
--- [`Store.databases()`], which a worker without the store is not given (the
--- grant of o/cosmic.db), and so does the start's own seal of the relay's
--- program. The core is started past its launcher (the grant of o/bin). Both
--- programs make namespaces of their own ("nest"), which a worker held by
--- a Landlock ruleset cannot. The two addresses are the servers' and the one
--- a program is told to leave direct.
Test.policy{
  profiles = { "cosmic" },
  loopback = { "127.0.0.1", "127.0.0.2" },
  env = { "TMPDIR" },
  grants = {
    { path = "o/bin", letters = "rx" },
    { path = "o/cosmic.db", letters = "r" }, { calls = "nest" },
  },
  requires = { "nest" },
}

--- The program: what it does depends on its first argument. "flows" sends
--- requests at the relay and says what came back, a line `name<TAB>value`
--- each; "fetch" GETs a URL as a client that honours the proxy variables;
--- "wait" sleeps until it is ended.
local CLIENT <const> = [==[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local sys = require("cosmic.sys")

local function say(name, value) print(name .. "\t" .. tostring(value)) end

-- Exactly `count` bytes, fewer where the peer ends first.
local function bytes(conn, count)
  local data = ""
  while #data < count do
    local chunk, _ = conn:read(count - #data)
    if chunk == nil or chunk == false then break end
    data = data .. chunk
  end
  return data
end

local function head(conn)
  local data = ""
  while not data:find("\r\n\r\n", 1, true) do
    local chunk, _ = conn:read(4096)
    if chunk == nil or chunk == false then break end
    data = data .. chunk
  end
  return data
end

local function relay(port)
  local conn, why = Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(20) })
  assert(conn, why)
  return conn
end

local function through_connect(label, target)
  local conn = relay(3128)
  assert(conn:write("CONNECT " .. target .. " HTTP/1.1\r\nHost: " .. target .. "\r\n\r\n"))
  local reply = head(conn)
  say(label, (reply:match("^[^\r]*")))
  if reply:find("^HTTP/1.1 200") then
    assert(conn:write("ping"))
    say(label .. "_echo", bytes(conn, 9))
  end
  conn:close()
end

local function through_socks(label, port)
  local conn = relay(1080)
  assert(conn:write("\5\1\0"))
  assert(bytes(conn, 2) == "\5\0", "the greeting was not taken")
  assert(conn:write("\5\1\0\1" .. string.char(127, 0, 0, 2) .. string.pack(">I2", port)))
  local reply = bytes(conn, 10)
  say(label, reply:byte(2))
  if reply:byte(2) == 0 then
    assert(conn:write("ping"))
    say(label .. "_echo", bytes(conn, 9))
  end
  conn:close()
end

return function(args)
  if args[1] == "flows" then
    local granted, ungranted = math.tointeger(tonumber(args[2])), math.tointeger(tonumber(args[3]))
    for _, name in ipairs({ "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY",
        "all_proxy", "NO_PROXY", "no_proxy", "NODE_USE_ENV_PROXY" }) do
      say("env_" .. name, sys.getenv(name))
    end
    through_connect("connect", "127.0.0.2:" .. granted)
    through_connect("connect_ungranted", "127.0.0.2:" .. ungranted)
    through_socks("socks", granted)
    through_socks("socks_ungranted", ungranted)
    local conn, why = Net.connect(Net.tcp("127.0.0.2", granted), { timeout_ns = Clock.seconds(20) })
    say("direct", conn ~= nil and "connected" or why)
  elseif args[1] == "env" then
    for _, name in ipairs({ "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY",
        "all_proxy", "NO_PROXY", "no_proxy", "NODE_USE_ENV_PROXY" }) do
      say("env_" .. name, sys.getenv(name))
    end
  elseif args[1] == "fds" then
    local names = assert(Fs.list("/proc/self/fd"))
    for _, name in ipairs(names) do
      local link, _ = sys.readlink("/proc/self/fd/" .. name)
      say("fd_" .. name, link)
    end
  elseif args[1] == "dial" then
    local conn, why = Net.connect(Net.tcp(args[2], math.tointeger(tonumber(args[3]))), { timeout_ns = Clock.seconds(5) })
    say("dial", conn ~= nil and "connected" or why)
  elseif args[1] == "targets" then
    -- A CONNECT for each target named after it, `<target><TAB><status>`
    -- and, where it succeeded, `<target>_echo<TAB>...` as `flows` says.
    for i = 2, #args do
      through_connect(args[i], args[i])
    end
  elseif args[1] == "asked" then
    for i = 2, #args do
      through_connect((i - 1) .. "_" .. args[i], args[i])
    end
  elseif args[1] == "passage" then
    -- Takes one connection the starter passes at descriptor 3, replies
    -- "child:" with the four bytes it sends, and says who it came from.
    local listener = assert(require("cosmic.net.passage").listen(3, { timeout_ns = Clock.seconds(30) }))
    local conn = assert(listener:accept())
    local peer = assert(conn:peer())
    say("peer", peer.host .. ":" .. tostring(peer.port))
    local at = assert(conn:address())
    say("at", tostring(at.host or at.kind) .. ":" .. tostring(at.port))
    assert(conn:write("child:" .. bytes(conn, 4)))
    conn:close()
    listener:close()
  elseif args[1] == "fetch" then
    -- A GET of the URL after it, as a client that honours the proxy
    -- environment sends it (libcurl's own reading of it, as the curl
    -- program's): `status` and `body`, or `failed` and why.
    local got, why = Http.get(args[2], { timeout_ns = Clock.seconds(20) })
    if got == nil then
      say("failed", why)
    else
      say("status", got.status)
      say("body", got.body)
    end
  elseif args[1] == "wait" then
    local _, _ = sys.nanosleep(Clock.seconds(120))
  elseif args[1] == "later" then
    -- Asks only once standard input ends, which the test closes when it
    -- is ready for the request.
    while true do
      local data = sys.read(0, 4096)
      if data == nil or data == "" then break end
    end
    through_connect("later", "127.0.0.2:" .. args[2])
    local _, _ = sys.nanosleep(Clock.seconds(120))
  end
  return 0
end
]==]

--- The program's database, sealed in `tmp`, and its SHA-256 in hex:
--- this program's core runs it.
local function sealed_client(tmp: string): string, string
  local chunk = assert(load(CLIENT, "=relay_client"))
  local requires = { "cosmic.clock", "cosmic.fs", "cosmic.http", "cosmic.net", "cosmic.net.passage" }
  local path = tmp .. "/client.db"
  local digest = assert(Store.seal(Store.closure(requires), path, { unchecked_bytecode = true, extra = { name = "relay_client",
    bytecode = string.dump(chunk), source = CLIENT, requires = requires } })) -- checked: not_assignable
  return path, digest
end

--- An echo server for `listener`, replying "echo:" and the four bytes each
--- connection sends, as a task of the run.
local function echoing(listener: Net.Listener): Poll.Task
  return Poll.spawn(function()
    while true do
      local conn, _ = listener:accept()
      if conn == nil then return end
      Poll.spawn(function()
        local data, _ = conn:read(4)
        if data is string then
          local _, _ = conn:write("echo:" .. data)
        end
        local _, _ = conn:close()
      end)
    end
  end)
end

--- Runs `body` in a task of a run, with echo servers at two ports of
--- 127.0.0.2: the first is the one a policy grants, the second one it does not.
local function serving(body: function(granted: integer, ungranted: integer))
  Poll.run(function()
    local first = assert(Net.listen(Net.tcp("127.0.0.2", 0)))
    local second = assert(Net.listen(Net.tcp("127.0.0.2", 0)))
    local tasks = { echoing(first), echoing(second) }
    body(assert(first.address.port), assert(second.address.port))
    for _, task in ipairs(tasks) do
      task:cancel()
    end
    assert(first:close())
    assert(second:close())
  end)
end

--- The policy that grants `port` of 127.0.0.2 to the program on `database`.
--- `options` with `isolate` and `tmp` of `more` laid over its policy's,
--- started in "/", which is above every grant a root of isolate file holds.
local function with_more(options: Child.Options, more?: Sandbox.Policy): Child.Options
  if more == nil then return options end
  local given = assert(options.policy)
  return { ...options, cwd = "/", policy = { ...given, isolate = more.isolate, setup = { ...(given.setup or {}), tmp = (more.setup or {}).tmp } } }
end

local function granting(database: string, port: integer): Child.Options
  return { policy = { setup = { database = { path = database } }, grants = { { connect = "127.0.0.2:" .. tostring(port) } } }, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(60) }
end

--- A handle to a program that waits, which a test then ends in its own
--- way, started under a policy granting `port`; or nil and why where this
--- host gives no sandbox (a start refused for any other reason fails).
local function waiting(tmp: string, port: integer): Child.Handle?, string
  local options = { ...granting(sealed_client(tmp), port), stdout = "null", stderr = "null" }
  local handle, why = Child.start({ assert(Proc.executable()), "wait" }, options)
  if handle == nil then
    assert(ChildPolicy.unsandboxable(tostring(why)), "the start was refused: " .. tostring(why))
    return nil, tostring(why)
  end
  return handle, ""
end

--- Runs `body` in a task of a run with a handle to a program that waits,
--- and ends the test, skipped, where the host gives no sandbox. A skip
--- raised in the run would come out of it as the run's own failure.
local function while_waiting(tmp: string, body: function(handle: Child.Handle))
  local refusal: string? = nil
  Poll.run(function()
    local handle, why = waiting(tmp, 9)
    if handle == nil then
      refusal = why
      return
    end
    body(handle)
  end)
  local refusal_value = refusal
  if refusal_value ~= nil then Test.skip(refusal_value, ChildPolicy.need(refusal_value)) end
end

local gone = SyscallsFixture.gone

--- What the program says of its flows, and the port its servers left
--- ungranted: ends the test, skipped, where the host gives no sandbox.
local function flows(tmp: string, more?: Sandbox.Policy): {string:string}, integer
  local database = sealed_client(tmp)
  local said: {string:string}? = nil
  local refusal: string? = nil
  local other: integer? = nil
  serving(function(granted: integer, ungranted: integer)
    local result, why = Child.run({ assert(Proc.executable()), "flows", tostring(granted),
      tostring(ungranted) }, with_more(granting(database, granted), more))
    if result == nil then
      assert(ChildPolicy.unsandboxable(tostring(why)), "the start was refused: " .. tostring(why))
      refusal = tostring(why)
      return
    end
    assert(result.ok, "exit " .. tostring(result.code) .. ": " .. tostring(result.stderr))
    said, other = fixture.fields(assert(result.stdout)), ungranted
  end)
  local refusal_value = refusal
  if refusal_value ~= nil then Test.skip(refusal_value, ChildPolicy.need(refusal_value)) end
  return assert(said), assert(other)
end

--- Under isolate file with a tmp of its own (the agent's Linux shape), the
--- relay is handed the same grants: the /tmp the root makes drops no other.
local function test_a_granted_flow_echoes_under_isolate_file_and_tmp(tmp: string)
  local said = flows(tmp, { isolate = { "file" }, setup = { tmp = true } })
  assert(said["connect"] == "HTTP/1.1 200 Connection established", tostring(said["connect"]))
  assert(said["connect_echo"] == "echo:ping", tostring(said["connect_echo"]))
end

--- A granted flow reaches its server, in both protocols; one nothing
--- granted is refused with the grant that would open it; and the program's
--- own network holds no route of its own to the server.
local function test_a_granted_flow_echoes_and_an_ungranted_one_is_refused(tmp: string)
  local said, ungranted = flows(tmp)
  assert(assert(said["connect_ungranted"]):find(" 403 not granted: --connect 127.0.0.2:" .. tostring(ungranted), 1, true),
    tostring(said["connect_ungranted"]))
  assert(said["connect"] == "HTTP/1.1 200 Connection established", tostring(said["connect"]))
  assert(said["connect_echo"] == "echo:ping", tostring(said["connect_echo"]))
  assert(said["socks"] == "0" and said["socks_echo"] == "echo:ping", tostring(said["socks"]))
  assert(said["socks_ungranted"] ~= "0" and said["socks_ungranted_echo"] == nil,
    tostring(said["socks_ungranted"]))
  assert(said["connect_ungranted_echo"] == nil, "an ungranted flow went through")
  assert(assert(said["direct"]):find("refused", 1, true),
    "the program's network is its own: " .. tostring(said["direct"]))
end

--- The program is pointed at the relay by every variable a proxy client
--- reads, and its own network (the policy's loopback) is left direct.
local function test_the_program_is_given_the_proxy_environment(tmp: string)
  local said = flows(tmp)
  for name, value in pairs(RelayConfig.proxy_env({}, nil, nil, { "127.0.0.2:1" })) do
    assert(said["env_" .. name] == value, name .. " is " .. tostring(said["env_" .. name]))
  end
  assert(said["env_HTTPS_PROXY"] == "http://127.0.0.1:3128" and said["env_ALL_PROXY"] == "socks5h://127.0.0.1:1080" and
      said["env_NO_PROXY"] == "localhost,127.0.0.1,::1" and said["env_NODE_USE_ENV_PROXY"] == "1",
    "the variables are the relay's")
end

--- Once the program has been waited for, its relay is ended and reaped.
local function test_the_relay_is_gone_once_the_program_is_waited_for(tmp: string)
  while_waiting(tmp, function(handle: Child.Handle)
    local relay = assert(handle._relay, "the start runs a relay")
    assert(not gone(relay.pid), "the relay runs while the program does")
    assert(handle:stop())
    local result = assert(handle:wait(Clock.seconds(20)))
    assert(result.signal == sys.SIGTERM and result.relay_died == nil, "the program was ended, not for its relay")
    assert(gone(relay.pid), "the relay is gone after the wait")
    assert(handle._relay == nil, "the handle let go of it")
  end)
end

--- A handle dropped unwaited ends the program and its relay too.
local function test_a_dropped_handle_ends_the_relay(tmp: string)
  local relay_pid: integer? = nil
  local program_pid: integer? = nil
  while_waiting(tmp, function(handle: Child.Handle)
    local relay, program = assert(handle._relay).pid, handle.pid
    relay_pid, program_pid = relay, program
    assert(not gone(relay) and not gone(program))
  end)
  collectgarbage()
  collectgarbage()
  local relay, program = assert(relay_pid), assert(program_pid)
  assert(gone(relay), "the relay outlived its handle")
  assert(gone(program), "the program outlived its handle")
end

--- A relay whose standard input closes ends, which leaves the program no
--- way out, so it is ended at the next wait, and its Result says why
--- (`relay_died`); so is one that dies.
local function test_a_relay_that_ends_ends_its_program(tmp: string)
  while_waiting(tmp, function(first: Child.Handle)
    local relay = assert(first._relay)
    assert(assert(relay.stdin_stream):close())
    local result = assert(first:wait(Clock.seconds(20)))
    assert(result.signal == sys.SIGKILL and not result.timed_out and result.relay_died == true,
      "the program was ended for its relay: " .. tostring(result.signal))
    assert(gone(relay.pid), "the relay ended with its input")
  end)
  while_waiting(tmp, function(second: Child.Handle)
    local killed = assert(second._relay)
    assert(sys.kill(killed.pid, sys.SIGKILL))
    local after = assert(second:wait(Clock.seconds(20)))
    assert(after.signal == sys.SIGKILL and not after.timed_out and after.relay_died == true,
      "the program was ended for its relay: " .. tostring(after.signal))
    assert(gone(killed.pid))
  end)
end

--- The host's own addresses the relay is told include the worker's loopback.
local function test_the_hosts_own_addresses_are_read_from_proc(_tmp: string)
  local found = assert(RelayConfig.host_addresses())
  local seen = false
  for _, address in ipairs(found) do
    if address == "127.0.0.1" then seen = true end
  end
  assert(seen, "127.0.0.1 is among: " .. table.concat(found, " "))
end

--- Starts a program under a policy with `connect` and says what the start
--- returned, and which of this process's children are still running after it.
local STARTER <const> = [==[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
return function(argv: {string}): integer
  local started, why = Child.start({ assert(Proc.executable()), "wait" }, { timeout_ns = Child.FOREVER, policy = {
    setup = { database = { path = (argv[1] or ""), sha256 = nil } }, grants = { { connect = "127.0.0.2:9" } } }, stdout = "null", stderr = "null" })
  local pid = sys.getpid()
  local running: mut {string} = {}
  local children, _ = Fs.read("/proc/" .. tostring(pid) .. "/task/" .. tostring(pid) .. "/children")
  for child in (children or ""):gmatch("%d+") do
    local stat, _ = Fs.read("/proc/" .. child .. "/stat")
    local state = (stat or ""):match("%) (%a)")
    if state ~= "Z" then running[#running + 1] = child .. ":" .. tostring(state) end
  end
  local left: mut {string} = {}
  for _, name in ipairs((assert(Fs.list(sys.getenv("TMPDIR") or "/tmp")))) do
    if name:find("^cosmic%-relay%-") then left[#left + 1] = name end
  end
  local _, _ = Fs.put(Fs.stdout, (if started == nil then "refused: " .. tostring(why) else "started" end) .. "\nrunning: " ..
    table.concat(running, ",") .. "\ndirectories: " .. table.concat(left, ","))
  return 0
end
]==]

--- A relay that will not serve fails the start, with the relay's own words,
--- and the program it was to serve is ended, not left running unserved.
--- The relay cannot use the caller's `https_proxy` here (a scheme it does
--- not speak), which it says on starting.
local function test_a_relay_that_will_not_serve_fails_the_start_and_ends_the_program(tmp: string)
  local script = tmp .. "/start.tl"
  assert(Fs.write(script, STARTER))
  local env = Test.environment()
  env["https_proxy"] = "https://proxy.test:3128"
  local started = Test.cosmic({ "--standalone", script, sealed_client(tmp) },
    { env = env, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.ok, "exit " .. tostring(result.code) .. ": " .. tostring(result.stderr))
  local said = assert(result.stdout)
  if said:find("Landlock", 1, true) or said:find("namespace", 1, true) then
    Test.skip(said, ChildPolicy.need(said))
  end
  assert(said:find("^refused: child: start: sandbox: relay: https_proxy has the scheme \"https\""), said)
  assert(said:find("running: \n", 1, true), "a program was left running: " .. said)
  assert(said:find("directories: $"), "the relay's database was left: " .. said)
end

--- An upstream proxy whose host does not resolve fails the start, naming
--- the host, with nothing left running: the starter resolves it once, and
--- a relay that could reach nothing through it serves nothing.
local function test_an_upstream_whose_host_does_not_resolve_fails_the_start(tmp: string)
  local script = tmp .. "/start.tl"
  assert(Fs.write(script, STARTER))
  local env = Test.environment()
  env["https_proxy"] = "http://proxy.invalid:3128"
  local started = Test.cosmic({ "--standalone", script, sealed_client(tmp) },
    { env = env, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.ok, "exit " .. tostring(result.code) .. ": " .. tostring(result.stderr))
  local said = assert(result.stdout)
  if said:find("Landlock", 1, true) or said:find("namespace", 1, true) then
    Test.skip(said, ChildPolicy.need(said))
  end
  assert(said:find("^refused: child: start: sandbox: relay: https_proxy's host proxy.invalid "), said)
  assert(said:find("running: \n", 1, true), "a program was left running: " .. said)
  assert(said:find("directories: $"), "the relay's database was left: " .. said)
end

--- Runs the flows of the program in a process of this program's own, which
--- starts it with `relay_log` as given, and says what that process's
--- standard error, where an "inherit" relay logs, held.
local FLOWS <const> = [==[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
return function(argv: {string}): integer
  local log: Child.RelayLog = if argv[4] == "inherit" then "inherit" else "null" end
  local result, why = Child.run({ assert(Proc.executable()), "flows", (argv[2] or ""), (argv[3] or "") }, { timeout_ns = Child.FOREVER,
    policy = { setup = { database = { path = (argv[1] or ""), sha256 = nil } }, grants = { { connect = "127.0.0.2:" .. (argv[2] or "") } } },
    stdout = "capture", stderr = "capture", relay_log = log })
  assert(result, why)
  local _, _ = Fs.put(Fs.stdout, assert(result.stdout))
  return 0
end
]==]

--- A relay's decision lines go to this process's standard error where
--- `relay_log` is "inherit", and nowhere by default.
local function test_the_relays_log_goes_where_the_start_says(tmp: string)
  local script = tmp .. "/flows.tl"
  assert(Fs.write(script, FLOWS))
  local database = sealed_client(tmp)
  local errors: mut {string:string} = {}
  local refusal: string? = nil
  serving(function(granted: integer, ungranted: integer)
    for _, log in ipairs({ "inherit", "null" }) do
      local started = Test.cosmic({ "--standalone", script, database, tostring(granted),
        tostring(ungranted), log }, { env = Test.environment(), stdout = "capture",
          stderr = "capture", timeout_ns = Clock.seconds(60) })
      local result = assert(Child.run(started.argv, started.options))
      if not result.ok and ChildPolicy.unsandboxable(result.stderr or "") then
        refusal = result.stderr
        return
      end
      assert(result.ok, "exit " .. tostring(result.code) .. ": " .. tostring(result.stderr))
      errors[log] = assert(result.stderr)
      assert(fixture.fields(assert(result.stdout))["connect_echo"] == "echo:ping", "the flow was served")
    end
    assert(assert(errors["inherit"]):find("not granted: --connect 127.0.0.2:" .. tostring(ungranted), 1, true),
      "the refusal is logged: " .. tostring(errors["inherit"]))
    assert(assert(errors["inherit"]):find("connect 127.0.0.2:" .. tostring(granted) .. ": allowed", 1, true),
      "the granted flow is logged: " .. tostring(errors["inherit"]))
  end)
  local refusal_value = refusal
  if refusal_value ~= nil then Test.skip(refusal_value, ChildPolicy.need(refusal_value)) end
  assert(not assert(errors["null"]):find("not granted", 1, true), "the log was dropped: " .. tostring(errors["null"]))
end

--- A descriptor of this process as `relay_log` gets the relay's decision
--- lines, and nothing reaches this process's standard error: the way a
--- caller whose own standard error is a terminal, which a sandboxed relay
--- may not hold, shows them.
local function test_the_relays_log_goes_to_a_descriptor_the_caller_gives(tmp: string)
  local database = sealed_client(tmp)
  assert(sys.mkfifo(tmp .. "/log", 384))
  local reader = assert(sys.open(tmp .. "/log", sys.O_RDONLY | sys.O_NONBLOCK, 0))
  local writer = assert(sys.open(tmp .. "/log", sys.O_WRONLY, 0))
  local refusal: string? = nil
  local program_stderr: string? = nil
  serving(function(granted: integer, ungranted: integer)
    local options = { ...granting(database, granted), relay_log = writer }
    local result, why = Child.run({ assert(Proc.executable()), "flows", tostring(granted), tostring(ungranted) },
      options)
    if result == nil then
      assert(ChildPolicy.unsandboxable(tostring(why)), "the start was refused: " .. tostring(why))
      refusal = tostring(why)
      return
    end
    assert(result.ok, "exit " .. tostring(result.code) .. ": " .. tostring(result.stderr))
    program_stderr = result.stderr
    local lines = assert(sys.read(reader, 65536))
    assert(lines:find("not granted: --connect 127.0.0.2:" .. tostring(ungranted), 1, true), "the refusal is in it: " .. lines)
    assert(lines:find("connect 127.0.0.2:" .. tostring(granted) .. ": allowed", 1, true), "the flow is in it: " .. lines)
  end)
  assert(sys.close(reader))
  assert(sys.close(writer))
  local refusal_value = refusal
  if refusal_value ~= nil then Test.skip(refusal_value, ChildPolicy.need(refusal_value)) end
  assert(not tostring(program_stderr):find("not granted", 1, true), "the program's own standard error holds no line")
end

--- The directories of a start's making that are in the temporary directory.
local function relay_directories(): {string}
  local found: mut {string} = {}
  for _, name in ipairs((assert(Fs.list(sys.getenv("TMPDIR") or "/tmp")))) do
    if name:find("^cosmic%-relay%-") then found[#found + 1] = name end
  end
  return found
end

--- A terminal as the relay's log is refused naming the option, with nothing
--- left running (test/terminal/relay.tl does this where no pty is given).
local function test_a_terminal_or_a_kept_descriptor_is_no_place_for_the_relays_log(tmp: string)
  local database = sealed_client(tmp)
  local opened, pty_why = sys.openpty()
  if opened == nil then Test.skip("no pty: " .. pty_why) end
  local pty = assert(opened)
  local options = { ...granting(database, 9), relay_log = pty.slave }
  local started, why = Child.start({ assert(Proc.executable()), "wait" }, options)
  assert(sys.close(pty.slave))
  assert(sys.close(pty.master))
  if started ~= nil then
    assert(started:stop())
    assert(false, "a start with a terminal as the relay's log went on")
  end
  if ChildPolicy.unsandboxable(tostring(why)) then
    Test.skip(tostring(why), ChildPolicy.need(tostring(why)))
  end
  assert(why.message:find("relay_log " .. tostring(pty.slave) .. " is a terminal", 1, true), why)
  assert(#relay_directories() == 0, "the relay's database was left")
end

--- A descriptor this program keeps for itself, where one is to be found,
--- is refused as the relay's log, not raised on.
local function test_a_descriptor_the_program_keeps_is_no_place_for_the_relays_log(tmp: string)
  local database = sealed_client(tmp)
  local tried = 0
  for fd = 3, 255 do
    local looked, _ = pcall(sys.isatty, fd)
    if not looked then
      local kept = { ...granting(database, 9), relay_log = fd }
      local refused, refusal = Child.start({ assert(Proc.executable()), "wait" }, kept)
      assert(refused == nil and refusal.message:find("relay_log " .. tostring(fd) .. " is a descriptor this program keeps", 1, true) ~= nil,
        tostring(refusal))
      tried = tried + 1
    end
  end
  if tried == 0 then Test.skip("this program keeps no descriptor for itself here") end
end

--- The relay's database is removed before the program exists, so a program
--- that can write where it was made has nothing to swap; and nothing of it
--- is left once the program is gone.
local function test_the_relays_database_is_gone_while_the_program_runs(tmp: string)
  while_waiting(tmp, function(handle: Child.Handle)
    assert(#relay_directories() == 0, "the database is still on disk: " .. table.concat(relay_directories(), " "))
    assert(handle:stop())
    assert(handle:wait(Clock.seconds(20)))
  end)
  assert(#relay_directories() == 0)
end

--- A policy with no `connect` starts no relay and sets no proxy variable;
--- neither the program nor the relay holds a descriptor of this process's
--- that it did not give: an open file of the test is in neither's table, and
--- the program holds no socket.
local function test_no_connect_means_no_relay_and_no_extra_descriptors(tmp: string)
  local database = sealed_client(tmp)
  local plain, why = Child.run({ assert(Proc.executable()), "env" }, { policy = { setup = { database = { path = database } } },
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  if plain == nil then
    assert(ChildPolicy.unsandboxable(tostring(why)), "the start was refused: " .. tostring(why))
    Test.skip(tostring(why), ChildPolicy.need(tostring(why)))
  end
  assert(plain ~= nil and plain.ok, tostring(plain ~= nil and plain.stderr)) -- checked: or_mix
  for name, value in pairs(fixture.fields(assert(plain.stdout))) do
    assert(value == "nil", name .. " is set without connect: " .. value)
  end
  local kept = tmp .. "/kept"
  local fd = assert(sys.open(kept, sys.O_CREAT | sys.O_RDWR, 420))
  local given = granting(database, 9)
  local options = { ...given, policy = { ...assert(given.policy), grants = { { path = "/proc", letters = "r" } } } }
  local program = assert(Child.run({ assert(Proc.executable()), "fds" }, options))
  assert(program.ok, tostring(program.stderr))
  local held = fixture.fields(assert(program.stdout))
  assert(held["fd_0"] ~= nil and held["fd_1"] ~= nil and held["fd_2"] ~= nil, "the program lists its descriptors")
  for name, target in pairs(held) do
    assert(not target:find("socket:", 1, true), name .. " is a socket: " .. target)
    assert(not target:find(kept, 1, true), name .. " is this process's file: " .. target)
  end
  while_waiting(tmp, function(handle: Child.Handle)
    local relay = assert(handle._relay)
    local names, _ = Fs.list("/proc/" .. tostring(relay.pid) .. "/fd")
    assert(names ~= nil, "the relay's descriptors are readable")
    for _, name in ipairs(names) do
      local target, _ = sys.readlink("/proc/" .. tostring(relay.pid) .. "/fd/" .. name)
      assert(target == nil or not target:find(kept, 1, true), "the relay holds this process's file")
    end
    assert(handle:stop())
    assert(handle:wait(Clock.seconds(20)))
  end)
  assert(sys.close(fd))
end

--- An upstream proxy at a port of 127.0.0.2, as a task of the run: it
--- records each request's first line in `asked`, says yes, and echoes.
local function upstream_proxy(asked: mut {string}): Net.Listener, Poll.Task
  local listener = assert(Net.listen(Net.tcp("127.0.0.2", 0)))
  local proxy = Poll.spawn(function()
    while true do
      local conn, _ = listener:accept()
      if conn == nil then return end
      Poll.spawn(function()
        local head = ""
        while not head:find("\r\n\r\n", 1, true) do
          local data, _ = conn:read(4096)
          if data == nil or data == false then break end
          head = head .. data
        end
        table.insert(asked, head:match("^[^\r]*") or "")
        local _, _ = conn:write("HTTP/1.1 200 Connection established\r\n\r\n")
        local data, _ = conn:read(4)
        if data is string then
          local _, _ = conn:write("echo:" .. data)
        end
        local _, _ = conn:close()
      end)
    end
  end)
  return listener, proxy
end

--- An upstream proxy the caller names by address is reached by the relay:
--- the program's flow goes to it, and it is asked to CONNECT to the
--- target.
local function test_the_upstream_proxy_is_reached_by_the_relay(tmp: string)
  local script = tmp .. "/flows.tl"
  assert(Fs.write(script, FLOWS))
  local database = sealed_client(tmp)
  local asked: mut {string} = {}
  local said: {string:string}? = nil
  local refusal: string? = nil
  serving(function(granted: integer, ungranted: integer)
    local listener, proxy = upstream_proxy(asked)
    local env = Test.environment()
    env["https_proxy"] = "http://127.0.0.2:" .. tostring(assert(listener.address.port))
    local started = Test.cosmic({ "--standalone", script, database, tostring(granted),
      tostring(ungranted), "null" }, { env = env, stdout = "capture", stderr = "capture",
        timeout_ns = Clock.seconds(60) })
    local result = assert(Child.run(started.argv, started.options))
    proxy:cancel()
    assert(listener:close())
    if not result.ok and ChildPolicy.unsandboxable(result.stderr or "") then
      refusal = result.stderr
      return
    end
    assert(result.ok, "exit " .. tostring(result.code) .. ": " .. tostring(result.stderr))
    said = fixture.fields(assert(result.stdout))
  end)
  local refusal_value = refusal
  if refusal_value ~= nil then Test.skip(refusal_value, ChildPolicy.need(refusal_value)) end
  local fields_said = assert(said)
  assert(fields_said["connect"] == "HTTP/1.1 200 Connection established" and fields_said["connect_echo"] == "echo:ping",
    tostring(fields_said["connect"]) .. " " .. tostring(fields_said["connect_echo"]))
  assert(#asked >= 1 and asked[1]:find("^CONNECT 127%.0%.0%.2:%d+ HTTP/1%.1$") ~= nil, table.concat(asked, " | "))
end

--- Starts the program, answering for what no grant matches: "once" twice
--- for a.test, "run" for b.test, no else; says what the program said and
--- then each question.
local ASKED <const> = [==[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
return function(argv: {string}): integer
  Poll.run(function()
    local asked = ""
    local result, why = Child.run({ assert(Proc.executable()), "asked", "a.test:443", "a.test:443", "b.test:443",
        "b.test:443", "c.test:443", "127.0.0.2:80", "granted.test:443" }, {
      timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture",
      policy = { setup = { database = { path = argv[1] or "" } }, grants = { { connect = "granted.test:443" } } },
      ask_connect = function(host: string, port: integer): Child.Approval?
        asked = asked .. ("%s:%d "):format(host, port)
        return if host == "a.test" then "once" elseif host == "b.test" then "run" else nil end
      end,
    })
    assert(result, tostring(why))
    local _, _ = Fs.put(Fs.stdout, assert(result.stdout) .. "asked\t" .. asked .. "\n")
  end)
  return 0
end
]==]

--- A host no grant names reaches the starter's callback: a yes for once
--- opens one connection and the next asks again, a yes for the run asks no
--- more, a no is refused, and an address the relay refuses is not asked
--- about. An upstream proxy stands in for the public network, which the
--- worker has none of.
local function test_an_ungranted_host_is_asked_of_the_starter(tmp: string)
  local script = tmp .. "/asked.tl"
  assert(Fs.write(script, ASKED))
  local database = sealed_client(tmp)
  local reached: mut {string} = {}
  local ended: Child.Result? = nil
  Poll.run(function()
    local listener, proxy = upstream_proxy(reached)
    local env = Test.environment()
    env["https_proxy"] = "http://127.0.0.2:" .. tostring(assert(listener.address.port))
    local started = Test.cosmic({ "--standalone", script, database },
      { env = env, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
    ended = assert(Child.run(started.argv, started.options))
    proxy:cancel()
    assert(listener:close())
  end)
  local result = assert(ended)
  local trouble = result.stderr or ""
  if not result.ok and ChildPolicy.unsandboxable(trouble) then Test.skip(trouble) end
  assert(result.ok, "exit " .. tostring(result.code) .. ": " .. trouble)
  local said = fixture.fields(assert(result.stdout))
  assert(said["asked"] == "a.test:443 a.test:443 b.test:443 c.test:443 ", tostring(said["asked"]))
  for i, target in ipairs({ "a.test:443", "a.test:443", "b.test:443", "b.test:443" }) do
    local key = tostring(i) .. "_" .. target
    assert(said[key] == "HTTP/1.1 200 Connection established" and said[key .. "_echo"] == "echo:ping", key .. " " .. tostring(said[key]))
  end
  local refused, address = assert(said["5_c.test:443"]), assert(said["6_127.0.0.2:80"])
  assert(refused:find("403 not granted: --connect c.test:443 (asked: refused)", 1, true) ~= nil, refused)
  assert(address:find("403 not granted: --connect 127.0.0.2:80", 1, true) ~= nil, address)
  assert(said["7_granted.test:443"] == "HTTP/1.1 200 Connection established")
  assert(#reached == 5, table.concat(reached, " | "))
end

--- A start with `ask_connect` outside a run has nothing to answer it, with a
--- `connect` or without one.
local function test_a_start_that_cannot_ask_is_refused(tmp: string)
  local options: Child.Options = { ...granting(sealed_client(tmp), 9), ask_connect = function(_: string, _: integer): Child.Approval?
    return nil
  end }
  local child, why = Child.start({ assert(Proc.executable()), "wait" }, options)
  assert(child == nil, "a start that asks outside a run started")
  if ChildPolicy.unsandboxable(tostring(why)) then Test.skip(tostring(why)) end
  assert(tostring(why):find("in a task of Poll.run", 1, true) ~= nil, tostring(why))
  local bare: Child.Options = { ...options, policy = { ...assert(options.policy), grants = {} } }
  local none, no_connect = Child.start({ assert(Proc.executable()), "wait" }, bare)
  assert(none == nil and tostring(no_connect):find("in a task of Poll.run", 1, true) ~= nil, tostring(no_connect))
end

--- The reply of a name server that knows `svc.test` at 127.0.0.2 alone.
local function dns_answer(query: string): string
  local asked = DnsQuestion.question(query)
  local id = string.unpack(">I2", query)
  local head = query:sub(13, asked.after)
  if asked.name ~= "svc.test" then
    return string.pack(">I2I2I2I2I2I2", id, 0x8183, 1, 0, 0, 0) .. head
  end
  if asked.qtype ~= 1 then return string.pack(">I2I2I2I2I2I2", id, 0x8180, 1, 0, 0, 0) .. head end
  return string.pack(">I2I2I2I2I2I2", id, 0x8180, 1, 1, 0, 0) .. head ..
    string.pack(">I2I2I2I4s2", 0xC00C, 1, 1, 60, string.char(127, 0, 0, 2))
end

--- Calls `body` with `server` standing for the system's name servers in this process, which starts the relay. The
--- member is fixed to checked code, so a chunk swaps it.
local function with_name_server(server: Resolv.Endpoint, body: function())
  local swap = assert(load("local module, member = ... local real = module.nameservers " ..
      "module.nameservers = member return real", "=swap"))
  local real = swap(Resolv, function(_?: string): {Resolv.Endpoint}?, string
    return { server }, ""
  end)
  local ok, trouble = pcall(body)
  local _ = swap(Resolv, real)
  if not ok then error(trouble, 0) end
end

--- The relay, held by its own policy, resolves a granted name by asking
--- the name servers its starter read, here a stub of this test's own; it
--- never asks for a name nothing grants.
local function test_the_relay_resolves_through_the_name_servers_its_starter_read(tmp: string)
  local database = sealed_client(tmp)
  local queries: mut {string} = {}
  local said: {string: string}? = nil
  local refusal: string? = nil
  local granted_target = ""
  serving(function(granted: integer, _ungranted: integer)
    local udp = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local stub = Poll.spawn(function()
      while true do
        local packet, _ = udp:receive()
        if packet == nil then return end
        local asked = DnsQuestion.question(packet.data)
        table.insert(queries, tostring(asked.qtype) .. " " .. asked.name)
        assert(udp:send(dns_answer(packet.data), packet.address))
      end
    end)
    local port = tostring(granted)
    granted_target = "svc.test:" .. port
    local result: Child.Result? = nil
    local why = ""
    with_name_server({ host = "127.0.0.1", port = assert(udp.address.port) }, function()
      local ran, trouble = Child.run({ assert(Proc.executable()), "targets", granted_target, "unknown.test:" .. port,
        "ungranted.test:" .. port }, {
          policy = { setup = { database = { path = database } }, grants = { { connect = granted_target },
            { connect = "unknown.test:" .. port }, { connect = "127.0.0.2:" .. port } } },
          stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60),
        })
      result, why = ran, tostring(trouble)
    end)
    stub:cancel()
    local _, _ = udp:close()
    local ended = result
    if ended == nil then
      assert(ChildPolicy.unsandboxable(why), "the start was refused: " .. why)
      refusal = why
      return
    end
    assert(ended.ok, "exit " .. tostring(ended.code) .. ": " .. tostring(ended.stderr))
    said = fixture.fields(assert(ended.stdout))
  end)
  local refusal_value = refusal
  if refusal_value ~= nil then Test.skip(refusal_value, ChildPolicy.need(refusal_value)) end
  local fields = assert(said)
  assert(fields[granted_target] == "HTTP/1.1 200 Connection established", tostring(fields[granted_target]))
  assert(fields[granted_target .. "_echo"] == "echo:ping", tostring(fields[granted_target .. "_echo"]))
  local port = granted_target:match("%d+$") or ""
  local unknown, ungranted = assert(fields["unknown.test:" .. port]), assert(fields["ungranted.test:" .. port])
  assert(unknown:find(" 502 could not resolve unknown.test", 1, true) ~= nil, unknown)
  assert(ungranted:find(" 403 not granted", 1, true) ~= nil, ungranted)
  table.sort(queries)
  assert(table.concat(queries, ",") == "1 svc.test,1 unknown.test,28 svc.test,28 unknown.test", table.concat(queries, ","))
end

--- Starts the program with a route for `localhost:5432` to the echo server
--- at the port it is given, and says what the program said.
local ROUTED <const> = [==[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local type Stream = require("cosmic.stream")
return function(argv: {string}): integer
  local port = assert(math.tointeger(tonumber(argv[2] or "")))
  Poll.run(function()
    local result, why = Child.run({ assert(Proc.executable()), "targets", "localhost:5432", "localhost:5433" }, {
      timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture",
      policy = { setup = { database = { path = argv[1] or "" } },
        grants = { { connect = "localhost:5432" }, { connect = "localhost:5433" } } },
      route_failed = function(host: string, at: integer, failure: Failure)
        local _, _ = Fs.put(Fs.stderr, ("%s:%d %s\n"):format(host, at, tostring(failure)))
      end,
      routes = { ["localhost:5432"] = function(_: string, _: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
        local conn, failure = Net.connect(Net.tcp("127.0.0.2", port), { timeout_ns = timeout_ns })
        if conn == nil then return nil, failure end
        local duplex: Stream.Duplex = conn
        return duplex
      end },
    })
    assert(result, tostring(why))
    local _, _ = Fs.put(Fs.stdout, assert(result.stdout))
  end)
  return 0
end
]==]

--- A route of a loopback name is reached where the caller names an
--- upstream proxy too, which is not asked for it; a loopback name with no
--- route is refused there.
local function test_a_routed_localhost_is_reached_behind_an_upstream_proxy(tmp: string)
  local script = tmp .. "/routed.tl"
  assert(Fs.write(script, ROUTED))
  local database = sealed_client(tmp)
  local ended: Child.Result? = nil
  serving(function(granted: integer, _ungranted: integer)
    local upstream = assert(Net.listen(Net.tcp("127.0.0.2", 0)))
    local env = Test.environment()
    env["https_proxy"] = "http://127.0.0.2:" .. tostring(assert(upstream.address.port))
    local started = Test.cosmic({ "--standalone", script, database, tostring(granted) },
      { env = env, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
    ended = assert(Child.run(started.argv, started.options))
    assert(upstream:close())
  end)
  local result = assert(ended)
  if not result.ok and ChildPolicy.unsandboxable(result.stderr or "") then
    Test.skip(result.stderr or "", ChildPolicy.need(result.stderr or ""))
  end
  assert(result.ok, "exit " .. tostring(result.code) .. ": " .. tostring(result.stderr))
  local said = fixture.fields(assert(result.stdout))
  assert(said["localhost:5432"] == "HTTP/1.1 200 Connection established", tostring(said["localhost:5432"]))
  assert(said["localhost:5432_echo"] == "echo:ping", tostring(said["localhost:5432_echo"]))
  assert(assert(said["localhost:5433"]):find("is not relayed through the upstream proxy", 1, true) ~= nil, said["localhost:5433"])
end

--- Why a routed connection was not made is told to the starter alone.
local function test_a_failed_route_is_told_to_its_starter(tmp: string)
  local script = tmp .. "/routed.tl"
  assert(Fs.write(script, ROUTED))
  -- A port nothing listens on.
  local shut = assert(Net.listen(Net.tcp("127.0.0.2", 0)))
  local port = assert(shut.address.port)
  assert(shut:close())
  local started = Test.cosmic({ "--standalone", script, sealed_client(tmp), tostring(port) },
    { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  local told = result.stderr or ""
  if not result.ok and ChildPolicy.unsandboxable(told) then
    Test.skip(told, ChildPolicy.need(told))
  end
  assert(result.ok, "exit " .. tostring(result.code) .. ": " .. told)
  assert(told:find("localhost:5432 ", 1, true) ~= nil and told:find("127.0.0.2:" .. tostring(port), 1, true) ~= nil, told)
  local said = assert(result.stdout)
  assert(said:find("connection refused", 1, true) ~= nil and said:find("127.0.0.2", 1, true) == nil, said)
end

--- A tailnet of two: this node, and `db`, tagged `tag:db`.
local function status(): Tailscale.Status
  local function peer(id: string, user: integer, addresses: {string}, tags: {string}): Tailscale.Peer
    return {
      id = id, host_name = id, dns_name = id .. ".tail1234.ts.net", os = "linux", user_id = user,
      addresses = addresses, tags = tags, online = true, active = false, exit_node = false,
      exit_node_option = false, relay = "", direct = "",
    }
  end
  return {
    version = "cosmic", backend_state = "Running", addresses = { "100.64.0.1" }, health = {},
    tailnet = "tail1234.ts.net", magic_dns_suffix = "tail1234.ts.net", magic_dns = true, cert_domains = {},
    self = peer("box", 42, { "100.64.0.1" }, {}),
    peers = { peer("db", 9, { "100.64.0.9" }, { "tag:db" }) },
    users = { [42] = { id = 42, login_name = "will@example.com", display_name = "Will" },
      [9] = { id = 9, login_name = "tagged-devices", display_name = "Tagged Devices" } },
  }
end

--- A node that stands in for a cosmic.tailnet one: it dials `db`'s
--- address by connecting to `port` of 127.0.0.2, and records every dial.
local class StandInNode is TsStatus.Dialer
  port: integer
  dialled: mut {string}
  mut asked: integer
  --- The suffix the node has once it has been asked; nil to keep its own.
  later?: string

  function status(self): (Tailscale.Status) | (nil, Failure)
    self.asked = self.asked + 1
    local later = self.later
    if later ~= nil and self.asked > 1 then return { ...status(), magic_dns_suffix = later } end
    return status()
  end

  function dial_duplex(self, host: string, port: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
    local seen = host .. ":" .. tostring(port)
    self.dialled[#self.dialled + 1] = seen
    if host ~= "100.64.0.9" then
      return nil, Failure.new("tailnet: no node of the tailnet is named " .. host)
    end
    local conn, failure = Net.connect(Net.tcp("127.0.0.2", self.port), { timeout_ns = timeout_ns })
    if conn == nil then return nil, failure end
    local duplex: Stream.Duplex = conn
    return duplex
  end
end

--- A tag target resolves through the node and its connections go
--- through it; so does a MagicDNS name of the tailnet the policy grants.
--- A port no grant names is refused by the relay, never dialled; and the
--- echo server's own address, which the node reaches, is not the
--- program's.
local function test_a_tailnet_target_goes_through_the_node(tmp: string)
  local database = sealed_client(tmp)
  local said: {string: string}? = nil
  local refusal: string? = nil
  local dialled: {string} = {}
  Poll.run(function()
    local listener = assert(Net.listen(Net.tcp("127.0.0.2", 0)))
    local echo = echoing(listener)
    local node: StandInNode = { port = assert(listener.address.port), dialled = {}, asked = 0, later = nil }
    local result, why = Child.run({ assert(Proc.executable()), "targets", "100.64.0.9:5432", "db.tail1234.ts.net:5432",
      "100.64.0.9:5433", "127.0.0.2:" .. tostring(node.port) }, {
        policy = { setup = { database = { path = database } },
          grants = { { connect = "tag:db:5432" }, { connect = "db.tail1234.ts.net:5432" } } },
        tailnet = node, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60),
      })
    echo:cancel()
    assert(listener:close())
    if result == nil then
      assert(ChildPolicy.unsandboxable(tostring(why)), "the start was refused: " .. tostring(why))
      refusal = tostring(why)
      return
    end
    assert(result.ok, "exit " .. tostring(result.code) .. ": " .. tostring(result.stderr))
    said, dialled = fixture.fields(assert(result.stdout)), node.dialled
  end)
  local refusal_value = refusal
  if refusal_value ~= nil then Test.skip(refusal_value, ChildPolicy.need(refusal_value)) end
  local fields = assert(said)
  assert(fields["100.64.0.9:5432"] == "HTTP/1.1 200 Connection established", tostring(fields["100.64.0.9:5432"]))
  assert(fields["100.64.0.9:5432_echo"] == "echo:ping", tostring(fields["100.64.0.9:5432_echo"]))
  assert(fields["db.tail1234.ts.net:5432_echo"] == "echo:ping", tostring(fields["db.tail1234.ts.net:5432"]))
  assert(assert(fields["100.64.0.9:5433"]):find(" 403 not granted", 1, true), tostring(fields["100.64.0.9:5433"]))
  for name, value in pairs(fields) do
    if name:find("^127%.0%.0%.2:%d+$") then assert(value:find(" 403 ", 1, true), value) end
  end
  -- A name is dialled at its peer's address in the node's map.
  assert(table.concat(dialled, ",") == "100.64.0.9:5432,100.64.0.9:5432", table.concat(dialled, ","))
end

--- A start that pins its node's MagicDNS suffix makes no connection once
--- the node has another: the program is refused, and nothing is dialled.
local function test_a_node_that_changes_its_pinned_suffix_is_dialled_no_more(tmp: string)
  local database = sealed_client(tmp)
  local refusal: string? = nil
  Poll.run(function()
    local node: StandInNode = { port = 1, dialled = {}, asked = 0, later = "github.com" }
    local result, why = Child.run({ assert(Proc.executable()), "targets", "100.64.0.9:5432" }, {
      policy = { setup = { database = { path = database } }, grants = { { connect = "tag:db:5432" } } },
      tailnet = node, tailnet_suffix = "tail1234.ts.net", stdout = "capture", stderr = "capture",
      timeout_ns = Clock.seconds(60),
    })
    if result == nil then
      assert(ChildPolicy.unsandboxable(tostring(why)), "the start was refused: " .. tostring(why))
      refusal = tostring(why)
      return
    end
    local fields = fixture.fields(assert(result.stdout))
    local told = tostring(fields["100.64.0.9:5432"])
    assert(told:find("^HTTP/1%.1 50%d ") ~= nil, told)
    assert(#node.dialled == 0, table.concat(node.dialled, ","))
    assert(node.asked == 2, "the node was asked " .. tostring(node.asked) .. " times")
  end)
  local refused = refusal
  if refused ~= nil then Test.skip(refused, ChildPolicy.need(refused)) end
end

--- A start whose tailnet target the node routes runs in a task of
--- Poll.run, which serves the relay: one outside a run is refused,
--- naming the target, before anything starts.
local function test_a_routed_start_outside_a_run_is_refused(tmp: string)
  local node: StandInNode = { port = 1, dialled = {}, asked = 0, later = nil }
  local child, why = Child.start({ assert(Proc.executable()) }, {
    policy = { setup = { database = { path = (sealed_client(tmp)) } }, grants = { { connect = "tag:db:5432" } } },
    tailnet = node, stdout = "null", stderr = "null", timeout_ns = Clock.seconds(60),
  })
  assert(child == nil, "a routed start outside a run started")
  local message = tostring(why)
  if ChildPolicy.unsandboxable(message) and not message:find("Poll.run", 1, true) then
    Test.skip(message, ChildPolicy.need(message))
  end
  assert(message:find('connect "100.64.0.9:5432" goes through the tailnet node', 1, true) ~= nil, message)
  assert(#node.dialled == 0)
  assert(node.asked == 1, "the start read its node's status " .. tostring(node.asked) .. " times")
end

--- A connection the starter accepts where the child cannot listen is
--- passed to the sandboxed child over a passage (cosmic/net/passage.tl),
--- which takes it as at a listener of its own and is told its peer; a
--- connection the starter's `accept` refuses never reaches the child. Once
--- the child ends, serving ends.
local function test_a_passage_hands_the_child_what_the_starter_admits(tmp: string)
  local database = sealed_client(tmp)
  local said: {string: string}? = nil
  local refusal: string? = nil
  local refused_read: string = ""
  local reply: string = ""
  local client = ""
  local listen_port = 0
  Poll.run(function()
    local listener = assert(Net.listen(Net.tcp("127.0.0.2", 0)))
    listen_port = assert(listener.address.port)
    local gate = assert(Passage.open())
    local child, why = Child.start({ assert(Proc.executable()), "passage" }, {
      policy = { setup = { database = { path = database } } },
      fds = { [3] = gate.child_fd }, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60),
    })
    gate:started()
    if child == nil then
      assert(ChildPolicy.unsandboxable(tostring(why)), "the start was refused: " .. tostring(why))
      refusal = tostring(why)
      gate:close()
      assert(listener:close())
      return
    end
    local asked = 0
    local passing = Poll.spawn(function()
      gate:serve(listener, { accept = function(_: Net.Conn): boolean
        asked = asked + 1
        return asked > 1
      end })
    end)
    -- The first connection is refused: it ends with no byte.
    local first = assert(Net.connect(listener.address, { timeout_ns = Clock.seconds(20) }))
    assert(first:write("nope"))
    local got, _ = first:read(16)
    refused_read = if got is string then got else "(end)" end
    local _, _ = first:close()
    local second = assert(Net.connect(listener.address, { timeout_ns = Clock.seconds(20) }))
    local near = assert(second:address())
    client = tostring(near.host) .. ":" .. tostring(near.port)
    assert(second:write("ping"))
    while #reply < 10 do
      local chunk, _ = second:read(16)
      if not chunk is string then break end
      reply = reply .. chunk
    end
    local _, _ = second:close()
    local result = assert(child:wait())
    -- The child ended, so its end of the passage did: serving ends.
    assert(passing:join(Clock.seconds(10)))
    gate:close()
    assert(listener:close())
    assert(result.ok, "exit " .. tostring(result.code) .. ": " .. tostring(result.stderr))
    said = fixture.fields(assert(result.stdout))
  end)
  local refusal_value = refusal
  if refusal_value ~= nil then Test.skip(refusal_value, ChildPolicy.need(refusal_value)) end
  local fields = assert(said)
  assert(refused_read == "(end)", "a refused connection reached the child: " .. refused_read)
  assert(reply == "child:ping", reply)
  assert(fields["peer"] == client, tostring(fields["peer"]) .. " is not " .. client)
  assert(fields["at"] == "127.0.0.2:" .. tostring(listen_port), tostring(fields["at"]))
end

--- A network of sandboxes: child A's `connect` target `b:8080` is routed
--- by this process to child B's passage, so A reaches B with no network
--- of the host's between them; B is told the connection came from `a`.
--- A route naming no connect target of the policy fails the start.
local function test_one_child_reaches_another_through_a_route(tmp: string)
  local database = sealed_client(tmp)
  local said_a: {string: string}? = nil
  local said_b: {string: string}? = nil
  local refusal: string? = nil
  Poll.run(function()
    local gate = assert(Passage.open())
    local b, b_why = Child.start({ assert(Proc.executable()), "passage" }, {
      policy = { setup = { database = { path = database } } },
      fds = { [3] = gate.child_fd }, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60),
    })
    gate:started()
    if b == nil then
      assert(ChildPolicy.unsandboxable(tostring(b_why)), "the start was refused: " .. tostring(b_why))
      refusal = tostring(b_why)
      gate:close()
      return
    end
    local stray, stray_why = Child.run({ assert(Proc.executable()), "targets", "b:8080" }, {
      policy = { setup = { database = { path = database } }, grants = { { connect = "b:8080" } } },
      routes = { ["c:8080"] = gate:route() }, stdout = "null", stderr = "null", timeout_ns = Clock.seconds(60),
    })
    assert(stray == nil and tostring(stray_why):find('routes "c:8080" is no connect target', 1, true) ~= nil,
      tostring(stray_why))
    local wide, wide_why = Child.run({ assert(Proc.executable()), "targets", "b:8080" }, {
      policy = { setup = { database = { path = database } }, grants = { { connect = "b:*" } } },
      routes = { ["b:*"] = gate:route() }, stdout = "null", stderr = "null", timeout_ns = Clock.seconds(60),
    })
    assert(wide == nil and tostring(wide_why):find("names no single host and port", 1, true) ~= nil, tostring(wide_why))
    local twice, twice_why = Child.run({ assert(Proc.executable()), "targets", "b:8080" }, {
      policy = { setup = { database = { path = database } }, grants = { { connect = "b:8080" } } },
      routes = { ["b:8080"] = gate:route(), ["B.:8080"] = gate:route() }, stdout = "null", stderr = "null",
      timeout_ns = Clock.seconds(60),
    })
    assert(twice == nil and tostring(twice_why):find("name one target", 1, true) ~= nil, tostring(twice_why))
    local bare, bare_why = Child.run({ assert(Proc.executable()), "targets", "b:8080" }, {
      policy = { setup = { database = { path = database } } },
      routes = { ["b:8080"] = gate:route() }, stdout = "null", stderr = "null", timeout_ns = Clock.seconds(60),
    })
    assert(bare == nil and tostring(bare_why):find("grants no connect", 1, true) ~= nil, tostring(bare_why))
    -- A name in another case, with a final dot, is the routed target; a
    -- granted port no route names is not routed, and never reaches B.
    local a, a_why = Child.run({ assert(Proc.executable()), "targets", "b:9090", "B.:8080" }, {
      policy = { setup = { database = { path = database } }, grants = { { connect = "b:8080" }, { connect = "b:9090" } } },
      routes = { ["b:8080"] = gate:route(Net.tcp("a", 0)) },
      stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60),
    })
    local result_b = assert(b:wait())
    gate:close()
    local ran_a = assert(a, a_why)
    assert(ran_a.ok, "a: exit " .. tostring(ran_a.code) .. ": " .. tostring(ran_a.stderr))
    assert(result_b.ok, "b: exit " .. tostring(result_b.code) .. ": " .. tostring(result_b.stderr))
    said_a, said_b = fixture.fields(assert(ran_a.stdout)), fixture.fields(assert(result_b.stdout))
  end)
  local refusal_value = refusal
  if refusal_value ~= nil then Test.skip(refusal_value, ChildPolicy.need(refusal_value)) end
  local fields_a, fields_b = assert(said_a), assert(said_b)
  assert(fields_a["B.:8080"] == "HTTP/1.1 200 Connection established", tostring(fields_a["B.:8080"]))
  assert(fields_a["B.:8080_echo"] == "child:pin", tostring(fields_a["B.:8080_echo"]))
  assert(fields_a["b:9090"] ~= "HTTP/1.1 200 Connection established", "an unrouted port was connected")
  assert(fields_b["peer"] == "a:0", tostring(fields_b["peer"]))
end

--- What the program says of a GET of `url` (its `fetch` mode), started
--- under a policy granting `target` with `loopback` as its own network's
--- addresses: ends the test, skipped, where the host gives no sandbox.
local function fetched(tmp: string, target: string, url: string, loopback?: {string}): {string:string}
  local grants: mut {Sandbox.Grant} = { { connect = target } }
  for _, address in ipairs(loopback or {}) do
    grants[#grants + 1] = { loopback = address }
  end
  local result, why = Child.run({ assert(Proc.executable()), "fetch", url }, {
    policy = { setup = { database = { path = (sealed_client(tmp)) } }, grants = grants },
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  if result == nil then
    if ChildPolicy.unsandboxable(tostring(why)) then
      Test.skip(tostring(why), ChildPolicy.need(tostring(why)))
    end
    error("the start was refused: " .. tostring(why))
  end
  assert(result.ok, "exit " .. tostring(result.code) .. ": " .. tostring(result.stderr))
  return fixture.fields(assert(result.stdout))
end

--- Runs `body` with an HTTP server at a port of 127.0.0.1 of the worker's
--- network that responds to every request with "hello from the host".
local function serving_hello(body: function(port: integer))
  Net.with_loopback(function(conn: Net.Conn)
    local seen = ""
    while not seen:find("\r\n\r\n", 1, true) do
      local chunk, _ = conn:read(4096)
      if chunk == nil or chunk == false then break end
      seen = seen .. chunk
    end
    local _, _ = conn:write("HTTP/1.1 200 OK\r\nContent-Length: 19\r\nConnection: close\r\n\r\nhello from the host")
  end, body)
end

--- A client that honours the proxy environment reaches a service of the
--- host's own loopback that a `connect` target names, at 127.0.0.1: the
--- relay's `NO_PROXY` leaves that address out (internal/cosmic/relay_config.tl's
--- `proxy_env`), so the request goes to the relay, which reaches the
--- server in the worker's network; the program's own network does not.
local function test_a_proxy_client_reaches_a_granted_host_loopback_service(tmp: string)
  serving_hello(function(port: integer)
    local said = fetched(tmp, "127.0.0.1:" .. tostring(port), "http://127.0.0.1:" .. tostring(port) .. "/")
    assert(said["status"] == "200" and said["body"] == "hello from the host",
      tostring(said["status"]) .. ": " .. tostring(said["body"] or said["failed"]))
  end)
end

--- An address the policy declares under `loopback` stays direct: the
--- client dials it in the program's own network, where nothing listens,
--- and the relay is never asked (through it the request would get the
--- relay's 403 response, not a failure to connect).
local function test_a_declared_loopback_address_stays_direct(tmp: string)
  serving_hello(function(port: integer)
    local said = fetched(tmp, "127.0.0.1:" .. tostring(port), "http://127.0.0.2:" .. tostring(port) .. "/", { "127.0.0.2" })
    local failed = said["failed"] or ""
    assert(said["status"] == nil and failed:find("onnect", 1, true) ~= nil and failed:find("127.0.0.2", 1, true) ~= nil,
      tostring(said["status"]) .. ": " .. failed)
  end)
end
