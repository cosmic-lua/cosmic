--- The cases of core/syscalls_test.tl that start this very program to
--- run a chunk -- a confined child's end with the program that started
--- it, an offline child's loopback, an exit watch -- and those that
--- confine a child in a root of its own (unveiling), which only a worker
--- that declares the promise "nest" can (see [`Test.policy`] below). They
--- need a sandbox, which no platform but Linux has: where the platform lacks
--- one they are not applicable (`requires`), and how the platform then
--- refuses a start, with the cases that need none, is
--- core/syscalls_tool_unsandboxed_test.tl's. The executable's own path,
--- which only a `tool` test can read, is core/artifact_fd_tool_test.tl's.

local TestSandboxFixture = require("internal.build.test_sandbox_fixture")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local type raw_process = require("internal.cosmic.process")
local confine = require("internal.build.confine")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.syscalls_tool_fake")
local test_child = require("internal.build.test_child")
local Clock = require("cosmic.clock")

--- What these cases are tested on: /proc and the program itself, which
--- they start only to run a chunk (`lua`); and `nests`, since the
--- unveiling cases give a child a root of its own, which a worker held
--- by a Landlock ruleset cannot (internal/build/test_hold.tl); and
--- loopback, which the offline child's own `lo` carries, as a worker under a
--- policy makes no inet socket without it.
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { calls = "nest" } },
  loopback = { "127.0.0.1" },
  requires = { "nest" },
}

local process = require("internal.cosmic.process")

--- Skips the test ([`Test.skip`]) as the kernel refuses the sandbox it is
--- about, which only the start can tell: `errno` is one a refusal fails with.
local function refused(what: string, trouble?: string, errno?: integer)
  assert(errno == sys.ENOSYS or errno == sys.EPERM or errno == sys.EACCES or
      errno == sys.EINVAL or errno == sys.ENOSPC, trouble)
  Test.skip("the kernel gives no " .. what .. ": " .. tostring(trouble))
end

--- A fake program built under `tmp` from internal/build/syscalls_tool_fake.tl.
local function probe_in(tmp: string): string
  return (assert(Fake.build(tmp .. "/fake", "internal.build.syscalls_tool_fake")))
end

--- What a confined `probe` is given to read: itself, and /proc and
--- /dev/null where this host has them.
local function probe_reads(probe: string): mut {string}
  local reads: mut {string} = { probe }
  for _, path in ipairs({ "/proc", "/dev/null" }) do
    if sys.stat(path) ~= nil then reads[#reads + 1] = path end
  end
  return reads
end

--- Opens `path` for writing, creating it, and returns the descriptor.
local function create(path: string): integer
  local fd, trouble = sys.open(path, sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420)
  assert(fd ~= nil, trouble)
  return fd
end

--- The child that starts a confined child itself: the paths it reads are its one word, colon-joined, the program
--- first. It says the confined child's pid (or why none) and sleeps, to be ended with its parent.
test_child.register("confined", function(args: {string}): integer
  local reads: mut {string} = {}
  for path in (args[1] or ""):gmatch("[^:]+") do
    reads[#reads + 1] = path
  end
  local program = assert(reads[1])
  local sandbox: raw_process.Sandbox = { unveil = { reads = reads, host_proc = true }, offline = true }
  local pid, trouble = process.spawn({ path = program, argv = { program, "sleep", "30000" }, cwd = "/",
    sandbox = sandbox })
  if pid ~= nil then print(tostring(pid)) else print("refused " .. tostring(trouble)) end
  local _, _ = sys.nanosleep(30 * 1000000000)
  return 0
end)

--- A confined child ends when the process that started it does, killed
--- or ended by a signal from a terminal, not left running on its own:
--- its init ends with its parent, and its namespace with the init. This
--- process takes the orphans, as a subreaper, so no one but the kernel
--- ends them: `cosmic test`'s runner, a subreaper itself, would end any
--- that reached it as strays, and pass this with the init's end undone.
local function test_a_confined_child_ends_with_its_parent(tmp: string)
  local probe = probe_in(tmp)
  local became, _ = process.subreaper()
  if not became then Test.skip("no subreaper to be") end
  local report = create(tmp .. "/parent")
  local started = Test.cosmic(test_child.words(tmp, "core.syscalls_tool_test", "confined",
    { table.concat(probe_reads(probe), ":") }))
  local parent = assert(process.spawn({ path = assert(started.argv[1], "Test.cosmic puts the executable first"), argv = started.argv, environment = started.options.env, cwd = tmp, stdout = report, stderr = report,
    fds = TestSandboxFixture.spawn_fds(started) }))
  local said = ""
  local by = assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)) + Clock.seconds(30)
  while not said:find("\n") and assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)) < by do
    assert(sys.nanosleep(Clock.ms(10)))
    said = assert(sys.pread(report, 4096, 0))
  end
  local _, _ = sys.close(report)
  assert(sys.kill(parent, sys.SIGKILL))
  assert(process.waitpid(parent, false))
  if said:find("^refused ") then Test.skip("the kernel gives no unveiling: " .. said) end
  local child = assert(math.tointeger(tonumber(said:match("^(%d+)\n"))), said)
  -- This process adopted it: it ends by the kernel's SIGKILL, its
  -- namespace's end, within seconds, where it would sleep on for 30.
  local ended: raw_process.ChildStatus? = nil
  by = assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)) + Clock.seconds(5)
  while ended == nil and assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)) < by do
    local status = assert(process.waitpid(child, true))
    if status.pid == child then ended = status else assert(sys.nanosleep(Clock.ms(10))) end
  end
  if ended == nil then assert(sys.kill(child, sys.SIGKILL)) end
  -- The rest it adopted: the init, ended with its parent.
  by = assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)) + Clock.seconds(5)
  while assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)) < by do
    local status = process.waitpid(-1, true)
    if status == nil then break end
    if status.pid == 0 then assert(sys.nanosleep(Clock.ms(10))) end
  end
  assert(ended ~= nil, "the confined child outlived its parent")
  assert(ended.signal == sys.SIGKILL, "ended by " .. tostring(ended.signal))
end

--- An offline child's loopback is up, as a host's is: the kernel gives
--- lo its 127.0.0.1 only when lo comes up, so the child's own routing
--- table (/proc/self/net is the reader's network namespace) holds that
--- address as a local route; and a connection to a closed port there is
--- refused, as the host's would be, not unreachable. The child is this
--- program, reading and connecting.
local function test_an_offline_child_s_loopback_is_up(tmp: string)
  local report = create(tmp .. "/report")
  local started = Test.cosmic({ "-e",
    'local Fs = require("cosmic.fs") local Net = require("cosmic.net") local Clock = require("cosmic.clock") ' ..
      'local t = assert(Fs.read("/proc/self/net/fib_trie")) ' ..
      'if t:find("127.0.0.1", 1, true) ~= nil then print("up") else print("down") end ' ..
      'local _, why = Net.connect(Net.tcp("127.0.0.1", 1), { timeout_ns = Clock.seconds(5) }) print(why)' })
  local pid, trouble, errno = process.spawn({ path = assert(started.argv[1], "Test.cosmic puts the executable first"), argv = started.argv, environment = started.options.env,
    cwd = tmp, stdout = report, stderr = report,
    fds = TestSandboxFixture.spawn_fds(started),
    sandbox = { offline = true } })
  if pid == nil then
    local _, _ = sys.close(report)
    refused("network namespace", trouble, errno)
  end
  local status = assert(process.waitpid(assert(pid), false))
  local said = assert(sys.pread(report, 4096, 0))
  local _, _ = sys.close(report)
  assert(status.code == 0 and said == "up\n127.0.0.1:1: Connection refused\n", said)
end

--- An unveiled child given a path through links has each link on the way
--- where the host has it, to where it leads, and each directory past it a
--- directory: a program that refuses a link where it expects a directory
--- (a portable launcher's cache, named through a link above it) finds the
--- directory there, by the name given. A chain of two links is had link by
--- link, and a link a placed path holds is the host's own.
local function test_an_unveiled_child_has_each_link_where_the_host_has_it(tmp: string)
  local probe = probe_in(tmp)
  local base = assert(sys.realpath(tmp))
  for _, dir in ipairs({ "/own", "/own/real", "/own/real/cache", "/own/deep" }) do
    assert(sys.mkdir(base .. dir, 0x1ed))
  end
  local core = create(base .. "/own/real/cache/core")
  assert(sys.write(core, "core\n") == 5)
  local _, _ = sys.close(core)
  local deep = create(base .. "/own/deep/x")
  assert(sys.write(deep, "deep\n") == 5)
  local _, _ = sys.close(deep)
  assert(sys.symlink(base .. "/own/real", base .. "/linked"))
  assert(sys.symlink(base .. "/own/deep", base .. "/own/real/l2"))
  local reads = probe_reads(probe)
  reads[#reads + 1] = base .. "/linked/cache/core"
  reads[#reads + 1] = base .. "/linked/l2/x"
  local report = create(tmp .. "/report")
  local pid, trouble, errno = process.spawn({ path = probe, argv = { probe, "kinds", base .. "/linked",
    base .. "/linked/cache", base .. "/own/real/l2", base .. "/linked/l2/x", base .. "/linked/cache/core" },
    cwd = "/", stdout = report, stderr = report, sandbox = { unveil = { reads = reads }, offline = true } })
  if pid == nil then
    local _, _ = sys.close(report)
    refused("unveiling", trouble, errno)
  end
  assert(assert(process.waitpid(assert(pid), false)).code == 0)
  local said = assert(sys.pread(report, 4096, 0))
  local _, _ = sys.close(report)
  assert(said == "link " .. base .. "/own/real\ndir\nlink " .. base .. "/own/deep\nfile\nfile\ncore\n", said)
end

--- No link is made where a bind placed at a name of its own is or is
--- beneath, among names that sort between the two: the place is a
--- directory that holds the bind, and the name given through the link on
--- the host is a link of its own to the file.
local function test_a_link_gives_way_to_a_bind_beneath_its_place(tmp: string)
  local probe = probe_in(tmp)
  local base = assert(sys.realpath(tmp))
  assert(sys.mkdir(base .. "/real", 0x1ed))
  local file = create(base .. "/real/f")
  assert(sys.write(file, "file\n") == 5)
  local _, _ = sys.close(file)
  assert(sys.symlink(base .. "/real", base .. "/l"))
  local reads = probe_reads(probe)
  reads[#reads + 1] = base .. "/l/f"
  local binds: mut {raw_process.Bind} = {}
  for _, at in ipairs({ "/a", "/l!", "/l.x", "/l/x", "/m" }) do
    binds[#binds + 1] = { path = base .. "/real/f", at = base .. at, idmap = false }
  end
  local report = create(tmp .. "/report")
  local pid, trouble, errno = process.spawn({ path = probe, argv = { probe, "kinds", base .. "/l", base .. "/l/x", base .. "/l/f" },
    cwd = "/", stdout = report, stderr = report, sandbox = { unveil = { reads = reads, binds = binds }, offline = true } })
  if pid == nil then
    local _, _ = sys.close(report)
    refused("unveiling", trouble, errno)
  end
  assert(assert(process.waitpid(assert(pid), false)).code == 0)
  local said = assert(sys.pread(report, 4096, 0))
  local _, _ = sys.close(report)
  assert(said == "dir\nfile\nlink " .. base .. "/real/f\nfile\n", said)
end

--- An unveiled child has a root of its own holding only the paths it was
--- given, at their own names once resolved: a path outside them is not
--- there to stat, one given to read is read-only -- but /proc, a procfs
--- of its own pid namespace, whose processes' entries it may write, and
--- which has no /proc/sys; or, where the kernel refuses one, the host's,
--- read-only whole -- one given to write is written, it keeps no capability, and an offline one
--- has no network but a loopback. An empty unveiling leaves it nothing,
--- not even a program to run. Where unprivileged namespaces are refused,
--- spawning one says so.
local function test_an_unveiled_child_has_only_what_it_was_given(tmp: string)
  local probe = probe_in(tmp)
  local inside, outside, out = tmp .. "/in", tmp .. "/out", tmp .. "/w"
  for _, dir in ipairs({ inside, outside, out }) do
    assert(sys.mkdir(dir, 0x1c0))
  end
  local written = create(inside .. "/f")
  assert(sys.write(written, "in") == 2)
  local _, _ = sys.close(written)
  local _, _ = sys.close(create(outside .. "/f"))
  assert(sys.symlink(inside, tmp .. "/link"))
  -- Given through a link, a path is had under the name it resolves to and,
  -- as a link to that, under the name given; a file can be given as well
  -- as a directory: /dev/null alone of /dev, and the program alone of
  -- the directory it is in.
  local reads: mut {string} = { tmp .. "/link" }
  for _, path in ipairs(probe_reads(probe)) do
    reads[#reads + 1] = path
  end
  local report = create(tmp .. "/report")
  local pid, trouble, errno = process.spawn({ path = probe, argv = { probe, "unveiled", (assert(sys.realpath(inside))) }, cwd = tmp, stdout = report, stderr = report,
    sandbox = { unveil = { reads = reads, writes = { out } }, offline = true } })
  if pid == nil then
    local _, _ = sys.close(report)
    refused("unveiling", trouble, errno)
  end
  assert(assert(process.waitpid(assert(pid), false)).code == 0)
  local said = assert(sys.pread(report, 4096, 0))
  local _, _ = sys.close(report)
  assert(said == "in\noutside-absent\nin\nread-only\nw\n" ..
      "CapEff:\t0000000000000000\n1\n", said)
  -- The parent is not held.
  assert(sys.stat(outside .. "/f") ~= nil)
  -- With /proc, /dev/fd leads into it; a directory made above a given
  -- path has the mode of the one it stands for, as a cache that checks
  -- its own directory's mode needs.
  local private = tmp .. "/private"
  assert(sys.mkdir(private, 0x1c0))
  assert(sys.mkdir(private .. "/inner", 0x1ed))
  local mirrored: mut {string} = { "/proc", private .. "/inner" }
  for _, path in ipairs(reads) do
    mirrored[#mirrored + 1] = path
  end
  -- Whether a file is writable, by opening it to append, which writes
  -- nothing (`writable`), not by its mode, which says nothing of the mount.
  local second = create(tmp .. "/second")
  local again = assert(process.spawn({ path = probe, argv = { probe, "mirrored", (assert(sys.realpath(private))) }, cwd = "/", stdout = second, stderr = second,
    sandbox = { unveil = { reads = mirrored, host_proc = true }, offline = true } }))
  assert(assert(process.waitpid(again, false)).code == 0)
  local seen = assert(sys.pread(second, 4096, 0))
  local _, _ = sys.close(second)
  -- And a /tmp of its own, empty but for the paths given beneath the
  -- host's, which it can write to; /proc its own, whose processes'
  -- entries it writes, so it can confine a child in turn; or, where the
  -- kernel refuses it one, the host's, read-only whole.
  -- And a /tmp of its own, empty but for the paths given beneath the
  -- host's -- each at the name it resolves to, and, given through a
  -- link, the link -- which it can write to; /proc its own, whose
  -- processes' entries it writes, so it can confine a child in turn;
  -- or, where the kernel refuses it one, the host's, read-only whole.
  local under_tmp: mut {string:boolean} = {}
  for _, path in ipairs(mirrored) do
    for _, name in ipairs({ path, (assert(sys.realpath(path))) }) do
      local top = name:match("^/tmp/([^/]+)")
      if top ~= nil then under_tmp[top] = true end
    end
  end
  local listed: mut {string} = {}
  for name in pairs(under_tmp) do
    listed[#listed + 1] = name .. "\n"
  end
  table.sort(listed)
  local common = "fd\n700\n" .. table.concat(listed) .. "t\n"
  local own = confine.own_proc_given()
  assert(seen == common .. (if own then "own-proc\nown-writable\n" else "host-proc\nown-read-only\n" end) ..
      "sys-read-only\n", seen)
  local nothing, _, nothing_errno = process.spawn({ path = probe, argv = { probe }, cwd = tmp,
    sandbox = { unveil = { reads = {}, writes = {} } } })
  assert(nothing == nil and nothing_errno == sys.ENOENT, "an empty unveiling leaves no program")
  assert(not pcall(process.spawn, { path = probe, argv = { probe }, -- checked: overload_none
    sandbox = { unveil = { reads = { "relative" } } } }), "an unveiled path must be absolute")
end

--- Starts `probe` on the case `args`, confined to [`probe_reads`], offline unless
--- `online`, in /, with `output` its standard output and error: its pid,
--- skipping the test where the kernel will not confine it.
local function start_confined(probe: string, args: {string}, output: integer,
                              online?: boolean): integer
  local pid, trouble, errno = process.spawn({ path = probe, argv = { probe, table.unpack(args) }, cwd = "/",
    stdout = output, stderr = output,
    sandbox = { unveil = { reads = probe_reads(probe) }, offline = online ~= true } })
  if pid ~= nil then return pid end
  refused("unveiling", trouble, errno) -- checked: missing_return
end

--- Runs the case `args` as [`start_confined`] starts it, its output in `tmp`: its
--- status and what it printed, skipping the test where the kernel will not
--- confine it.
local function run_confined(tmp: string, probe: string, args: {string},
                            online?: boolean): raw_process.ChildStatus, string
  local report = create(tmp .. "/report")
  local pid = start_confined(probe, args, report, online)
  local status = assert(process.waitpid(pid, false))
  local said = assert(sys.pread(report, 65536, 0))
  local _, _ = sys.close(report)
  return status, said
end

--- Of /proc/self's `file`, uid_map or gid_map, whether it maps `id`.
local function maps_here(file: string, id: integer): boolean
  local fd = sys.open("/proc/self/" .. file, sys.O_RDONLY)
  if fd == nil then return false end
  local text = sys.read(fd, 65536) or ""
  local _, _ = sys.close(fd)
  for line in text:gmatch("[^\n]+") do
    local inside, _, count = line:match("^%s*(%d+)%s+(%d+)%s+(%d+)")
    local first, many = math.tointeger(tonumber(inside)), math.tointeger(tonumber(count))
    if first ~= nil and many ~= nil and id >= first and id < first + many then return true end
  end
  return false
end

--- Whether this process may start a child as `id`: root, holding
--- CAP_SETGID, CAP_SETUID and CAP_SETFCAP in effect, in a namespace
--- that maps root and `id` (core/process.h's `Sandbox.user`). A host
--- with no /proc (macOS) has no user namespace to map it in: never.
local function may_run_as(id: integer): boolean
  local fd = sys.open("/proc/self/status", sys.O_RDONLY)
  if fd == nil then return false end
  local status = assert(sys.read(fd, 65536))
  local _, _ = sys.close(fd)
  local caps = status:match("\nCapEff:%s+(%x+)") or "0"
  local low = math.tointeger(tonumber(caps:sub(-8), 16)) or 0
  return status:match("\nUid:%s+%d+%s+(%d+)") == "0" and (low >> 6) & 1 == 1 and
    (low >> 7) & 1 == 1 and (low >> 31) & 1 == 1 and maps_here("uid_map", 0) and
    maps_here("uid_map", id) and maps_here("gid_map", 0) and maps_here("gid_map", id)
end

--- A child given a `user` and `group` runs as them -- with no
--- supplementary group, whatever this process has, no capability in
--- effect, in a user namespace that maps that user alone, so root's
--- files are the overflow id's there, and on a root every mount of
--- which is nosuid, so a setuid-root program runs as it does -- as an
--- unprivileged caller's child does, where this process may map them
--- ([`may_run_as`]): root, as a run of this test unsandboxed as root is.
--- This process stays as dumpable as it was, though the child shares
--- its memory while its ids change. A caller that may not map them --
--- one not root, as a sandboxed worker, which runs as a user of its own
--- where the runner is root (cosmic.sandbox's `user_id`), or root in
--- a namespace that maps root alone -- is refused EPERM. Neither is 0,
--- each needs the other, and neither is given without `unveil`.
local function test_an_unveiled_child_runs_as_the_user_given(tmp: string)
  local probe = probe_in(tmp)
  local reads = probe_reads(probe)
  local user = if sys.getuid() == 65533 then 65531 else 65533 end
  local root = may_run_as(user)
  -- A setuid-root copy of the probe, where this process may make one.
  local setuid = tmp .. "/setuid-probe"
  assert(Fake.place(probe, setuid))
  if root then
    assert(sys.chown(setuid, 0, 0))
    assert(sys.chmod(setuid, 0x9ed)) -- 04755
  end
  reads[#reads + 1] = setuid
  local report = create(tmp .. "/report")
  -- Undumpable while it starts the child, where it may map the user:
  -- a caller not root that is undumpable could not open its child's
  -- maps (they are root's then), whether it gives a user or not.
  local was: integer? = nil
  if root then
    was = assert(sys.dumpable())
    assert(sys.dumpable(0) == 0)
  end
  local pid, trouble, errno = process.spawn({ path = probe, argv = { probe, "ids", setuid }, cwd = "/", stdout = report, stderr = report,
    sandbox = { unveil = { reads = reads, writes = {} }, offline = true, user = user, group = user } })
  if was ~= nil then
    local held = assert(sys.dumpable())
    assert(sys.dumpable(was) == was)
    assert(held == 0, "the caller was left dumpable: " .. tostring(held))
  end
  if pid == nil then
    local _, _ = sys.close(report)
    assert(not root, "root, mapping " .. tostring(user) .. ", refused it: " .. trouble)
    if errno ~= sys.EPERM then Test.skip("the kernel gives no unveiling: " .. trouble) end
    return
  end
  local status = assert(process.waitpid(pid, false))
  local said = assert(sys.pread(report, 65536, 0))
  local _, _ = sys.close(report)
  assert(status.code == 0, said)
  local id = tostring(user)
  local ids = id .. "%s+" .. id .. "%s+" .. id .. "%s+" .. id
  assert(said:find("^Uid:%s+" .. ids) and said:find("\nGid:%s+" .. ids), said)
  assert(said:find("\nGroups:[ \t]*\n") and said:find("\nCapEff:%s+0+\n"), said)
  local uid_map = assert(said:match("\nuid_map\n(.-)\nmountinfo\n"), said)
  assert(uid_map:match("^%s*" .. id .. "%s+" .. id .. "%s+1%s*$"),
    "its namespace maps more than its user: " .. uid_map)
  local mountinfo = assert(said:match("\nmountinfo\n(.-)\nsetuid\n"), said)
  for line in mountinfo:gmatch("[^\n]+") do
    local options = line:match("^%S+ %S+ %S+ %S+ %S+ (%S+)")
    assert(options ~= nil and ("," .. options .. ","):find(",nosuid,", 1, true) ~= nil,
      "a mount of its root is not nosuid: " .. line)
  end
  assert(said:match("\nsetuid\nUid:%s+" .. ids), "a setuid-root program ran as root: " .. said)
end

--- A bind given `idmap`, with a `user` and `group`, is mounted so that
--- the user owns what the path's owner does: a child reads what only that
--- owner may, in a directory made 0700, where this process may map the
--- user and mount ([`may_run_as`]: root, as a run of this test
--- unsandboxed as root is). A caller that may not has the start refused,
--- and a policy's (`strict`) says which mount, by the path; and `idmap`
--- without a user is a mistake of the caller's. A `user` is given with
--- `proc` as with `unveil`.
local function test_an_idmapped_bind_is_the_users_where_it_is_mapped(tmp: string)
  local probe = probe_in(tmp)
  local reads = probe_reads(probe)
  local dir = tmp .. "/closed"
  assert(sys.mkdir(dir, 0x1c0))
  local inside = create(dir .. "/inside")
  assert(sys.write(inside, "secret\n") == 7)
  local _, _ = sys.close(inside)
  local real = assert(sys.realpath(dir))
  local user = if sys.getuid() == 65533 then 65531 else 65533 end
  -- `proc` takes a user as `unveil` does: a caller that may not map it
  -- has the start refused, never the arguments.
  local started, proc_pid = pcall(process.spawn, { path = probe, argv = { probe, "print", "hi" }, -- checked: overload_none
     sandbox = { proc = true, user = user, group = user } })
  assert(started, "a user is refused with proc: " .. tostring(proc_pid))
  if proc_pid is integer then assert(process.waitpid(proc_pid, false)) end
  local sandbox: raw_process.Sandbox = { strict = true, user = user, group = user,
    unveil = { reads = reads, writes = {}, binds = { { path = dir, idmap = true } } } }
  local report = create(tmp .. "/report")
  local pid, why, errno = process.spawn({ path = probe, argv = { probe, "cat", dir .. "/inside" }, cwd = "/",
    stdout = report, stderr = report, sandbox = sandbox })
  if pid == nil then
    local _, _ = sys.close(report)
    assert(not may_run_as(user), "root, mapping " .. tostring(user) .. ", refused it: " .. why)
    if errno ~= sys.EPERM then Test.skip("the kernel gives no unveiling: " .. why) end
    assert(why:find("idmapped mount of " .. real, 1, true) or why:find("namespace", 1, true), why)
    return
  end
  local status = assert(process.waitpid(pid, false))
  local said = assert(sys.pread(report, 65536, 0))
  local _, _ = sys.close(report)
  assert(status.code == 0 and said == "secret\n", said)
  -- The path's owner is what the mapping makes the user, and no other:
  -- the child's user owns it there, though the host's owner is root.
  assert(assert(sys.stat(dir)).uid == sys.getuid())
end

--- A bind given `fd` places the file that descriptor holds, at the name
--- the caller gave, or nothing: a file swapped in at the path between the
--- caller's look (a hash, as nest's database has) and the child's bind
--- fails the start with ESTALE (core/sandbox_root.c's build_root), and
--- the copy of the descriptor the root was built from is not among those
--- the child holds.
local function test_a_bind_from_a_descriptor_fails_where_its_path_was_swapped(tmp: string)
  local probe = probe_in(tmp)
  local reads = probe_reads(probe)
  local path = tmp .. "/database"
  local kept = create(path)
  assert(sys.write(kept, "held\n") == 5)
  local real = assert(sys.realpath(path))
  local held = assert(sys.open(path, sys.O_RDONLY))
  local function start(): (string?, string, integer)
    local sandbox: raw_process.Sandbox = { strict = true,
      unveil = { reads = reads, writes = {}, binds = { { path = real, idmap = false, fd = held } } } }
    local report = create(tmp .. "/report")
    local pid, why, errno = process.spawn({ path = probe, argv = { probe, "bound", real }, cwd = "/",
      stdout = report, stderr = report, sandbox = sandbox })
    if pid == nil then
      local _, _ = sys.close(report)
      return nil, why, errno
    end
    local status = assert(process.waitpid(pid, false))
    local said = assert(sys.pread(report, 65536, 0))
    local _, _ = sys.close(report)
    assert(status.code == 0, said)
    return said, "", 0
  end
  local said, why, errno = start()
  if said == nil then
    local _, _ = sys.close(kept)
    local _, _ = sys.close(held)
    refused("unveiling", why, errno)
    return
  end
  assert(said:find("^held\n"), said)
  -- The listing itself worked: it names the report the child writes to.
  assert(said:find("\nfd 1 ", 1, true) ~= nil, said)
  for target in said:gmatch("\nfd %d+ ([^\n]*)") do
    assert(target ~= real, "the child holds the bound file open: " .. said)
  end
  -- Another file at the path: the descriptor holds the first.
  local other = create(tmp .. "/swapped")
  assert(sys.write(other, "swapped\n") == 8)
  local _, _ = sys.close(other)
  assert(sys.rename(tmp .. "/swapped", path))
  local swapped, swapped_why = start()
  local _, _ = sys.close(kept)
  local _, _ = sys.close(held)
  assert(swapped == nil, "a swapped path was bound: " .. tostring(swapped))
  assert(swapped_why:find("Stale file handle", 1, true), swapped_why)
end

--- A bind is the file its path named when the start resolved it, or
--- nothing: a program writing beneath a grant at the same time, which
--- swaps a link to a directory it was not granted in on the bind's way
--- between that resolution and the mount, fails the start rather than
--- having the link's target bound (core/sandbox_root.c's build_root
--- opens the path again through no link, and binds that descriptor only
--- where it is the same file). The bind is placed at another name (`at`), so
--- the start's whole span between the two is open to the swap.
local function test_a_bind_is_never_a_link_swapped_in_while_it_starts(tmp: string)
  local probe = probe_in(tmp)
  local reads = probe_reads(probe)
  local base = assert(sys.realpath(tmp))
  local granted, secret = base .. "/w", base .. "/secret"
  for _, dir in ipairs({ granted, granted .. "/d", granted .. "/d/sub", secret, secret .. "/sub" }) do
    assert(sys.mkdir(dir, 0x1c0))
  end
  for path, text in pairs({ [granted .. "/d/sub/inside"] = "granted\n", [secret .. "/sub/inside"] = "secret\n" }) do
    local fd = create(path)
    assert(sys.write(fd, text) == #text)
    local _, _ = sys.close(fd)
  end
  -- `w` is writable, so the start reaches `w/d/sub` through no link
  -- there; one swapped in for `d` after that leads into `secret`.
  local sandbox: raw_process.Sandbox = { strict = true,
    unveil = { reads = reads, writes = { granted }, binds = { { path = granted .. "/d/sub", at = "/placed", idmap = false } } } }
  local function start(): (string?, string, integer)
    local report = create(tmp .. "/report")
    local pid, why, errno = process.spawn({ path = probe, argv = { probe, "cat", "/placed/inside" }, cwd = "/",
      stdout = report, stderr = report, sandbox = sandbox })
    if pid == nil then
      local _, _ = sys.close(report)
      return nil, why, errno
    end
    assert(process.waitpid(pid, false))
    local said = assert(sys.pread(report, 65536, 0))
    local _, _ = sys.close(report)
    return said, "", 0
  end
  local said, why, errno = start()
  if said == nil then
    refused("unveiling", why, errno)
    return
  end
  assert(said == "granted\n", said)
  local stop = tmp .. "/stop"
  local swapping = assert(process.spawn({ path = probe,
    argv = { probe, "swap", granted .. "/d", granted .. "/aside", secret, stop } }))
  local met, ran, leaked = 0, 0, ""
  local deadline = Clock.monotonic_ns() + 20 * 1000000000
  -- Until the swap has met a start between the two at least once, and
  -- some starts ran besides.
  -- The swapping program is stopped whatever a start does.
  local looped, trouble_looping = pcall(function()
    while leaked == "" and (met == 0 or ran < 50) and Clock.monotonic_ns() < deadline do
      local got, trouble, _ = start()
      if got == nil then
        -- Refused by the child, which met the swap; not by `spawn`, which
        -- refuses a link it meets as it resolves.
        if trouble:find("root could not be built", 1, true) ~= nil then met = met + 1 end
      elseif got:find("secret", 1, true) ~= nil then
        leaked = got
      else
        ran = ran + 1
      end
    end
  end)
  local _, _ = sys.close(create(stop))
  local ended = assert(process.waitpid(swapping, false))
  assert(looped, tostring(trouble_looping))
  assert(leaked == "", "a link swapped in was bound: " .. leaked)
  assert(ended.code == 0, "the swapping program failed")
  -- The swap reached the window between the two at least once.
  assert(met > 0, "no start met the swap (" .. tostring(ran) .. " ran)")
end

--- A bind at its own name is placed where its path was resolved, and
--- nothing of its place is made in a host directory a bind shows at that
--- same name (core/sandbox_root.c's make_target): a name missing there was
--- renamed away since by a program writing beneath a grant, and making it
--- would make it on the host, where the program's rename back then fails.
--- A start the rename meets fails instead, and the host's tree is the
--- program's alone. Where the start is not held to this, the test fails
--- only when a start meets the rename between the resolution and the
--- place, which a few hundred starts did on every run so far.
--- `at` is where the grant is placed, its own name where nil: a policy's
--- caps beneath a grant with a name of its own are placed so.
local function makes_nothing_on_the_host(tmp: string, at?: string)
  local probe = probe_in(tmp)
  local reads = probe_reads(probe)
  local base = assert(sys.realpath(tmp))
  local granted = base .. "/w"
  for _, dir in ipairs({ granted, granted .. "/d", granted .. "/d/sub" }) do
    assert(sys.mkdir(dir, 0x1c0))
  end
  local sandbox: raw_process.Sandbox = { strict = true, unveil = { reads = reads,
    binds = { { path = granted, at = at, writable = true, idmap = false },
      { path = granted .. "/d/sub", at = if at == nil then nil else at .. "/d/sub" end, idmap = false } } } }
  local function start(): boolean
    local pid, _, _ = process.spawn({ path = probe, argv = { probe, "exit", "0" }, cwd = "/", sandbox = sandbox })
    if pid == nil then return false end
    assert(process.waitpid(pid, false))
    return true
  end
  if not start() then
    local _, why, errno = process.spawn({ path = probe, argv = { probe, "exit", "0" }, cwd = "/", sandbox = sandbox })
    refused("unveiling", why, errno)
    return
  end
  local stop = tmp .. "/stop"
  local renaming = assert(process.spawn({ path = probe,
    argv = { probe, "rename", granted .. "/d", granted .. "/aside", stop } }))
  local ran, met = 0, 0
  local ended: raw_process.ChildStatus? = nil
  local deadline = Clock.monotonic_ns() + 10 * 1000000000
  -- Until the rename has met a start, and some starts ran besides; the
  -- renaming program is stopped whatever a start does, and ends early
  -- where a start made the name it renames back to.
  local looped, trouble_looping = pcall(function()
    while ended == nil and (ran < 300 or met == 0) and Clock.monotonic_ns() < deadline do
      if start() then ran = ran + 1 else met = met + 1 end
      local gone, _ = process.waitpid(renaming, true)
      if gone ~= nil and gone.pid ~= 0 then ended = gone end
    end
  end)
  local stopping, _ = sys.open(stop, sys.O_WRONLY | sys.O_CREAT, 0x180)
  if stopping ~= nil then local _, _ = sys.close(stopping) end
  if ended == nil then ended = assert(process.waitpid(renaming, false)) end
  assert(looped, tostring(trouble_looping))
  assert(ended!.code == 0, "the renaming program failed: a start made " .. granted .. "/d on the host")
  assert(met > 0, "no start met the rename (" .. tostring(ran) .. " ran)")
end

local function test_a_bind_beneath_a_writable_bind_makes_nothing_on_the_host(tmp: string)
  makes_nothing_on_the_host(tmp)
end

--- So too where the grant, and the bind beneath it, are placed elsewhere.
local function test_a_bind_beneath_a_placed_bind_makes_nothing_on_the_host(tmp: string)
  makes_nothing_on_the_host(tmp, "/held")
end

--- A bind with no `at` is placed at the name its path was walked by
--- (core/sandbox_rules.c's `cosmic_grant_open`), never one a program
--- writing beneath a grant renamed a directory on its way to meanwhile:
--- were the place read from the walked descriptor's /proc name after the
--- walk, such a program could steer where in the root the bind lands --
--- over another grant's name, say. A start the rename meets fails, or
--- shows the bind at the walked name alone.
local function test_a_bind_is_placed_at_its_walked_name_while_its_way_is_renamed(tmp: string)
  local probe = probe_in(tmp)
  local reads = probe_reads(probe)
  local base = assert(sys.realpath(tmp))
  local granted = base .. "/w"
  for _, dir in ipairs({ granted, granted .. "/d", granted .. "/d/sub" }) do
    assert(sys.mkdir(dir, 0x1c0))
  end
  -- `w` is writable, so the start walks to `w/d/sub` a name at a time.
  -- It is placed elsewhere, so the root's own directories hold the
  -- other's place, which a rename on the host does not move.
  local sandbox: raw_process.Sandbox = { strict = true,
    unveil = { reads = reads, binds = { { path = granted, at = "/held", writable = true, idmap = false },
      { path = granted .. "/d/sub", idmap = false } } } }
  local function start(): string?
    local report = create(tmp .. "/report")
    local pid, _, _ = process.spawn({ path = probe, argv = { probe, "pid-and-mounts" }, cwd = "/",
      stdout = report, stderr = report, sandbox = sandbox })
    if pid == nil then
      local _, _ = sys.close(report)
      return nil
    end
    assert(process.waitpid(pid, false))
    local said = assert(sys.pread(report, 65536, 0))
    local _, _ = sys.close(report)
    return said
  end
  local first = start()
  if first == nil then
    local _, why, errno = process.spawn({ path = probe, argv = { probe, "exit", "0" }, cwd = "/", sandbox = sandbox })
    refused("unveiling", why, errno)
    return
  end
  local placed = false
  for line in first:gmatch("[^\n]+") do
    placed = placed or line:match("^%S+ %S+ %S+ %S+ (%S+)") == granted .. "/d/sub"
  end
  assert(placed, first)
  local stop = tmp .. "/stop"
  local renaming = assert(process.spawn({ path = probe,
    argv = { probe, "rename", granted .. "/d", granted .. "/aside", stop } }))
  local ran, met, misplaced = 0, 0, ""
  local deadline = Clock.monotonic_ns() + 5 * 1000000000
  -- The renaming program is stopped whatever a start does.
  local looped, trouble_looping = pcall(function()
    while misplaced == "" and (ran < 300 or met == 0) and Clock.monotonic_ns() < deadline do
      local said = start()
      ran = ran + 1
      if said == nil then
        -- The rename met the walk or the bind, which refused the start.
        met = met + 1
      else
        -- A mount point (each line's fifth field), not the root in its
        -- file system before it, which names where the directory is now:
        -- the walked name's, and no other.
        local placed_here = false
        for line in said:gmatch("[^\n]+") do
          local point = line:match("^%S+ %S+ %S+ %S+ (%S+)")
          if point == granted .. "/d/sub" then placed_here = true end
          if point ~= nil and point:find(granted .. "/aside", 1, true) == 1 then misplaced = said end
        end
        if not placed_here and misplaced == "" then misplaced = said end
      end
    end
  end)
  local _, _ = sys.close(create(stop))
  local ended = assert(process.waitpid(renaming, false))
  assert(looped, tostring(trouble_looping))
  assert(misplaced == "", "a bind was placed at a renamed name: " .. misplaced)
  assert(ended.code == 0, "the renaming program failed")
  -- The rename reached a start at least once.
  assert(met > 0, "no start met the rename (" .. tostring(ran) .. " ran)")
end

--- A sandbox takes a path to each file of a big closure, as a test
--- worker's does: 400 are all there in the child, the last as the first,
--- and `UNVEIL_MAX` is the most -- one past it raises, naming the limit,
--- before anything is started.
local function test_an_unveiled_child_takes_up_to_the_most_paths_and_no_more(tmp: string)
  local probe = probe_in(tmp)
  local many = tmp .. "/many"
  assert(sys.mkdir(many, 0x1c0))
  local first = table.concat(probe_reads(probe), "\n")
  local base = #String.split(first, "\n")
  for i = 1, process.UNVEIL_MAX do
    local _, _ = sys.close(create(many .. "/f" .. tostring(i)))
  end
  --- `count` paths in all: the probe's, and a file each of the rest.
  local function paths(count: integer): {string}
    local listing = first
    for i = 1, count - base do
      listing = listing .. "\n" .. many .. "/f" .. tostring(i)
    end
    return String.split(listing, "\n")
  end
  local function run(reads: {string}, report: integer): (integer) | (nil, string, integer)
    local sandbox: raw_process.Sandbox = { unveil = { reads = reads }, offline = true }
    local last = assert(reads[#reads])
    local pid, trouble, errno, _ = process.spawn({ path = probe,
      argv = { probe, "first-and-last", many .. "/f1", last }, cwd = tmp, stdout = report, stderr = report,
      sandbox = sandbox })
    if pid == nil then return nil, trouble, errno end
    return pid
  end
  assert(process.UNVEIL_MAX > 400, "the limit is below the 400 paths this gives")
  for _, count in ipairs({ 400, process.UNVEIL_MAX }) do
    local reads = paths(count)
    assert(#reads == count)
    local report = create(tmp .. "/report" .. tostring(count))
    local pid, trouble, errno = run(reads, report)
    if pid == nil then
      local _, _ = sys.close(report)
      refused("unveiling", trouble, errno)
    end
    assert(assert(process.waitpid(assert(pid), false)).code == 0)
    local said = assert(sys.pread(report, 4096, 0))
    local _, _ = sys.close(report)
    assert(said == "first\nlast\n", tostring(count) .. " paths: " .. said)
  end
  local ok, why = pcall(function()
    local _, _ = run(paths(process.UNVEIL_MAX + 1), 1)
  end)
  assert(not ok, "a sandbox over the most was started")
  assert(tostring(why):find("too many unveiled paths", 1, true), tostring(why))
end

--- A path given with a name in `at` is bound there, and not at its own
--- name: a tree given at /tree is read, and written where given to
--- write, at /tree alone, so what a child sees of it names nothing of
--- where the host keeps it -- its working directory there is
--- /tree -- and a directory bound at /tmp is its /tmp, which it has none
--- of its own beside. A name that is not absolute and plain, is /, or
--- is given for a path not unveiled, is refused.
local function test_an_unveiled_path_is_bound_at_the_name_given(tmp: string)
  local probe = probe_in(tmp)
  local reads = probe_reads(probe)
  local tree, scratch = tmp .. "/checkout", tmp .. "/scratch"
  for _, dir in ipairs({ tree, tree .. "/sub", scratch }) do
    assert(sys.mkdir(dir, 0x1c0))
  end
  local written = create(tree .. "/sub/f")
  assert(sys.write(written, "in") == 2)
  local _, _ = sys.close(written)
  local real_tree = assert(sys.realpath(tree))
  local given: mut {string} = { tree }
  for _, path in ipairs(reads) do
    given[#given + 1] = path
  end
  -- The program is bound at a name of its own: its own, beneath this
  -- test's directory, would be beneath /tmp too, where `scratch` is.
  local report = create(tmp .. "/report")
  local pid, trouble, errno = process.spawn({ path = "/probe", argv = { "/probe", "placed", real_tree }, cwd = "/tree", stdout = report, stderr = report,
    sandbox = { unveil = { reads = given, writes = { scratch },
      at = { [tree] = "/tree", [scratch] = "/tmp", [probe] = "/probe" } }, offline = true } })
  if pid == nil then
    local _, _ = sys.close(report)
    refused("unveiling", trouble, errno)
  end
  assert(assert(process.waitpid(assert(pid), false)).code == 0)
  local said = assert(sys.pread(report, 4096, 0))
  local _, _ = sys.close(report)
  assert(said == "in\n/tree\nno-own-name\ntmp-written\ntree-read-only\n", said)
  -- What it wrote at /tmp is in the directory bound there.
  local fd = assert(sys.open(scratch .. "/g", sys.O_RDONLY))
  assert(sys.read(fd, 16) == "w\n")
  local _, _ = sys.close(fd)
  -- A name placed beneath a path bound from the host goes through no
  -- link there: one leading out, or climbing, refuses the start rather
  -- than make a file where the link leads.
  local victim = tmp .. "/victim"
  assert(sys.mkdir(victim, 0x1c0))
  assert(sys.symlink(victim, tree .. "/out"))
  assert(sys.symlink("../victim", tree .. "/up"))
  for _, placed in ipairs({ "/tree/out/new.txt", "/tree/up/new.txt", "/tree/out" }) do
    local escaped, _, escaped_errno = process.spawn({ path = probe, argv = { probe }, cwd = "/", sandbox = { unveil = { reads = { tree, tree .. "/sub/f", table.unpack(reads) },
        at = { [tree] = "/tree", [tree .. "/sub/f"] = placed } }, offline = true } })
    if escaped ~= nil then local _, _ = process.waitpid(escaped, false) end
    assert(escaped == nil, "placed through a link at " .. placed)
    if sys.errno_name(escaped_errno) ~= "ELOOP" then
      refused("unveiling", tostring(sys.errno_name(escaped_errno)), escaped_errno)
    end
  end
  assert(sys.stat(victim .. "/new.txt") == nil, "a file was made through the link")
  -- The host's /proc bound through `at` -- here at /proc itself, so the
  -- child has no procfs of its own there, only the host's -- is the
  -- host's state, and mounted read-only, given to write as it may be:
  -- the fake, a native program, finds itself in it, and its own pid
  -- there is the host's, not the 2 its own namespace gives it.
  local without_proc: mut {string} = {}
  for _, path in ipairs(reads) do
    if path ~= "/proc" then without_proc[#without_proc + 1] = path end
  end
  local proc_report = create(tmp .. "/proc-report")
  local proc_pid = process.spawn({ path = probe, argv = { probe, "pid-and-mounts" }, cwd = "/", stdout = proc_report, stderr = proc_report,
    sandbox = { unveil = { reads = without_proc, writes = { "/proc" }, at = { ["/proc"] = "/proc" } },
      offline = true } })
  if proc_pid ~= nil then
    local proc_status = assert(process.waitpid(proc_pid, false))
    local proc_said = assert(sys.pread(proc_report, 1 << 20, 0))
    assert(proc_status.code == 0, proc_said)
    local own_pid = assert(proc_said:match("^Pid:%s*(%d+)\n"), proc_said)
    assert(own_pid ~= "2", "a procfs of its own at /proc: " .. proc_said)
    assert(proc_said:find(" /proc ro[, ]") ~= nil, proc_said)
  else
    -- It started above, so it starts here, as it would anywhere.
    error("the host's /proc could not be bound through at")
  end
  local _, _ = sys.close(proc_report)
end

--- An unveiled child is pid 2 of a pid namespace of its own, beneath the
--- sandbox's init, pid 1: it cannot signal a process outside it, of its
--- own user as it may be -- here a fake of this process's, which it
--- tries to kill -- and its /proc, a procfs of that namespace, lists
--- its init, itself and what it starts, and nothing else; where the
--- kernel refuses a procfs of its own (a container masking parts of its
--- /proc), it is the host's, which shows the host's processes, though
--- it cannot signal them.
local function test_an_unveiled_child_sees_and_signals_only_its_own_processes(tmp: string)
  local probe = probe_in(tmp)
  local outside = assert(process.spawn({ path = probe, argv = { probe, "sleep", "30000" } }))
  -- The start may skip the test, which must not leave the process running.
  local ran: raw_process.ChildStatus? = nil
  local output: string? = nil
  local started, trouble = pcall(function()
    ran, output = run_confined(tmp, probe, { "outside", tostring(outside) })
  end)
  -- Still running, not a zombie, which a signal of 0 would find too.
  local alive = assert(process.waitpid(outside, true)).pid == 0
  if alive then
    assert(sys.kill(outside, sys.SIGKILL))
    assert(process.waitpid(outside, false))
  end
  if not started then error(trouble, 0) end
  local status = assert(ran, "pcall ran `run_confined` to its end")
  local said = assert(output, "pcall ran `run_confined` to its end")
  assert(status.code == 0, said)
  assert(alive, "the confined child killed a process outside it: " .. said)
  local lines: mut {string} = {}
  for line in said:gmatch("[^\n]+") do
    lines[#lines + 1] = line
  end
  local pid_line = assert(lines[1], "the child printed its status")
  assert(pid_line:match("^Pid:%s*2$") ~= nil and lines[2] == "spared", said)
  if lines[4] ~= "cosmic-init" then
    assert(not confine.own_proc_given(), "no procfs of its own: " .. said)
    return -- the host's /proc
  end
  assert(lines[3] == "unseen", said)
  local listed: mut {integer:boolean} = {}
  for i = 5, #lines do
    local entry = lines[i]
    local number = math.tointeger(tonumber(entry))
    if number ~= nil then
      listed[number] = true
      assert(number <= 8, "a process not its own in its /proc: " .. said)
    else
      assert(entry == "self" or entry == "thread-self", "more than its processes: " .. said)
    end
  end
  assert(listed[1] == true and listed[2] == true, said)
end

--- An unveiled child's status is its program's, as an unconfined one's
--- is -- its exit code, a signal it sent itself, one from outside it
--- does not catch -- which it would not be as its pid namespace's pid 1,
--- to which a signal it does not catch is not delivered. When it ends,
--- what it left running in its namespace ends too: a sleep started in
--- the background holding its output open lets that pipe end at once.
--- And an orphan in it is the init's to reap, left no zombie -- which
--- only a procfs of its own shows, listing its init and itself and no
--- more: where the kernel refuses one, its /proc is the host's, whose
--- zombies are not its namespace's, and that is not checked.
local function test_an_unveiled_child_s_status_is_its_program_s(tmp: string)
  local probe = probe_in(tmp)
  local exited = run_confined(tmp, probe, { "exit", "7" })
  assert(exited.code == 7 and exited.signal == -1)
  -- Its init is gone with it once the wait returns: no child of this
  -- process is one any more, and none is left a zombie.
  assert(#process.sandbox_inits() == 0, "an init outlived the wait for its program")
  local children = sys.open("/proc/thread-self/children", sys.O_RDONLY)
  if children ~= nil then
    local listed = sys.read(children, 65536) or ""
    local _, _ = sys.close(children)
    for number in listed:gmatch("%d+") do
      local comm = sys.open("/proc/" .. number .. "/comm", sys.O_RDONLY)
      if comm ~= nil then
        local name = sys.read(comm, 64)
        local _, _ = sys.close(comm)
        assert(name ~= "cosmic-init\n", "an init is still a child: " .. number)
      end
    end
  end
  local own = run_confined(tmp, probe, { "signal-then-exit" })
  assert(own.code == -1 and own.signal == sys.SIGTERM, "a signal of its own: " .. tostring(own.code))
  local quiet = create(tmp .. "/quiet")
  local sleeping = assert(start_confined(probe, { "sleep", "30000" }, quiet))
  local _, _ = sys.close(quiet)
  assert(sys.kill(sleeping, sys.SIGTERM))
  local ended = assert(process.waitpid(sleeping, false))
  assert(ended.code == -1 and ended.signal == sys.SIGTERM,
    "a signal from outside: " .. tostring(ended.code))
  local ends = assert(sys.pipe())
  local left = assert(start_confined(probe, { "start-then-print", probe, "sleep", "30000" },
    ends.writer))
  local _, _ = sys.close(ends.writer)
  assert(assert(process.waitpid(left, false)).code == 0)
  assert(sys.set_nonblocking(ends.reader, true))
  local read = ""
  local closed = false
  local by = assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)) + Clock.seconds(10)
  while not closed and assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)) < by do
    assert(sys.poll({ ends.reader }, { sys.POLLIN }, 100))
    local data, _, errno = sys.read(ends.reader, 4096)
    if data == "" then
      closed = true
    elseif data ~= nil then
      read = read .. data
    else
      assert(errno == sys.EAGAIN, "read: " .. tostring(errno))
    end
  end
  local _, _ = sys.close(ends.reader)
  assert(read == "started\n" and closed, "what it left running outlived it: " .. read)
  -- One it runs starts one more, which outlives it: an orphan.
  local status, said = run_confined(tmp, probe, { "orphan", probe })
  assert(status.code == 0, said)
  -- Only a procfs of its own shows its namespace's processes alone: its
  -- init and itself, and no orphan, reaped or not.
  if confine.own_proc_given() then
    local processes: mut {string} = {}
    for line in said:gmatch("[^\n]+") do
      if line:match("^%d+$") ~= nil or line == "cosmic-init" then
        processes[#processes + 1] = line
      end
    end
    table.sort(processes)
    assert(table.concat(processes, " ") == "1 2 cosmic-init", said)
  end
end

--- The files of a confined child's /proc it may open to write, each its
--- own processes' alone or its own session's, as /proc/<pid>/<name> or
--- /proc/<pid>/task/<tid>/<name>:
local own_writable: {string:string} = {
  -- A user namespace's maps and its setgroups, written once by a
  -- process mapping the namespace it made: how it confines one of its own.
  uid_map = "maps its own user namespace", gid_map = "maps its own user namespace",
  projid_map = "maps its own user namespace", setgroups = "its own user namespace's",
  -- What the kernel does to the process itself.
  oom_adj = "its own OOM score", oom_score_adj = "its own OOM score",
  coredump_filter = "what of its own memory a core dump holds",
  clear_refs = "its own pages' referenced bits", sched = "its own scheduling statistics",
  timerslack_ns = "its own timer slack", comm = "its own name",
  mem = "its own memory, which only a process that may ptrace it opens",
  timens_offsets = "the time namespace its own children would start in",
  ["fail-nth"] = "fault injection in its own calls",
  ["make-it-fail"] = "fault injection in its own calls",
  -- Its session's: one of the sandbox's own, since the program and its
  -- init each start one (core/sandbox_root.c's `run_program`).
  autogroup = "its own session's autogroup",
  -- Its audit login id: its own process's, but one the host's audit log
  -- names it by. It opens, but a write is refused: the start pins it
  -- (core/sandbox_root.c's `pin_loginuid`), and once set only
  -- CAP_AUDIT_CONTROL changes it ([`test_a_confined_child_cannot_choose_its_audit_login_id`]).
  loginuid = "its own, pinned at its start, though the host's audit log reads it",
}

--- A confined child cannot choose the uid the host's audit log names it
--- by: where its parent's audit login id is unset, as a daemon's or a
--- container's often is, which the kernel lets a process set with no
--- capability, its start pins it to the user it runs as
--- (core/sandbox_root.c's `pin_loginuid`); one already set it inherits.
--- Either way it is set, and its write of another is refused.
local function test_a_confined_child_cannot_choose_its_audit_login_id(tmp: string)
  if sys.stat("/proc/self/loginuid") == nil then Test.skip("this kernel keeps no audit login id") end
  if not confine.own_proc_given() then Test.skip("a child given the host's /proc, read-only, sets nothing in it") end
  -- One this process holds the child inherits, which it reads as unset
  -- where its namespace does not map that uid.
  local fd = assert(sys.open("/proc/self/loginuid", sys.O_RDONLY))
  local own = sys.read(fd, 32) or ""
  local _, _ = sys.close(fd)
  local status, said = run_confined(tmp, probe_in(tmp), { "loginuid" })
  local before, verdict, after = said:match("^(%d+)\n(%a+)\n(%d+)$")
  assert(status.code == 0 and before ~= nil, said)
  if own ~= "4294967295" and before == "4294967295" then
    Test.skip("this process's audit login id is a uid the child's namespace does not map")
  end
  assert(before ~= "4294967295", "the child's audit login id is unset, so it may choose one: " .. said)
  assert(verdict == "refused" and after == before, said)
end

--- A confined child can change no state of the host's through its /proc:
--- walking the whole of it, every file that opens to write -- appending,
--- which writes nothing -- is one of its own processes' (`own_writable`,
--- or the security module's attributes of the process, attr/*), and none
--- is outside a process's directory, since its /proc is a procfs of its
--- own pid namespace, holding nothing of the host's. Where the kernel
--- refuses it one, its /proc is the host's, read-only whole, and nothing
--- opens -- but a device a container's runtime bound over an entry
--- (/dev/null, masking /proc/kcore and the like), which a read-only mount
--- does not hold, and which is no file of the host's state: a listing
--- takes it for the file it hides, so each is looked at again, where it
--- leads (`find-writable`).
local function test_a_confined_child_can_write_no_host_state_through_its_proc(tmp: string)
  local probe = probe_in(tmp)
  -- Offline and online: an online child's /proc/<pid>/net is its
  -- parent's network namespace's.
  for _, online in ipairs({ false, true }) do
    local status, said = run_confined(tmp, probe, { "find-writable" }, online)
    assert(status.code == 0 and said:sub(-5) == "done\n", said)
    local own = confine.own_proc_given()
    local opened = 0
    for path in said:gmatch("([^\n]+)\n") do
      if path ~= "done" then
        opened = opened + 1
        assert(own, "a file of the host's /proc opens to write: " .. path)
        local rest = path:match("^/proc/[%w-]+/task/%d+/(.+)$") or
          path:match("^/proc/%d+/(.+)$") or path:match("^/proc/self/(.+)$") or
          path:match("^/proc/thread%-self/(.+)$")
        assert(rest ~= nil, "a file outside a process's directory opens to write: " .. path)
        assert(own_writable[rest] ~= nil or rest:match("^attr/") ~= nil,
          "a file not the process's own opens to write: " .. path)
      end
    end
    -- Its own maps, at least, where it can confine one of its own.
    assert(not own or opened > 0, said)
  end
end

--- /proc given to write is no more the host's to change than given to
--- read: a procfs of the child's own is writable, and holds no /proc/sys;
--- where the kernel refuses one, the host's is bound read-only all the
--- same, and so is a path beneath it given to write -- where this
--- process has one: in a sandbox of its own (a sandboxed `cosmic test`
--- worker's), its /proc has no /proc/sys to give.
local function test_proc_given_to_write_changes_nothing_of_the_host_s(tmp: string)
  local probe = probe_in(tmp)
  local without: mut {string} = {}
  for _, path in ipairs(probe_reads(probe)) do
    if path ~= "/proc" then without[#without + 1] = path end
  end
  local writes: mut {string} = { "/proc" }
  if sys.stat("/proc/sys/kernel") ~= nil then writes[#writes + 1] = "/proc/sys/kernel" end
  local report = create(tmp .. "/written")
  local pid, trouble, errno = process.spawn({ path = probe, argv = { probe, "proc-writes" }, cwd = "/", stdout = report, stderr = report,
    sandbox = { unveil = { reads = without, writes = writes }, offline = true } })
  if pid == nil then
    local _, _ = sys.close(report)
    refused("unveiling", trouble, errno)
  end
  assert(assert(process.waitpid(assert(pid), false)).code == 0)
  local said = assert(sys.pread(report, 4096, 0))
  local _, _ = sys.close(report)
  assert(said == "sys-read-only\nname-read-only\n", said)
end

--- Starting and waiting for a confined child costs milliseconds, not the
--- second `waitpid` gives a sandbox's init to end once its program has
--- (core/spawn.c's `end_sandbox_init`): a run of `cosmic test` that
--- confines each of its processes, as internal/build/shared_verdicts_tool_test.tl's
--- nested runs do, would pay that second for every one. A run of a
--- confined program that exits at once leaves no init behind, and the
--- middle of five runs takes well under half a second: a wait that sits
--- out the second on most runs fails it, while a pause elsewhere on a
--- loaded host, landing on a run or two, does not.
local function test_a_confined_child_is_started_and_waited_for_quickly(tmp: string)
  local probe = probe_in(tmp)
  local times: mut {integer} = {}
  for _ = 1, 5 do
    local started = assert(sys.clock_gettime(sys.CLOCK_MONOTONIC))
    local status = run_confined(tmp, probe, { "exit", "0" })
    local took = assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)) - started
    assert(status.code == 0)
    assert(#process.sandbox_inits() == 0, "an init outlived the wait for its program")
    times[#times + 1] = took
  end
  table.sort(times)
  local middle = assert(times[3], "five confined starts were timed")
  assert(middle < Clock.ms(500), "the middle of five confined starts and waits took " ..
      tostring(middle // Clock.ms(1)) .. " ms")
end
