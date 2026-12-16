--- The pieces of a policy start that need no sandbox: how a `nest` start
--- takes the database descriptor off the start, and how its root binds a
--- held file from that descriptor.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Hold = require("cosmic.child.hold")
local Proc = require("cosmic.proc")
local Rules = require("cosmic.sandbox")
local sys = require("cosmic.sys")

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
  -- A /proc whose one process runs core-running.
  assert(Fs.mkdirs(tmp .. "/proc/42"))
  assert(sys.symlink(dir .. "/core-running", tmp .. "/proc/42/exe"))
  local removed = Hold.retire_copies(dir, "core-kept", now, tmp .. "/proc")
  assert(table.concat(removed, " ") == ".staged-12345 .staged-12345.writing.12345.1 core-old",
    table.concat(removed, " "))
  local left = table.concat(assert(Fs.list(dir)), " ")
  assert(left == ".lock core-dir core-kept core-link core-recent core-running", left)
end
