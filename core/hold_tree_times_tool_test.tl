--- [`sys.hold_tree_times`] in a process of its own, which it holds for
--- good: a file beneath the held directory reads fixed times and an
--- inode of its place, by every stat call; one beside it reads as it is;
--- a file reached at two places reads as one, and one removed since it was
--- opened as it is; and the hold refuses a file, a relative path and a second directory.
--- Run on every host, sandboxed or not; internal/build/test_tree_times_test.tl
--- checks the hold a sandboxed worker puts up on its tree.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- What the child runs: it holds `tree`, stats files in and beside it,
--- and prints a line of what it saw.
local chunk <const> = [[
local sys = require("cosmic.sys")
local tree, beside = assert(arg[1]), assert(arg[2])
local unheld = sys.held_tree()
local _, _, relative = sys.hold_tree_times("relative")
local _, _, file = sys.hold_tree_times(tree .. "/a")
assert(sys.hold_tree_times(tree))
assert(sys.hold_tree_times(tree))
local _, _, other = sys.hold_tree_times(beside)
local a, b = assert(sys.stat(tree .. "/a")), assert(sys.lstat(tree .. "/b"))
local fd = assert(sys.open(tree .. "/a", sys.O_RDONLY))
local by_fd = assert(sys.fstat(fd))
local dir = assert(sys.open_dir(tree))
local by_name = assert(sys.fstatat(dir, "b"))
local out = assert(sys.stat(beside .. "/c"))
-- A hard link of a, read second, is the file a was read as.
local hard = assert(sys.stat(tree .. "/hard"))
-- A link of the tree to a file beside it: lstat holds the link, stat reads the file.
local link_held, through = assert(sys.lstat(tree .. "/out")), assert(sys.stat(tree .. "/out"))
-- A link beside the tree to a file of it reads the tree's file.
local into = assert(sys.stat(beside .. "/in"))
-- Two spellings of one place, one inode.
local spelled = assert(sys.stat(tree .. "/../tree/b"))
-- A file removed since it was opened has no place (on Linux, where /proc names it removed).
local gone_fd = assert(sys.open(tree .. "/gone", sys.O_RDONLY))
assert(sys.unlink(tree .. "/gone"))
local gone = assert(sys.fstat(gone_fd))
print(table.concat({ tostring(unheld == nil), tostring(sys.held_tree() == sys.realpath(tree)),
  tostring(relative == sys.EINVAL), tostring(file == sys.ENOTDIR),
  tostring(other == sys.EEXIST), tostring(a.mtime), tostring(a.ctime_ns), tostring(b.atime),
  tostring(by_fd.ino == a.ino), tostring(by_name.ino == b.ino), tostring(a.ino ~= b.ino),
  tostring(out.mtime == 1234567890), tostring(hard.ino == a.ino and hard.mtime == a.mtime),
  tostring(link_held.mtime == a.mtime), tostring(through.mtime == 1234567890),
  tostring(into.ino == a.ino), tostring(spelled.ino == b.ino), tostring(gone.mtime ~= a.mtime or assert(sys.uname()).sysname ~= "Linux") }, " "))
]]

local function test_a_held_tree_reads_fixed_times_and_inodes(tmp: string)
  local base = assert(Fs.absolute(tmp))
  local tree, beside = base .. "/tree", base .. "/beside"
  assert(Fs.mkdirs(tree))
  assert(Fs.mkdirs(beside))
  for _, path in ipairs({ tree .. "/a", tree .. "/b", tree .. "/gone", beside .. "/c" }) do
    assert(Fs.write(path, "x"))
  end
  local sys = require("cosmic.sys")
  assert(sys.utimensat(beside .. "/c", 1234567890, 0, 1234567890, 0))
  assert(sys.utimensat(tree .. "/gone", 1234567890, 0, 1234567890, 0))
  assert(sys.link(tree .. "/a", tree .. "/hard"))
  assert(sys.symlink(beside .. "/c", tree .. "/out"))
  assert(sys.symlink(tree .. "/a", beside .. "/in"))
  local started = Test.cosmic({ "-e", chunk, tree, beside }, { stdout = "capture", stderr = "stdout",
    timeout_ns = Clock.seconds(60) })
  local ran = assert(Child.run(started.argv, started.options))
  local said = tostring(ran.stdout)
  assert(ran.code == 0, said)
  assert(said == "true true true true true 315532800 0 315532800 true true true true true true true true true true\n",
    said)
end
