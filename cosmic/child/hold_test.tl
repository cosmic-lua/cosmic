--- The pieces of a policy start that need no sandbox: how a `nest` start
--- takes the database descriptor off the start, and how its root binds a
--- held file from that descriptor.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Hold = require("cosmic.child.hold")
local Proc = require("cosmic.proc")
local Rules = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local proc_fixture = require("internal.build.proc_fixture")

--- A `nest` start hands no database descriptor and names none: the start
--- without it holds no fd 253 and no COSMIC_PORTABLE_DATABASE_FD, keeps
--- every other descriptor and variable, and gives back the one it took,
--- which its root binds the database from.
local function test_a_nest_start_takes_the_database_descriptor_off_the_start()
  local found: Proc.Relaunch = { argv = { "/core", "--database", "/db" },
    env = { COSMIC_PORTABLE_DATABASE_FD = "253", OTHER = "kept" }, fds = { [253] = 9, [254] = 10 } }
  local stripped, handed = Hold.without_database_fd(found)
  assert(handed == 9, tostring(handed))
  assert(stripped.fds[253] == nil and stripped.fds[254] == 10)
  assert(stripped.env["COSMIC_PORTABLE_DATABASE_FD"] == nil and stripped.env["OTHER"] == "kept")
  assert(found.fds[253] == 9, "the start given is left as it was")
  local none, none_handed = Hold.without_database_fd({ argv = { "/core", "--database", "/db" }, env = {}, fds = {} })
  assert(none_handed == nil and next(none.fds) == nil)
end

--- A grant of a file this process holds open, at its own name, is bound
--- from the descriptor; a grant with `from`, or of another file, by path.
local function test_a_root_binds_a_held_file_from_its_descriptor(tmp: string)
  local merged: Rules.Policy = { grants = {
    { path = tmp .. "/db", letters = "r" },
    { path = tmp .. "/other", letters = "r" },
    { path = tmp .. "/shown", from = tmp .. "/db", letters = "r" },
  } }
  local root = assert(Hold.root_of(merged, tmp, {}, true, false, { [tmp .. "/db"] = 7 }))
  local by: mut {string:integer} = {}
  for _, bind in ipairs(assert(root.binds)) do
    if bind.fd ~= nil then by[bind.at or bind.path] = bind.fd end
  end
  assert(by[tmp .. "/db"] == 7)
  assert(by[tmp .. "/other"] == nil and by[tmp .. "/shown"] == nil)
end

--- Root's shared copies of the core ([`Hold.retire_copies`]): one no start dated for thirty days goes, and a staged
--- copy a dead start left, by either name; the copy this start runs, a recent one, one a process runs, a directory, a
--- link, and what is no copy stay. The dating in `shared_core` needs root and /run: a run as root unsandboxed
--- (cosmic/child_policy_cosmic_test.tl) goes through it.
local function test_root_shared_copies_no_start_dated_for_thirty_days_are_removed(tmp: string)
  local now = Clock.now_ns() // Clock.seconds(1)
  local day = 24 * 3600
  local dir = tmp .. "/cores"
  assert(Fs.mkdirs(dir))
  local function copy(name: string, days_ago: integer)
    assert(Fs.write(dir .. "/" .. name, "core"))
    assert(sys.utimensat(dir .. "/" .. name, nil, nil, now - days_ago * day, 0))
  end
  copy("core-old", 40)
  copy("core-kept", 40)
  copy("core-recent", 2)
  copy("core-running", 40)
  copy(".staged-12345", 0)
  copy(".staged-12345.writing.12345.1", 0)
  copy(".lock", 90)
  assert(Fs.mkdirs(dir .. "/core-dir"))
  assert(sys.symlink(dir .. "/core-old", dir .. "/core-link"))
  local removed = Hold.retire_copies(dir, "core-kept", now, proc_fixture.processes(tmp, dir .. "/core-running"))
  assert(table.concat(removed, " ") == ".staged-12345 .staged-12345.writing.12345.1 core-old",
    table.concat(removed, " "))
  local left = table.concat(assert(Fs.list(dir)), " ")
  assert(left == ".lock core-dir core-kept core-link core-recent core-running", left)
  -- Where no process can be seen, an old copy stays: what runs it cannot be told.
  assert(Fs.mkdirs(tmp .. "/empty"))
  assert(#Hold.retire_copies(dir, "core-kept", now, tmp .. "/empty") == 0)
  -- This process's own program counts as one run.
  local own = tostring(sys.getpid())
  assert(Fs.mkdirs(tmp .. "/own/" .. own))
  assert(sys.symlink(dir .. "/core-running", tmp .. "/own/" .. own .. "/exe"))
  assert(sys.symlink(own, tmp .. "/own/self"))
  assert(#Hold.retire_copies(dir, "core-kept", now, tmp .. "/own") == 0)
end

--- A grant of `x` on this process's own core is what a copy of the core stands for; the core itself is no copy, so
--- no grant is said to give it by the file it copies.
local function test_the_core_itself_is_no_copy_a_grant_gives()
  local started = assert(Proc.relaunch())
  local own = assert(started.argv[1])
  local grants: {Rules.Path} = { { path = own, letters = "rx" } }
  assert(Hold.copies_granted_core("/another/copy", grants, nil), "a copy of a granted core")
  assert(not Hold.copies_granted_core(own, grants, nil), "the core itself")
end

--- The bind of a cap that leaves no `x` runs nothing, beneath a grant that gives `x`; one that leaves `x` runs.
local function test_a_caps_bind_runs_only_what_the_cap_leaves(tmp: string)
  assert(Fs.mkdirs(tmp .. "/shut"))
  assert(Fs.mkdirs(tmp .. "/open"))
  local merged: Rules.Policy = { grants = {
    { path = tmp, letters = "rwx" },
    { at_most = tmp .. "/shut", letters = "r" },
    { at_most = tmp .. "/open", letters = "rx" },
  } }
  local root = assert(Hold.root_of(merged, tmp, {}, true, false, {}))
  local noexec: mut {string: boolean} = {}
  for _, bind in ipairs(assert(root.binds)) do
    noexec[bind.at or bind.path] = bind.noexec == true
  end
  assert(noexec[tmp .. "/shut"] == true, "a cap with no x is bound to run")
  assert(noexec[tmp .. "/open"] == false, "a cap with x is not bound to run")
end

--- A host program, which has no core to start past its own start, relaunches as nothing, and says no reason; a user
--- other than this process's is handed no copy of a program that is not a cached core.
local function test_a_program_with_no_cached_core_is_not_relaunched_past_its_start()
  local host, host_why = Hold.relaunch_from({ argv = { "/usr/bin/cosmic" }, env = {}, fds = {} }, nil)
  assert(host == nil and host_why == "", host_why)
  local core, core_why = Hold.relaunch_from({ argv = { "/x/other", "--database", "/db" }, env = {}, fds = {} },
    { uid = 65534, gid = 65534 })
  assert(core == nil and core_why == "/x/other is not a cached core of this program", core_why)
end

--- A look at a descriptor that raises for another reason than that the runtime retains it is raised on, not told as
--- one the runtime retains.
local function test_a_descriptor_that_cannot_be_one_is_raised()
  local ok, why = pcall(Hold.refused_descriptor, { [0] = 1 << 40 }, true)
  assert(not ok and tostring(why):find("retain", 1, true) == nil, tostring(why))
end

--- What stands at the name of `tmp`'s directory by the time it is removed stays, and the directory goes, though it was
--- renamed.
local function test_a_root_caller_s_tmp_is_removed_and_not_what_is_at_its_name(tmp: string)
  if sys.geteuid() ~= 0 then
    Test.skip("only a root caller's program runs as another user", "root")
  end
  local real = assert(Fs.absolute(tmp))
  assert(sys.setenv("TMPDIR", real))
  local held: Hold.Held = { path = "/", env = {}, tmp = "", wants_tmp = true, keeps_tmpdir = false, nests = false,
    sandbox = { grants = {} }, user = { uid = 1234, gid = 1234 } }
  assert(Hold.make_tmp(held) == "")
  assert(Fs.write(held.tmp .. "/own", "gone"))
  local outer = Fs.dirname(held.tmp)
  assert(sys.rename(outer, real .. "/moved"))
  assert(Fs.mkdirs(outer .. "/tmp"))
  assert(Fs.write(outer .. "/tmp/file", "kept"))
  assert(Hold.remove_tmp(held.tmp, held.tmp_above))
  assert(Fs.read(outer .. "/tmp/file") == "kept")
  assert(not assert(Fs.status(real .. "/moved")).exists)
end
