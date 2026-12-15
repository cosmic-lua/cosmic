--- What a sandboxed worker reads of a stat of a file of its tree: the
--- same times and inode in every checkout ([`sys.hold_tree_times`], which
--- [`internal.build.test_worker`] puts up before the module loads), so a test that
--- leans on them stands on no verdict another checkout's times gave.
--- Files elsewhere, its own directory's among them, read as they are.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

Test.policy{ grants = { { path = "internal/build/test_hold_probe_test.tl", letters = "r" } } }

--- The time every file of a held tree reads (core/syscalls_fs.c's COSMIC_TREE_TIME).
local TREE_TIME <const> = 315532800

--- This module's own source and another of the tree, as the worker names them from the tree's root.
local own <const> = "internal/build/test_tree_times_test.tl"
local other <const> = "internal/build/test_hold_probe_test.tl"

--- Whether the worker holds its tree ([`internal.build.test_worker`] does where it is sandboxed).
local function held(): boolean
  return sys.held_tree() ~= nil
end

local function fixed(stat: sys.Stat, name: string)
  local times = { stat.mtime, stat.atime, stat.ctime, stat.mtime_ns, stat.atime_ns, stat.ctime_ns }
  local want = { TREE_TIME, TREE_TIME, TREE_TIME, 0, 0, 0 }
  for i, value in ipairs(times) do
    assert(value == want[i], name .. ": time " .. tostring(i) .. " is " .. tostring(value))
  end
end

local function test_a_file_of_the_tree_reads_fixed_times_and_inode(tmp: string)
  if not held() then Test.skip("its worker is not sandboxed, so nothing holds its tree") end
  local by_path = assert(sys.stat(own))
  local by_link = assert(sys.lstat(own))
  local fd = assert(sys.open(own, sys.O_RDONLY))
  local by_descriptor = assert(sys.fstat(fd))
  local _, _ = sys.close(fd)
  local dir = assert(sys.open_dir("internal/build"))
  local by_name = assert(sys.fstatat(dir, "test_tree_times_test.tl"))
  local _, _ = sys.close(dir)
  for name, stat in pairs({ stat = by_path, lstat = by_link, fstat = by_descriptor, fstatat = by_name }) do
    fixed(stat, name)
    assert(stat.ino == by_path.ino, name .. ": another inode")
  end
  -- Another file has an inode of its own, and the tree's root is held too.
  local another = assert(sys.stat(other))
  fixed(another, other)
  assert(another.ino ~= by_path.ino)
  fixed(assert(sys.stat(".")), ".")
  fixed(assert(sys.lstat("internal/build/")), "internal/build/")
  -- What the test makes is its own, read as it is.
  assert(Fs.write(tmp .. "/made", "x"))
  local made = assert(sys.stat(tmp .. "/made"))
  assert(made.mtime ~= TREE_TIME, "a file of its own directory is held")
end

local function test_the_hold_stays_where_it_was_put()
  if not held() then Test.skip("its worker is not sandboxed, so nothing holds its tree") end
  local cwd = assert(sys.getcwd())
  local same, same_why = sys.hold_tree_times(cwd)
  assert(same, cwd .. ": " .. tostring(same_why))
  local again, why, errno = sys.hold_tree_times("/")
  assert(not again and errno == sys.EEXIST, tostring(why) .. " " .. tostring(errno))
end
