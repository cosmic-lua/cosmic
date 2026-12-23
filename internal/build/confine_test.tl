--- The sandbox a test's processes run in (internal.build.confine): what a
--- sandboxed worker is given, and where a path leads as the sandbox
--- binds it.

local TestSandboxFixture = require("internal.build.test_sandbox_fixture")
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local confine = require("internal.build.confine")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.confine_fake")
local test_child = require("internal.build.test_child")

--- What a sandboxed worker of this very program reads: /proc, where the
--- fake it starts finds itself, and the program itself, which its
--- tests start again as that worker; and `nests`, since they confine
--- what they start in a root of its own.
local root_fixture = require("internal.build.root_fixture")
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
}

--- A fake program built under `tmp` from internal/build/confine_fake.tl, which runs
--- the case its first argument names: a static executable that reads
--- only itself (and /proc, where it finds itself), so one confined needs
--- nothing of the system's own.
local function probe_in(tmp: string): string
  return (assert(Fake.build(tmp .. "/fake", "internal.build.confine_fake")))
end

--- What a sandboxed worker's child says: whether its
--- /proc is a procfs of its own pid namespace (which has no /proc/sys)
--- or the host's; whether its core found the stamp beside it in the
--- cache that spares hashing it again; and what a grandchild it
--- confines to the first path its words name reads of that path and of the
--- second, which it was not given. The grandchild is the fake named
--- third, and it also gets /proc to find itself.
test_child.register("worker", function(args: {string}): integer
  local given, hidden, probe = assert(args[1]), assert(args[2]), assert(args[3])
  local said: mut {string} = { if sys.stat("/proc/sys") == nil then "own-proc" else "host-proc" end }
  local core = assert(sys.readlink("/proc/self/exe"))
  local directory, name = core:match("^(.*)/(core%-[^/]*)$")
  if directory == nil or name == nil then
    said[#said + 1] = "uncached"
  else
    local st = assert(sys.stat(core))
    local fd = sys.open(directory .. "/.verified-" .. name, sys.O_RDONLY)
    local line = ""
    if fd ~= nil then line = sys.read(fd, 96) or "" end
    said[#said + 1] = if line == string.format("%d|%d|%d|%d\n", st.size, st.ino, st.mtime, st.ctime)
      then "stamped" else "unstamped" end
  end
  local process = require("internal.cosmic.process")
  local reads = { given, probe, "/proc" }
  local report = assert(sys.open(given .. "/../report", sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  local pid, trouble, errno = process.spawn({ path = probe, argv = { probe, "given-hidden", given, hidden },
    environment = {}, cwd = "/", stdout = report, stderr = report, sandbox = { unveil = root_fixture.of{ reads = reads }, offline = true } })
  if pid == nil then
    said[#said + 1] = "refused " .. tostring(sys.errno_name(errno)) .. ": " .. trouble
  else
    said[#said + 1] = "exited " .. tostring(assert(process.waitpid(pid, false)).code)
    said[#said + 1] = assert(sys.pread(report, 4096, 0))
  end
  print(table.concat(said, "\n"))
  return 0
end)

--- Runs the child `worker` in a worker of this very program, sandboxed to
--- [`confine.worker_unveil`]'s paths as a worker whose module declares
--- nothing of the system's is, with `tmp` its scratch, where the
--- fake the chunk starts is built. Returns the lines it said; skips the
--- test where there is no portable artifact to start again or no sandbox
--- to be had.
local function sandboxed_worker(tmp: string): {string}
  local _ = Test.relaunch()
  local probe = probe_in(tmp)
  local given, hidden = tmp .. "/given", tmp .. "/hidden"
  for _, dir in ipairs({ given, hidden }) do
    assert(Fs.mkdirs(dir))
  end
  assert(Fs.write(given .. "/f", "in"))
  assert(Fs.write(hidden .. "/f", "secret"))
  local tree = assert(sys.getcwd())
  local files = confine.worker_unveil(tree, tmp)
  local unveil = root_fixture.of{ reads = files.reads, writes = files.writes }
  -- Given no environment but the relaunch's, as `cosmic test` gives
  -- its worker none but what it pins.
  local worker = Test.cosmic(test_child.words(tmp, "internal.build.confine_test", "worker", { given, hidden, probe }),
    { timeout_ns = Child.FOREVER, env = {} })
  local argv, opts = worker.argv, worker.options
  local output = assert(sys.open(tmp .. "/said", sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  local process = require("internal.cosmic.process")
  local program = argv[1]
  assert(program ~= nil, "Test.cosmic answered an empty argv")
  local pid, trouble, errno = process.spawn({ path = program, argv = argv, environment = opts.env, cwd = tree, stdout = output,
    stderr = output, fds = TestSandboxFixture.spawn_fds(worker),
    sandbox = { unveil = unveil, offline = true } })
  if pid == nil then
    local _, _ = sys.close(output)
    if assert(sys.uname()).sysname == "Linux" then
      Test.skip("no sandbox for the worker: " .. tostring(trouble), "sandbox")
    end
    -- Only as a kernel that cannot confine refuses, never for a path
    -- the set left out.
    assert(errno == sys.ENOSYS or errno == sys.EPERM or errno == sys.EACCES or
        errno == sys.EINVAL or errno == sys.ENOSPC, trouble)
    Test.skip("no sandbox for the worker: " .. tostring(trouble), "sandbox")
    return {}
  end
  local status = assert(process.waitpid(pid, false))
  local said = assert(sys.pread(output, 65536, 0))
  local _, _ = sys.close(output)
  assert(status.code == 0, said)
  local lines: mut {string} = {}
  for line in said:gmatch("[^\n]+") do
    lines[#lines + 1] = line
  end
  return lines
end

--- A worker of this very program, sandboxed to `worker_unveil`'s paths
--- and no more, starts and finds the stamp that says its core was
--- verified (where the cache has one), so it hashes nothing again.
--- Having a procfs of its own, it can confine a process of its own to a
--- part of what it was given: that process reads its part and nothing
--- else.
---
--- A kernel that denies it a procfs of its own (a container masking parts
--- of /proc) starts no such worker, and skips the test. A root caller's
--- worker can start none of its own: a policy's start, which runs a root
--- caller's program as a user of its own, is what nests there.
local function test_a_worker_sandboxed_to_what_it_needs_starts_and_confines_its_own(tmp: string)
  local lines = sandboxed_worker(tmp)
  local said = table.concat(lines, "\n")
  -- Whether the cache holds a stamp for the core, which the worker
  -- then has to find.
  local launched = Test.relaunch().argv[1]
  assert(launched ~= nil, "the relaunch has an empty argv")
  local directory, name = launched:match("^(.*)/(core%-[^/]*)$")
  local stamped = directory ~= nil and name ~= nil and sys.lstat(directory .. "/.verified-" .. name) ~= nil
  assert(not stamped or lines[2] == "stamped", said)
  if sys.getuid() == 0 then
    -- The worker is root of its namespace and has given CAP_SETFCAP up, so it maps no root for a child.
    assert(lines[1] == "own-proc" and assert(lines[3]):find("^refused EPERM: this sandbox's root could not be built") ~= nil, said)
    return
  end
  assert(lines[1] == "own-proc" and lines[3] == "exited 0" and lines[4] == "in" and
      lines[5] == "hidden-absent", said)
end

--- `call` returns what its call returned, and puts back the spawn it stood in for, whether the call returned or raised.
local function test_a_run_answers_what_its_call_made_and_puts_the_spawn_back(tmp: string)
  local process = require("internal.cosmic.process")
  local before = process.spawn
  local ran = confine.call(function(...: any): any...
    local argument = ...
    assert(argument == tmp)
    assert(process.spawn ~= before, "no fake")
    return ...
  end, tmp, { tmp })
  assert(ran.ok and ran.produced == tmp)
  assert(process.spawn == before)
  local failed = confine.call(function(...: any): any... error("expected") end, nil, { tmp })
  assert(not failed.ok and tostring(failed.produced):find("expected", 1, true) ~= nil)
  assert(process.spawn == before)
end

--- What a path resolves to, by names: `realpath` of the path or else
--- of its nearest ancestor that resolves, with every name past that
--- ancestor after it as written. It asks the same [`sys.realpath`] that
--- `resolution` does, so what it checks is how `resolution` splits a
--- path into names and joins them again, not how a link resolves.
local function resolved_by_names(path: string): string
  if path:sub(1, 1) ~= "/" then return "" end
  local missing: mut {string} = {}
  local at = path
  while true do
    local real, _ = sys.realpath(at)
    if real ~= nil then
      local resolved: string = real
      -- `missing` runs from the last name to the first.
      local suffix = ""
      for _, missing_name in ipairs(missing) do
        suffix = "/" .. missing_name .. suffix
      end
      if #missing > 0 then resolved = (if resolved == "/" then "" else resolved end) .. suffix end
      return resolved
    end
    local parent = Fs.dirname(at)
    if parent == at then return "" end
    missing[#missing + 1] = Fs.basename(at)
    at = parent
  end
end

--- `resolution` resolves a path as [`resolved_by_names`] does: through
--- links, a missing name and all after it as written, "." and ".."
--- included, and each run of slashes as one.
local function test_a_resolution_is_the_one_its_names_tell(tmp: string)
  local real = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(real .. "/d/e"))
  assert(Fs.write(real .. "/d/f", "x"))
  assert(Fs.symlink(real .. "/d", real .. "/link"))
  assert(Fs.symlink("missing", real .. "/dangling"))
  assert(Fs.symlink("d/e", real .. "/relative"))
  assert(Fs.symlink(real .. "/loop-b", real .. "/loop-a"))
  assert(Fs.symlink(real .. "/loop-a", real .. "/loop-b"))
  local long = real .. "/" .. string.rep("n", 200)
  for _ = 1, 25 do
    long = long .. "/" .. string.rep("n", 200)
  end
  local paths: {string} = { "/", "//", "", "relative/path", "/nowhere/at/all", "/nowhere/..",
    tmp, tmp .. "/", tmp .. "//d///f", real .. "/link", real .. "/link/", real .. "/link/.",
    real .. "/link/..", real .. "/link/e/../f", real .. "/missing/../d/f", real .. "/d/f/",
    real .. "/d/f/g", real .. "/dangling", real .. "/dangling/x", real .. "/./d/./e",
    real .. "/link//", real .. "/relative/../f", real .. "/relative/missing/..", long,
    real .. "/loop-a", real .. "/loop-a/x", real .. "/d/f/x/..", real .. "/link/f/y",
    long .. "/../f", real .. "/missing//x", real .. "/d/f//g///h", "/nowhere//at" }
  for _, path in ipairs(paths) do
    local told, want = confine.resolution(path), resolved_by_names(path)
    assert(told == want, path:sub(1, 80) .. ": " .. told:sub(1, 80) .. " ~= " ..
        want:sub(1, 80))
  end
end

--- A process of this program a test starts inherits the hold: the
--- variable that marks it is among those [`Test.environment`] passes on.
local function test_the_held_variable_is_passed_on()
  local found = false
  for _, name in ipairs(Test.runtime_environment) do
    if name == confine.held_variable then found = true end
  end
  assert(found, confine.held_variable .. " is not in Test.runtime_environment")
end

--- What refuses this process loopback refuses a child in a namespace of its
--- own; what its own namespace lacks does not, and any other failure tells
--- only where the namespace is the one asked of.
local function test_a_refusal_of_loopback_is_told_from_a_namespace_without_it()
  for _, own_namespace in ipairs({ true, false }) do
    for _, errno in ipairs({ sys.EPERM, sys.EACCES, sys.EAFNOSUPPORT, sys.EPROTONOSUPPORT, sys.ENOSYS }) do
      assert(confine.loopback_refused("TCP", "why", errno, own_namespace), tostring(errno))
    end
  end
  local none_up: integer? = nil
  for errno = 1, 200 do
    if sys.errno_name(errno) == "EADDRNOTAVAIL" then none_up = errno end
  end
  assert(none_up ~= nil, "no EADDRNOTAVAIL")
  assert(confine.loopback_refused("TCP", "why", none_up, false))
  assert(not confine.loopback_refused("TCP", "why", none_up, true))
  assert(not confine.loopback_refused("UDP", "why", sys.EMFILE, true))
  Test.raises(function() confine.loopback_refused("UDP", "why", sys.EMFILE, false) end, "the loopback UDP probe failed: why")
end
