--- What the tests of `spawn`'s `promises` beside the namespaces a child
--- makes share (core/promises_held_child_test.tl, held by Landlock too, and
--- core/promises_nest_child_test.tl, by the namespaces alone): starting the
--- fake built from internal/build/promises_held_child_fake.tl and reading what its
--- case said. Test support.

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

--- `program` and the case `args` it runs, as its argv.
function promises_held_child_fixture.argv_of(program: string, args: {string}): {string}
  local argv: mut {string} = { program }
  for _, word in ipairs(args) do
    argv[#argv + 1] = word
  end
  return argv
end

--- Runs the case `args` in a fake held to no promise, in a directory of `tmp`'s: its
--- output and how it ended, with the host's own pid namespace.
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

--- Runs the case `args` in a fake started with `sandbox` (its `promises`
--- among them): its output and how it ended. Skips the test where the
--- start is refused, as the kernel gives no sandbox of that kind, which
--- only the start can tell.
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

--- A start that is isolated and held to `grants`: a root of its own that
--- shows the fake alone, and Landlock's ruleset over it, in a network
--- namespace of its own where `offline`.
function promises_held_child_fixture.rooted(probe: string, offline: boolean): raw_process.Sandbox
  return { offline = offline, promises = {},
    unveil = root_fixture.of{ reads = { probe, "/proc", "/dev/null" }, bare = true },
    grants = { { path = probe, access = "rx" } } }
end

--- `rooted`, whose root shows a /tmp of its own of a mebibyte, and each of
--- `shown`, files or directories of the host, at their own names.
function promises_held_child_fixture.rooted_with(probe: string, shown: {string}): raw_process.Sandbox
  local reads: mut {string} = { probe, "/proc", "/dev/null" }
  for _, path in ipairs(shown) do
    reads[#reads + 1] = path
  end
  return { ...promises_held_child_fixture.rooted(probe, true), unveil = root_fixture.of{ reads = reads } }
end

--- A socket file of the host, made in a directory of `tmp`'s that holds
--- nothing else: its path and its listener, which stays open.
function promises_held_child_fixture.host_socket(tmp: string): promises_held_child_fixture.Socket
  assert(Fs.mkdirs(tmp .. "/socks"))
  local path = tmp .. "/socks/host.sock"
  return { path = path, listener = assert(Net.listen(Net.unix(path), { timeout_ns = 1000000000 })) }
end

--- Whether `said` is the filter's refusal of the socket call, which a
--- connect that reached the kernel is not.
function promises_held_child_fixture.refused(said: string): boolean
  return said:find("not permitted", 1, true) ~= nil
end

--- [`rooted_with`], as a start that promises `nest` makes it: no Landlock
--- ruleset holds it, so its root alone does.
function promises_held_child_fixture.nesting(probe: string, shown: {string}): raw_process.Sandbox
  return { ...promises_held_child_fixture.rooted_with(probe, shown), grants = nil, promises = { "nest" } }
end

return promises_held_child_fixture
