--- [`Child.start`]'s `policy` with isolation (cosmic/child/init.tl): `isolate`
--- "file", a root of the child's own holding only what is granted, and
--- "proc", a pid namespace and a /proc of its own; `loopback` and `u`
--- grants, which give it a network namespace of its own. The kernel's own
--- verdict on live children: the child is a fake built from
--- internal/build/child_policy_fake.tl, a static program that runs the case its
--- args name, so a refusal shows as a case that fails. They need a sandbox that nests (`requires`): where the
--- platform has none they are not applicable, and where this host gives no
--- user namespace, Landlock or seccomp each skips itself (Test.skip). The
--- refusals that come before a child, which hold on every platform, are in
--- cosmic/child_policy_anywhere_test.tl.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local searchable = require("internal.build.searchable")
local Fake = require("cosmic.fake")
local unix_socket = require("internal.build.unix_socket")
local ChildPolicy = require("internal.build.child_policy_fixture")

--- The temporary directory, and a loopback address for the host's own
--- listener the child must not reach. `nests`: a policy's isolation makes
--- a root of its own, which a worker held by a Landlock ruleset cannot.
--- The system's files, for a script run by /bin/sh.
Test.policy{
  profiles = { "system" },
  grants = { { calls = "nest" } },
  loopback = { "127.0.0.1" },
  env = { "TMPDIR" },
  requires = { "nest" },
}

--- A program, a directory to run in and its grants: the program's file,
--- which the child needs to run, and the directory, which its start needs.
local record Place
  probe: string
  work: string
  grants: {Sandbox.Grant}
  --- The program alone, to run in `home`, its directory: no grant of a
  --- directory, which a `u` grant below Landlock ABI 9 allows none beside it.
  bare: {Sandbox.Grant}
  home: string
end

--- Builds the fake and a working directory holding `ro/a` and, beside
--- it, `other/b`, which nothing grants.
local function placed(tmp: string): Place
  local probe = assert(Fake.build(searchable.open(tmp) .. "/fake", ChildPolicy.FAKE))
  local work = tmp .. "/work"
  assert(Fs.mkdirs(work))
  assert(Fs.mkdirs(work .. "/ro"))
  assert(Fs.mkdirs(tmp .. "/other"))
  assert(Fs.write(work .. "/ro/a", "alpha\n"))
  assert(Fs.write(tmp .. "/other/b", "beta\n"))
  return { probe = probe, work = work,
    grants = { { path = probe, letters = "rx" }, { path = work, letters = "r" } },
    bare = { { path = probe, letters = "rx" } }, home = Fs.dirname(probe) }
end

--- The pids /proc lists, from `ls /proc`'s lines.
local function pids(listing: string): {integer}
  local found: mut {integer} = {}
  for line in listing:gmatch("[^\n]+") do
    local number = tonumber(line)
    local whole = if number ~= nil then math.tointeger(number) else nil end
    if whole ~= nil then found[#found + 1] = whole end
  end
  return found
end

--- A mount of /proc/self/mountinfo.
local record Mount
  --- The mount's options.
  options: string
  --- Its file system's type.
  fstype: string
  --- Its file system's own options.
  super: string
end

--- The mount at `point` in a /proc/self/mountinfo `text`, or nil.
local function mount_at(text: string, point: string): Mount?
  for line in text:gmatch("[^\n]+") do
    local left, right = line:match("^(.-) %- (.*)$")
    if left ~= nil and right ~= nil then
      local fields: mut {string} = {}
      for word in left:gmatch("%S+") do
        fields[#fields + 1] = word
      end
      if fields[5] == point then
        local rest: mut {string} = {}
        for word in right:gmatch("%S+") do
          rest[#rest + 1] = word
        end
        -- A mountinfo line names its options, fstype and super options.
        local options = assert(fields[6], "a mountinfo line names its options")
        local fstype = assert(rest[1], "a mountinfo line names its fstype")
        local super = assert(rest[3], "a mountinfo line names its super options")
        return { options = options, fstype = fstype, super = super }
      end
    end
  end
  return nil
end

local function test_isolate_file_gives_a_root_of_only_what_is_granted(tmp: string)
  local at = placed(tmp)
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = at.grants }
  local read = ChildPolicy.under(at.probe, policy, at.work, { "cat", "ro/a" })
  assert(read.code == 0 and read.said == "alpha\n", tostring(read.code) .. ": " .. read.said)
  -- What is not granted is not there: not refused, absent.
  local other = ChildPolicy.under(at.probe, policy, at.work, { "cat", tmp .. "/other/b" })
  assert(other.code == 1 and other.said:find("No such file or directory", 1, true) ~= nil, other.said)
  assert(not other.said:find("Permission denied", 1, true), other.said)
  local host = ChildPolicy.under(at.probe, policy, at.work, { "present", "/etc" })
  assert(host.code == 1 and host.said:find("not there", 1, true) ~= nil, host.said)
  -- A grant read-only is not written.
  local blind = ChildPolicy.under(at.probe, policy, at.work, { "create", "ro/new", "x" })
  assert(blind.code == 1 and (blind.said:find("denied", 1, true) or -- checked: or_mix
    blind.said:find("Read-only", 1, true)), blind.said)
  -- The directories the grants stand in exist, to reach them, and are
  -- not themselves granted: Landlock refuses listing one.
  local listed = ChildPolicy.under(at.probe, policy, at.work, { "ls", "/tmp" })
  assert(listed.code == 1 and listed.said:find("Permission denied", 1, true) ~= nil, listed.said)
  -- Nothing is made at the root itself: the root is mounted read-only. A create and a mkdir take the
  -- mount's write access before Landlock's hooks run, so the refusal is the mount's.
  for _, args in ipairs({ { "create", "/planted", "x" }, { "mkdirs", "/planted-dir" } }) do
    local made = ChildPolicy.under(at.probe, policy, at.work, args)
    assert(made.code == 1 and made.said:find("Read-only file system", 1, true) ~= nil, args[1]! .. ": " .. made.said)
  end
end

local function test_isolate_file_has_a_proc_of_its_own_holding_its_own_processes(tmp: string)
  local at = placed(tmp)
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = at.grants }
  local listed = ChildPolicy.under(at.probe, policy, at.work, { "ls", "/proc" })
  assert(listed.code == 0, listed.said)
  -- Its init is pid 1 and the program, the child's own, pid 2; no other.
  local found = pids(listed.said)
  assert(#found == 2 and found[1] == 1 and found[2] == 2, listed.said)
  local own = ChildPolicy.under(at.probe, policy, at.work, { "status-field", "Pid" })
  assert(own.code == 0 and own.said:find("^Pid:%s+2\n") ~= nil, own.said)
  -- The host's /proc/sys and the like are not in a procfs of this pid space.
  local sys_dir = ChildPolicy.under(at.probe, policy, at.work, { "present", "/proc/sys" })
  assert(sys_dir.code == 1, sys_dir.said)
  -- It reads its own /proc, as a program expects (Landlock's rule on it).
  local mounts = ChildPolicy.under(at.probe, policy, at.work, { "cat", "/proc/self/mountinfo" })
  assert(mounts.code == 0 and mount_at(mounts.said, "/proc") ~= nil, mounts.said)
end

--- A child in a pid namespace of its own that catches nothing is ended by a
--- timeout's SIGTERM, not left for the SIGKILL after the grace period: it is
--- its namespace's pid 2, not the pid 1 that would pass over a signal it does
--- not catch from outside the namespace.
local function test_a_timeout_ends_a_child_of_a_pid_space_that_catches_nothing(tmp: string)
  local at = placed(tmp)
  local ran, why = Child.run({ at.probe, "sleep-forever" }, { cwd = at.work, timeout_ns = 200000000,
    policy = { isolate = { "file" }, grants = at.grants }, stdout = "null", stderr = "null" })
  if ran == nil then
    assert(ChildPolicy.unsandboxable(tostring(why)), why)
    Test.skip(tostring(why), ChildPolicy.need(tostring(why)))
    return
  end
  assert(ran.timed_out and ran.signal == sys.SIGTERM, "ended by " .. tostring(ran.signal))
end

local function test_a_grant_with_from_appears_at_its_name_and_the_host_path_does_not(tmp: string)
  local at = placed(tmp)
  assert(Fs.mkdirs(tmp .. "/hostdata"))
  assert(Fs.write(tmp .. "/hostdata/c", "gamma\n"))
  local policy: Sandbox.Policy = { isolate = { "file" },
    grants = ChildPolicy.with(at.grants, { path = "/data", letters = "r", from = tmp .. "/hostdata" }) }
  local read = ChildPolicy.under(at.probe, policy, at.work, { "cat", "/data/c" })
  assert(read.code == 0 and read.said == "gamma\n", tostring(read.code) .. ": " .. read.said)
  local host = ChildPolicy.under(at.probe, policy, at.work, { "cat", tmp .. "/hostdata/c" })
  assert(host.code == 1 and host.said:find("No such file or directory", 1, true) ~= nil, host.said)
  -- The mount point is the sandbox's own: the host has no /data made.
  local made, _ = Fs.stat("/data")
  assert(made == nil)
end

local function test_a_writable_grant_is_mounted_noexec_unless_it_is_granted_x(tmp: string)
  local at = placed(tmp)
  for _, dir in ipairs({ "rwc", "rwcx", "r" }) do
    assert(Fs.mkdirs(tmp .. "/g" .. dir))
  end
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = ChildPolicy.with(at.grants,
    { path = tmp .. "/grwc", letters = "rwc" }, { path = tmp .. "/grwcx", letters = "rwcx" },
    { path = tmp .. "/gr", letters = "r" }) }
  local mounts = ChildPolicy.under(at.probe, policy, at.work, { "cat", "/proc/self/mountinfo" })
  assert(mounts.code == 0, mounts.said)
  local function options(name: string): string
    local real = assert(sys.realpath(tmp .. "/" .. name))
    local held = mount_at(mounts.said, real)
    assert(held ~= nil, name .. " is not mounted: " .. mounts.said)
    return held.options
  end
  assert(options("grwc"):find("noexec", 1, true) and options("grwc"):find("rw", 1, true))
  assert(not options("grwcx"):find("noexec", 1, true), options("grwcx"))
  assert(options("grwcx"):find("rw", 1, true))
  -- A read-only grant may still be mapped executable, a library's way.
  assert(not options("gr"):find("noexec", 1, true) and options("gr"):find("ro", 1, true) ~= nil)
  -- It writes where it may.
  local wrote = ChildPolicy.under(at.probe, policy, at.work, { "create-and-cat", tmp .. "/grwc/n", "x" })
  assert(wrote.code == 0 and wrote.said == "x\n", wrote.said)
end

--- Grants given out of order, a nested one first and several of one
--- length, are each mounted with their own letters: the start places a
--- shorter path before a longer one, and moves each grant's letters
--- with it.
local function test_grants_out_of_order_keep_their_letters_and_nest(tmp: string)
  local at = placed(tmp)
  for _, dir in ipairs({ "a/w", "b", "c", "d" }) do
    assert(Fs.mkdirs(tmp .. "/" .. dir))
  end
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = ChildPolicy.with(at.grants,
    { path = tmp .. "/a/w", letters = "rwc" }, { path = tmp .. "/d", letters = "rwcx" },
    { path = tmp .. "/a", letters = "r" }, { path = tmp .. "/c", letters = "r" },
    { path = tmp .. "/b", letters = "rwc" }) }
  local mounts = ChildPolicy.under(at.probe, policy, at.work, { "cat", "/proc/self/mountinfo" })
  assert(mounts.code == 0, mounts.said)
  local function options(name: string): string
    local real = assert(sys.realpath(tmp .. "/" .. name))
    local held = mount_at(mounts.said, real)
    assert(held ~= nil, name .. " is not mounted: " .. mounts.said)
    return held.options
  end
  assert(options("a"):find("ro", 1, true) ~= nil, options("a"))
  assert(options("c"):find("ro", 1, true) ~= nil, options("c"))
  for _, name in ipairs({ "a/w", "b" }) do
    assert(options(name):find("rw", 1, true) and options(name):find("noexec", 1, true), name .. ": " .. options(name))
  end
  assert(options("d"):find("rw", 1, true) and not options("d"):find("noexec", 1, true), options("d"))
  -- The nested grant is on top of the one above it: it writes there.
  local wrote = ChildPolicy.under(at.probe, policy, at.work, { "create-and-cat", tmp .. "/a/w/n", "x" })
  assert(wrote.code == 0 and wrote.said == "x\n", wrote.said)
end

local function test_tmp_under_isolate_file_is_a_tmpfs_of_the_sandboxs_own(tmp: string)
  local at = placed(tmp)
  local policy: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true }, grants = at.grants }
  local mounts = ChildPolicy.under(at.probe, policy, at.work, { "cat", "/proc/self/mountinfo" })
  local held = mount_at(mounts.said, "/tmp")
  assert(held ~= nil, mounts.said)
  assert(held.fstype == "tmpfs" and held.options:find("noexec", 1, true) ~= nil, held.options)
  assert(held.super:find("size=262144k", 1, true), held.super)
  local sized = ChildPolicy.under(at.probe, { ...policy, limits = { tmp_bytes = 65536 } }, at.work,
    { "cat", "/proc/self/mountinfo" })
  assert(assert(mount_at(sized.said, "/tmp"), sized.said).super:find("size=64k", 1, true), sized.said)
  local used = ChildPolicy.under(at.probe, policy, at.work,
    { "tmp-use" })
  assert(used.code == 0 and used.said:find("^TMPDIR=/tmp\nx\n") ~= nil and used.said:find("\nn\n") ~= nil,
    used.said)
  -- Nothing of it is on the host: a tmpfs of the sandbox's own.
  local mine, _ = Fs.list(tmp)
  assert(mine ~= nil)
  for _, name in ipairs(mine) do
    assert(not name:find("cosmic-sandbox-", 1, true), name)
  end
  -- Without tmp, no /tmp.
  local gone = ChildPolicy.under(at.probe, { ...policy, setup = { ...(policy.setup or {}), tmp = false } }, at.work, { "present", "/tmp/n" })
  assert(gone.code == 1, gone.said)
end

--- A program beneath /tmp is the host's file, bound in over the sandbox's own /tmp: its start grants it `rx`,
--- with a grant of `r` alone of its directory.
local function test_a_program_beneath_tmp_starts_over_the_sandboxs_own_tmp(tmp: string)
  if tmp:sub(1, 5) ~= "/tmp/" then
    Test.skip("the test's directory is not beneath /tmp: " .. tmp)
  end
  local at = placed(tmp)
  local dir = tmp .. "/beneath-tmp"
  assert(Fs.mkdirs(dir))
  local program = dir .. "/fake"
  assert(Fs.write(program, assert(Fs.read(at.probe))))
  assert(Fs.chmod(program, 0x1ed)) -- rwxr-xr-x
  local policy: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true }, grants = { { path = dir, letters = "r" } } }
  local ran = ChildPolicy.under(program, policy, dir, { "env-of", "TMPDIR" })
  assert(ran.code == 0 and ran.said == "TMPDIR=/tmp\n", ran.said)
end

local function test_a_grant_of_tmp_with_x_makes_the_sandboxs_own_tmp_executable(tmp: string)
  local at = placed(tmp)
  local args = { "copy-and-run", at.probe }
  local plain: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true, set_env = { TMPDIR = "/tmp/mine" } },
    grants = ChildPolicy.with(at.grants, { calls = "fattr" }, { calls = "fork" }) }
  local refused = ChildPolicy.under(at.probe, plain, at.work, args)
  -- No letters of its own: noexec, and a TMPDIR beneath /tmp that set_env names stays.
  assert(refused.code ~= 0 and refused.said:find("TMPDIR=/tmp/mine\n", 1, true) ~= nil, refused.said)
  local run_here: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true, set_env = { TMPDIR = "/tmp/mine" } },
    grants = ChildPolicy.with(at.grants, { path = "/tmp", letters = "rwxc" }, { calls = "fattr" }, { calls = "fork" }) }
  local mounts = ChildPolicy.under(at.probe, run_here, at.work, { "cat", "/proc/self/mountinfo" })
  local held = mount_at(mounts.said, "/tmp")
  assert(held ~= nil and held.fstype == "tmpfs" and not held.options:find("noexec", 1, true), mounts.said)
  local ran = ChildPolicy.under(at.probe, run_here, at.work, args)
  assert(ran.code == 0 and ran.said:find("^TMPDIR=/tmp/mine\n") ~= nil, ran.said)
  -- A TMPDIR outside /tmp is /tmp, as it was.
  local elsewhere: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true, set_env = { TMPDIR = "/var/x" } },
    grants = at.grants }
  local named = ChildPolicy.under(at.probe, elsewhere, at.work, { "env-of", "TMPDIR" })
  assert(named.said == "TMPDIR=/tmp\n", named.said)
  -- One in a directory granted w and c stays, but not where the grant reads alone.
  -- Its own name in the root, since one beneath /tmp stays whatever grants it.
  local dir = assert(Fs.absolute(tmp)) .. "/granted"
  assert(Fs.mkdirs(dir .. "/temp"))
  local function named_under(want: string, ...: Sandbox.Grant)
    local inside: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true, set_env = { TMPDIR = "/granted/temp" } },
      grants = ChildPolicy.with(at.grants, ...) }
    local said = ChildPolicy.under(at.probe, inside, at.work, { "env-of", "TMPDIR" }).said
    assert(said == "TMPDIR=" .. want .. "\n", said)
  end
  named_under("/granted/temp", { path = "/granted", from = dir, letters = "rwxc" })
  named_under("/tmp", { path = "/granted", from = dir, letters = "rx" })
  for _, bad in ipairs({ "/tmp/../etc", "/tmp/./x", "/tmp/a/../b" }) do
    local odd_dir: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true, set_env = { TMPDIR = bad } },
      grants = at.grants }
    local reset = ChildPolicy.under(at.probe, odd_dir, at.work, { "env-of", "TMPDIR" })
    assert(reset.said == "TMPDIR=/tmp\n", bad .. ": " .. reset.said)
  end
  -- /tmp has no other letters than the two.
  local odd: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true },
    grants = ChildPolicy.with(at.grants, { path = "/tmp", letters = "r" }) }
  local _, why = Child.run({ at.probe, "print", "x" }, { timeout_ns = Child.FOREVER, policy = odd, cwd = at.work })
  assert(tostring(why):find("sandbox's own /tmp, which tmp makes", 1, true), tostring(why))
end

local function test_isolate_proc_alone_has_its_own_proc_and_the_hosts_files_by_grants(tmp: string)
  local at = placed(tmp)
  local policy: Sandbox.Policy = { isolate = { "proc" },
    grants = ChildPolicy.with(at.grants, { path = tmp .. "/other", letters = "r" }) }
  local listed = ChildPolicy.under(at.probe, policy, at.work, { "ls", "/proc" })
  local found = pids(listed.said)
  assert(listed.code == 0 and #found == 2 and found[1] == 1 and found[2] == 2, listed.said)
  -- The host's filesystem, held by the grants and not hidden by a root.
  local granted = ChildPolicy.under(at.probe, policy, at.work, { "cat", tmp .. "/other/b" })
  assert(granted.code == 0 and granted.said == "beta\n", granted.said)
  local ungranted = ChildPolicy.under(at.probe, { isolate = { "proc" }, grants = at.grants }, at.work,
    { "cat", tmp .. "/other/b" })
  assert(ungranted.code == 1 and ungranted.said:find("Permission denied", 1, true) ~= nil, ungranted.said)
  -- tmp is a host directory here, as without isolate.
  local made = ChildPolicy.under(at.probe, { ...policy, setup = { ...(policy.setup or {}), tmp = true } }, at.work, { "env-of", "TMPDIR" })
  assert(made.code == 0 and made.said:find("^TMPDIR=/", 1) ~= nil and not made.said:find("^TMPDIR=/tmp\n"),
    made.said)
end

local function test_loopback_gives_a_network_of_its_own_the_host_does_not_share(tmp: string)
  local at = placed(tmp)
  local host = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = 1000000000 }))
  local port = assert(host.address.port)
  -- Nothing is vacuous: the test itself reaches that listener.
  local probe_conn = assert(Net.connect(Net.tcp("127.0.0.1", port)))
  assert(probe_conn:close())
  local policy: Sandbox.Policy = { grants = ChildPolicy.with(at.grants, { loopback = "127.0.0.1" }) }
  -- The child binds, connects and accepts on its own loopback ...
  local inside = ChildPolicy.under(at.probe, policy, at.work, { "loopback-tcp", "127.0.0.1" })
  assert(inside.code == 0 and inside.said == "connected\n", inside.said)
  -- ... and cannot reach the host's, whose port it names.
  local across = ChildPolicy.under(at.probe, policy, at.work, { "connect-tcp", "127.0.0.1", tostring(port) })
  assert(across.said ~= "connected\n" and across.said:find("refused", 1, true) ~= nil, across.said)
  assert(host:close())
  -- With isolate file as well.
  local rooted = ChildPolicy.under(at.probe, { isolate = { "file" },
    grants = ChildPolicy.with(at.grants, { loopback = "127.0.0.1" }) }, at.work, { "loopback-tcp", "127.0.0.1" })
  assert(rooted.code == 0 and rooted.said == "connected\n", rooted.said)
end

local function test_inet_sockets_stay_refused_without_loopback(tmp: string)
  local at = placed(tmp)
  local plain = ChildPolicy.under(at.probe, { grants = at.grants }, at.work, { "loopback-tcp", "127.0.0.1" })
  assert(plain.said ~= "connected\n" and plain.said:find("not permitted", 1, true) ~= nil, plain.said)
  -- A unix grant gives the network namespace and unix sockets, not inet ones.
  local socket = tmp .. "/inet.sock"
  unix_socket.skip_if_refused(tmp)
  local server = assert(Net.listen(Net.unix(socket), { timeout_ns = 1000000000 }))
  local unix = ChildPolicy.under(at.probe, { isolate = { "file" },
    grants = ChildPolicy.with(at.bare, { path = socket, letters = "u" }) }, at.home,
    { "loopback-tcp", "127.0.0.1" })
  assert(server:close())
  assert(unix ~= nil and unix.said ~= "connected\n" and unix.said:find("not permitted", 1, true) ~= nil, -- checked: compare_disjoint
    unix.said)
end

local function test_a_u_grant_under_isolate_file_reaches_the_socket_bound_into_the_root(tmp: string)
  local at = placed(tmp)
  local socket = tmp .. "/s.sock"
  unix_socket.skip_if_refused(tmp)
  local server = assert(Net.listen(Net.unix(socket), { timeout_ns = 1000000000 }))
  local policy: Sandbox.Policy = { isolate = { "file" },
    grants = ChildPolicy.with(at.bare, { path = socket, letters = "u" }) }
  local reached = ChildPolicy.under(at.probe, policy, at.home, { "connect", socket })
  assert(reached.code == 0 and reached.said == "connected\n", reached.said)
  -- Not granted, the socket is not in the root at all, nor may it make one.
  local without = ChildPolicy.under(at.probe, { isolate = { "file" }, grants = at.bare }, at.home,
    { "connect", socket })
  assert(without.said ~= "connected\n" and without.said:find("not permitted", 1, true) ~= nil, without.said)
  assert(server:close())
end

--- A `u` grant reaches the one socket it names. Below Landlock ABI 9 the root
--- cannot tell it from another socket a granted directory holds, and the filter
--- lets the program connect to any: the start is refused. At ABI 9 or more
--- Landlock holds it, and the other socket is out of reach.
local function test_a_u_grant_beside_a_directory_of_sockets_is_refused_or_held(tmp: string)
  local at = placed(tmp)
  assert(Fs.mkdirs(tmp .. "/socks"))
  unix_socket.skip_if_refused(tmp)
  local granted = assert(Net.listen(Net.unix(tmp .. "/socks/s.sock"), { timeout_ns = 1000000000 }))
  local other = assert(Net.listen(Net.unix(tmp .. "/socks/s2.sock"), { timeout_ns = 1000000000 }))
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = ChildPolicy.with(at.bare,
    { path = tmp .. "/socks", letters = "r" }, { path = tmp .. "/socks/s.sock", letters = "u" }) }
  local result, why = Child.run({ at.probe, "connect", tmp .. "/socks/s2.sock" },
    { timeout_ns = Child.FOREVER, policy = policy, cwd = at.home, stdout = "capture", stderr = "stdout" })
  if result == nil then
    if why.message:find("ABI 9", 1, true) then
      assert(why.message:find("beside a directory", 1, true), why)
    else
      assert(ChildPolicy.unsandboxable(tostring(why)), why)
      assert(granted:close())
      assert(other:close())
      Test.skip(tostring(why), ChildPolicy.need(tostring(why)))
      return
    end
  else
    -- Landlock ABI 9: the socket the grant does not name is refused.
    assert(result.stdout ~= "connected\n", result.stdout)
  end
  assert(granted:close())
  assert(other:close())
end

--- A grant of a file that is no socket stands beside a `u` one at any ABI.
local function test_a_u_grant_beside_files_alone_is_met(tmp: string)
  local at = placed(tmp)
  local socket = tmp .. "/solo.sock"
  unix_socket.skip_if_refused(tmp)
  local server = assert(Net.listen(Net.unix(socket), { timeout_ns = 1000000000 }))
  local result = ChildPolicy.under(at.probe, { isolate = { "file" }, grants = ChildPolicy.with(at.bare,
    { path = at.probe, letters = "r" }, { path = socket, letters = "u" }) }, at.home,
    { "connect", socket })
  assert(server:close())
  assert(result.code == 0 and result.said == "connected\n", result.said)
end

--- A root of files and its own /tmp alone shows no socket of the host's, so
--- the program makes one there with no `u` grant, at any ABI; a directory of
--- the host beside it takes that below ABI 9, and its own network namespace
--- (`loopback`) goes with it at any.
local function test_a_root_of_files_and_its_own_tmp_makes_unix_sockets_without_u(tmp: string)
  local at = placed(tmp)
  unix_socket.skip_if_refused(tmp)
  local args = { "loopback-unix", "/tmp/own.sock" }
  local alone = ChildPolicy.under(at.probe, { isolate = { "file" }, setup = { tmp = true },
    grants = ChildPolicy.with(at.bare, { loopback = "127.0.0.1" }) }, at.home, args)
  assert(alone.code == 0 and alone.said == "connected\n", alone.said)
  local isolated = ChildPolicy.under(at.probe, { isolate = { "file" }, setup = { tmp = true }, grants = at.bare }, at.home, args)
  assert(isolated ~= nil and isolated.said:find("not permitted", 1, true) ~= nil, "no network of its own: " .. -- checked: compare_disjoint
      tostring(isolated.said))
  local abi, _ = require("internal.cosmic.process").landlock_abi()
  local shown = ChildPolicy.under(at.probe, { isolate = { "file" }, setup = { tmp = true },
    grants = ChildPolicy.with(at.grants, { loopback = "127.0.0.1" }) }, at.work, args)
  assert(shown ~= nil, "started") -- checked: compare_disjoint
  if abi ~= nil and abi < 9 then
    assert(shown.said:find("not permitted", 1, true), "a directory shown, below ABI 9: " .. shown.said)
  else
    assert(shown.said == "connected\n", shown.said)
  end
end

--- The sandbox's own /tmp is no directory of the host's: a `u` grant stands
--- beside it at any ABI, and the program makes a socket of its own there.
local function test_a_u_grant_beside_the_sandboxs_own_tmp_is_met(tmp: string)
  local at = placed(tmp)
  local socket = tmp .. "/beside-tmp.sock"
  unix_socket.skip_if_refused(tmp)
  local server = assert(Net.listen(Net.unix(socket), { timeout_ns = 1000000000 }))
  local policy: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true }, grants = ChildPolicy.with(at.bare,
    { path = socket, letters = "u" }) }
  local granted = ChildPolicy.under(at.probe, policy, at.home, { "connect", socket })
  local own = ChildPolicy.under(at.probe, policy, at.home, { "loopback-unix", "/tmp/own.sock" })
  assert(server:close())
  assert(granted.code == 0 and granted.said == "connected\n", granted.said)
  assert(own.code == 0 and own.said == "connected\n", own.said)
end

--- Under `isolate` file /dev holds what is granted: the "system" profile's
--- devices work, and a device it does not grant is not there.
local function test_the_system_profiles_devices_are_in_the_root(tmp: string)
  local at = placed(tmp)
  local policy: Sandbox.Policy = { isolate = { "file" },
    grants = ChildPolicy.with(at.grants, { profile = "system" }) }
  local null = ChildPolicy.under(at.probe, policy, at.work, { "devices" })
  assert(null.code == 0 and null.said == "", null.said)
  local tty = ChildPolicy.under(at.probe, policy, at.work, { "present", "/dev/tty" })
  assert(tty.code == 1 and tty.said:find("not there", 1, true) ~= nil, tty.said)
end

--- A step of building the root that fails for a reason of its own says so,
--- rather than blaming user namespaces: a name placed beneath a link in a
--- directory bound from the host (core/sandbox_root.c's make_target) is ELOOP.
local function test_a_root_that_cannot_be_built_says_which_step_failed(tmp: string)
  local at = placed(tmp)
  assert(Fs.mkdirs(tmp .. "/linked"))
  assert(Fs.mkdirs(tmp .. "/under"))
  assert(Fs.symlink(".", tmp .. "/linked/l"))
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = ChildPolicy.with(at.bare,
    { path = "/x", letters = "r", from = tmp .. "/linked" },
    { path = "/x/l/y", letters = "r", from = tmp .. "/under" }) }
  local result, why = Child.run({ at.probe, "print", "hi" }, { timeout_ns = Child.FOREVER, policy = policy, cwd = at.home })
  assert(result == nil)
  if not why.message:find("Symbolic link loop", 1, true) then
    assert(ChildPolicy.unsandboxable(tostring(why)), why)
    Test.skip(tostring(why), ChildPolicy.need(tostring(why)))
    return
  end
  assert(why.message:find("root could not be built", 1, true) and why.message:find("step of making", 1, true), why)
  assert(not why.message:find("user namespace", 1, true), why)
  assert(not ChildPolicy.unsandboxable(tostring(why)), "the fixture takes it for the host's refusal, so a test would skip: " .. tostring(why))
end

local function test_a_directory_nothing_grants_cannot_be_started_in_under_isolate_file(tmp: string)
  local at = placed(tmp)
  local result, why = Child.run({ at.probe, "print", "hi" }, { timeout_ns = Child.FOREVER, cwd = tmp .. "/other",
    policy = { isolate = { "file" }, grants = at.grants } })
  assert(result == nil)
  if ChildPolicy.unsandboxable(tostring(why)) then
    Test.skip(tostring(why), ChildPolicy.need(tostring(why)))
    return
  end
  assert(why.message:find("must be at, beneath or above a grant", 1, true), why)
end

--- A program reached by a link (a virtual environment's interpreter) is
--- run by the link's name where the root shows the same file there, as a
--- script's `$0` says: a link in a granted directory, by a relative
--- target, beneath a grant whose name is a link, or a link that a
--- grant's name passes through on its way to the file. One the root has
--- not, in a directory no grant names, is run by its real path.
local function test_a_link_the_root_shows_is_run_by_its_name_under_isolate_file(tmp: string)
  searchable.open(tmp)
  assert(Fs.mkdirs(tmp .. "/real"))
  assert(Fs.mkdirs(tmp .. "/venv/bin"))
  assert(Fs.mkdirs(tmp .. "/lone"))
  local script = tmp .. "/real/run.sh"
  assert(Fs.write(script, "#!/bin/sh\necho \"$0\"\n"))
  assert(Fs.chmod(script, 0x1ed)) -- rwxr-xr-x
  local link = tmp .. "/venv/bin/python"
  assert(sys.symlink("../../real/run.sh", link))
  local lone = tmp .. "/lone/python"
  assert(sys.symlink(script, lone))
  local policy: Sandbox.Policy = { isolate = { "file" },
    grants = { { profile = "system" }, { path = tmp .. "/venv", letters = "r" }, { path = tmp .. "/real", letters = "r" } } }
  local named = ChildPolicy.under(link, policy, tmp .. "/real", {})
  assert(named.code == 0 and named.said == link .. "\n", named.said)
  -- A grant whose name is a link: the root makes that link to its real path.
  local alias = tmp .. "/alias"
  assert(sys.symlink(tmp .. "/venv", alias))
  local by_alias: Sandbox.Policy = { isolate = { "file" },
    grants = { { profile = "system" }, { path = alias, letters = "r" }, { path = tmp .. "/real", letters = "r" } } }
  local through = ChildPolicy.under(alias .. "/bin/python", by_alias, tmp .. "/real", {})
  assert(through.code == 0 and through.said == alias .. "/bin/python\n", through.said)
  -- A grant named through two links: the root makes each link on the
  -- way where the host has it (core/spawn.c's host_links), so real/python
  -- shows run.sh there, as it does on the host.
  assert(Fs.mkdirs(tmp .. "/w"))
  assert(sys.symlink(tmp .. "/real", tmp .. "/w/bin"))
  assert(sys.symlink("run.sh", tmp .. "/real/python"))
  local by_chain: Sandbox.Policy = { isolate = { "file" },
    grants = { { profile = "system" }, { path = tmp .. "/w/bin/python", letters = "r" } } }
  local on_the_way = ChildPolicy.under(tmp .. "/real/python", by_chain, tmp, {})
  assert(on_the_way.code == 0 and on_the_way.said == tmp .. "/real/python\n", on_the_way.said)
  -- With `tmp`, /tmp is the root's own but for what is granted beneath it,
  -- as `tmp` is where the tests' scratch is there.
  local own_tmp: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true },
    grants = { { profile = "system" }, { path = tmp .. "/real", letters = "r" } } }
  local beneath_tmp = ChildPolicy.under(tmp .. "/real/python", own_tmp, tmp .. "/real", {})
  assert(beneath_tmp.code == 0 and beneath_tmp.said == tmp .. "/real/python\n", beneath_tmp.said)
  -- What the root shows by a grant's `from` is not the host's there, and a
  -- link in a grant beneath it is run by its real path.
  assert(Fs.mkdirs(tmp .. "/shown/bin"))
  assert(Fs.mkdirs(tmp .. "/other/bin"))
  assert(sys.symlink("../../real/run.sh", tmp .. "/shown/bin/python"))
  local by_from: Sandbox.Policy = { isolate = { "file" }, grants = { { profile = "system" },
    { path = tmp .. "/shown", letters = "r", from = tmp .. "/other" }, { path = tmp .. "/shown/bin", letters = "r" },
    { path = tmp .. "/real", letters = "r" } } }
  local beneath_from = ChildPolicy.under(tmp .. "/shown/bin/python", by_from, tmp .. "/real", {})
  assert(beneath_from.code == 0 and beneath_from.said == assert(sys.realpath(script)) .. "\n", beneath_from.said)
  local real = ChildPolicy.under(lone, policy, tmp .. "/real", {})
  local real_path = assert(sys.realpath(script))
  assert(real.code == 0 and real.said == real_path .. "\n", real.said)
end

local function test_a_refused_namespace_fails_naming_the_remedy(tmp: string)
  -- Inside a child held by a policy without `nest`, the filter refuses the
  -- namespace a start of its own makes: the failure says what to allow.
  local at = placed(tmp)
  -- Where it writes the root it builds, which its start asks of TMPDIR.
  local scratch = tmp .. "/scratch"
  assert(Fs.mkdirs(scratch))
  searchable.share(scratch)
  local policy: Sandbox.Policy = { setup = { set_env = { TMPDIR = scratch } },
    grants = ChildPolicy.with(at.grants, { path = scratch, letters = "rwc" }, { calls = "fork" }) }
  local ran = ChildPolicy.under(at.probe, policy, at.work, { "start-isolated", at.probe })
  assert(ran.code == 0, ran.said)
  assert(ran.said:find("namespace was refused", 1, true) and
      ran.said:find("unprivileged user namespaces", 1, true), ran.said)
  assert(ran.said:find("kernel.unprivileged_userns_clone", 1, true) and
      ran.said:find("kernel.apparmor_restrict_unprivileged_userns", 1, true), ran.said)
  assert(String.starts_with(ran.said, "child: start: ") or ran.said:find("start: ", 1, true) ~= nil, ran.said)
end

--- This process's OOM score, or a sandbox's as its `cat` said it.
local function oom_score(text: string): integer
  return (assert(math.tointeger(tonumber((text:gsub("%s", "")))), text))
end

--- Where memory runs out the kernel prefers the sandbox to the process
--- that started it, whose own score a child started on its memory leaves.
local function test_a_sandbox_has_a_higher_oom_score_than_its_starter(tmp: string)
  local at = placed(tmp)
  local path = "/proc/self/oom_score_adj"
  local before = oom_score(assert(Fs.read(path)))
  if before >= 1000 then Test.skip("this process has the highest OOM score there is") end
  local ran = ChildPolicy.under(at.probe, { isolate = { "file" }, grants = at.grants }, at.work, { "cat", path })
  assert(oom_score(ran.said) == math.min(before + 200, 1000), tostring(before) .. ": " .. ran.said)
  assert(oom_score(assert(Fs.read(path))) == before, "this process's own score moved")
end
