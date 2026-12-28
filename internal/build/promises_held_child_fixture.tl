--- Test support for `spawn`'s `promises` tests: runs the fake built from internal/build/promises_held_child_fake.tl
--- in sandboxes, provides a host socket for it to connect to, and captures its output.

local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local root_fixture = require("internal.build.root_fixture")
local type raw_process = require("internal.cosmic.process")

local process = require("internal.cosmic.process")

local record promises_held_child_fixture
  --- What a case left on stdout and stderr, and how its program ended.
  record Outcome
    code: integer
    signal: integer
    said: string
  end

  --- A socket file of the host ([`host_socket`]) and its listener.
  record Socket
    path: string
    listener: Net.Listener
  end
end

local type Outcome = promises_held_child_fixture.Outcome

--- Returns an argv list starting with `program` followed by `args`.
function promises_held_child_fixture.argv_of(program: string, args: {string}): {string}
  local argv: mut {string} = { program }
  for _, word in ipairs(args) do
    argv[#argv + 1] = word
  end
  return argv
end

--- Runs `probe` with case `args` under no promises and the host's own PID namespace, capturing output in `tmp`.
--- Returns its output and how it ended.
function promises_held_child_fixture.under(tmp: string, probe: string, args: {string}): Outcome
  local path = tmp .. "/said"
  local output = assert(sys.open(path, sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  local pid = assert(process.spawn({ path = probe, argv = promises_held_child_fixture.argv_of(probe, args), stdout = output, stderr = output,
    sandbox = { promises = {} } }))
  local status = assert(process.waitpid(pid, false))
  local _, _ = sys.close(output)
  local got, _ = Fs.read(path)
  return { code = status.code, signal = status.signal, said = got or "" }
end

--- Runs the case `args` in a fake started with `sandbox` (including its `promises`) and returns its output and how it
--- ended. Skips the test if starting the fake is refused, because the kernel provides no sandbox of that kind and
--- only starting it can tell.
function promises_held_child_fixture.in_sandbox(tmp: string, probe: string, sandbox: raw_process.Sandbox, args: {string},
                                                fds?: {integer:integer}): Outcome
  local path = tmp .. "/said"
  local output = assert(sys.open(path, sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  local pid, trouble = process.spawn({ path = probe, argv = promises_held_child_fixture.argv_of(probe, args), cwd = "/", stdout = output, stderr = output,
    fds = fds, sandbox = sandbox })
  if pid == nil then
    local _, _ = sys.close(output)
    Test.skip("this host gives no such sandbox: " .. tostring(trouble))
  end
  local status = assert(process.waitpid(assert(pid), false))
  local _, _ = sys.close(output)
  local got, _ = Fs.read(path)
  return { code = status.code, signal = status.signal, said = got or "" }
end

--- Returns an isolated sandbox held to `grants`: its own root showing only the fake, with a Landlock ruleset over it,
--- and its own network namespace if `offline` is true.
function promises_held_child_fixture.rooted(probe: string, offline: boolean): raw_process.Sandbox
  return { offline = offline, promises = {},
    unveil = root_fixture.of{ reads = { probe, "/proc", "/dev/null" }, bare = true },
    grants = { { path = probe, access = "rx" } } }
end

--- Returns a sandbox like `rooted`, whose root shows its own /tmp of a mebibyte and each host file or directory in
--- `shown` at its own name.
function promises_held_child_fixture.rooted_with(probe: string, shown: {string}): raw_process.Sandbox
  local reads: mut {string} = { probe, "/proc", "/dev/null" }
  for _, path in ipairs(shown) do
    reads[#reads + 1] = path
  end
  return { ...promises_held_child_fixture.rooted(probe, true), unveil = root_fixture.of{ reads = reads } }
end

--- Creates a host socket file in an otherwise empty directory under `tmp` and returns its path and open listener.
function promises_held_child_fixture.host_socket(tmp: string): promises_held_child_fixture.Socket
  assert(Fs.mkdirs(tmp .. "/socks"))
  local path = tmp .. "/socks/host.sock"
  return { path = path, listener = assert(Net.listen(Net.unix(path), { timeout_ns = 1000000000 })) }
end

--- Returns true if `said` is the filter's refusal of the socket call, which a connect that reached the kernel is not.
function promises_held_child_fixture.refused(said: string): boolean
  return said:find("not permitted", 1, true) ~= nil
end

--- Returns a sandbox like [`rooted_with`] for a start that promises `nest`: no Landlock ruleset restricts it, so only
--- its root does.
function promises_held_child_fixture.nesting(probe: string, shown: {string}): raw_process.Sandbox
  return { ...promises_held_child_fixture.rooted_with(probe, shown), grants = nil, promises = { "nest" } }
end

return promises_held_child_fixture
