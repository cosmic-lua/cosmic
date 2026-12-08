--- The sandbox a test's processes run in (build.confine): what a
--- sandboxed worker is given, and where a path leads as the sandbox
--- binds it.

local TestSandboxFixture = require("build.test_sandbox_fixture")
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local confine = require("build.confine")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("build.confine_fake")
local test_child = require("build.test_child")

--- What a sandboxed worker of this very program reads: /proc, where the
--- fake it starts finds itself, and the program itself, which its
--- tests start again as that worker; and `nests`, since they confine
--- what they start in a root of its own.
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "COSMIC_SANDBOX" },
}

--- A fake program built under `tmp` from build/confine_fake.tl, which runs
--- the case its first argument names: a static executable that reads
--- only itself (and /proc, where it finds itself), so one confined needs
--- nothing of the system's own.
local function probe_in(tmp: string): string
  return (assert(Fake.build(tmp .. "/fake", "build.confine_fake")))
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
  local process = require("cosmic.internal.process")
  local reads = { given, probe, "/proc" }
  local report = assert(sys.open(given .. "/../report", sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  local pid, trouble, errno = process.spawn({ path = probe, argv = { probe, "given-hidden", given, hidden },
    environment = {}, cwd = "/", stdout = report, stderr = report, sandbox = { unveil = { reads = reads, host_proc = true }, offline = true } })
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
  local relaunched, _ = Proc.relaunch()
  if relaunched == nil then
    Test.skip("this program is no portable artifact to start again")
    return {}
  end
  local probe = probe_in(tmp)
  local given, hidden = tmp .. "/given", tmp .. "/hidden"
  for _, dir in ipairs({ given, hidden }) do
    assert(Fs.mkdirs(dir))
  end
  assert(Fs.write(given .. "/f", "in"))
  assert(Fs.write(hidden .. "/f", "secret"))
  local tree = assert(sys.getcwd())
  local unveil = confine.worker_unveil(tree, tmp)
  -- Given no environment but the relaunch's, as `cosmic test` gives
  -- its worker none but what it pins.
  local worker = Test.cosmic(test_child.words(tmp, "build.confine_test", "worker", { given, hidden, probe }),
    { timeout_ns = Child.FOREVER, env = {} })
  local argv, opts = worker.argv, worker.options
  local output = assert(sys.open(tmp .. "/said", sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  local process = require("cosmic.internal.process")
  local program = argv[1]
  assert(program ~= nil, "Test.cosmic answered an empty argv")
  local pid, trouble, errno = process.spawn({ path = program, argv = argv, environment = opts.env, cwd = tree, stdout = output,
    stderr = output, fds = TestSandboxFixture.spawn_fds(worker),
    sandbox = { unveil = unveil, offline = true } })
  if pid == nil then
    sys.close(output)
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
  sys.close(output)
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
--- Two cases end in a refusal instead. Where the kernel denies the
--- worker a procfs of its own (a container masking parts of /proc), its
--- /proc is the host's, read-only, so the process's uid_map write fails.
--- And a test run as root without CAP_SETFCAP, as in a sandboxed `cosmic
--- test` worker (build/test_sandbox.tl), starts the process as root
--- unmapped, which the kernel refuses a user namespace (core/sandbox_root.c's
--- `map_ids`).
local function test_a_worker_sandboxed_to_what_it_needs_starts_and_confines_its_own(tmp: string)
  local lines = sandboxed_worker(tmp)
  local said = table.concat(lines, "\n")
  -- Whether the cache holds a stamp for the core, which the worker
  -- then has to find.
  local relaunch = assert(Proc.relaunch())
  local launched = relaunch.argv[1]
  assert(launched ~= nil, "Proc.relaunch answered an empty argv")
  local directory, name = launched:match("^(.*)/(core%-[^/]*)$")
  local stamped = directory ~= nil and name ~= nil and sys.lstat(directory .. "/.verified-" .. name) ~= nil
  assert(not stamped or lines[2] == "stamped", said)
  -- Root that has given up CAP_SETFCAP (bit 31 of CapEff) -- as root
  -- in a sandbox has -- may not map root into a user namespace of its
  -- own, so its worker starts unmapped and cannot confine another.
  local got, _ = Fs.read("/proc/self/status")
  local status = got or ""
  local effective = status:match("\nCapEff:%s*(%x+)") or "0"
  local capabilities = math.tointeger(tonumber(effective:sub(-8), 16)) or 0
  local inner_root = sys.getuid() == 0 and capabilities & (1 << 31) == 0
  local third = lines[3]
  if inner_root then
    assert(third ~= nil and third:find("^refused EPERM") ~= nil, said)
  elseif confine.own_proc_given() then
    assert(lines[1] == "own-proc" and lines[3] == "exited 0" and lines[4] == "in" and
        lines[5] == "hidden-absent", said)
  else
    assert(lines[1] == "host-proc" and third ~= nil and third:find("^refused EROFS") ~= nil, said)
  end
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
