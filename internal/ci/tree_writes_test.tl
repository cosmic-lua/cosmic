local Fs = require("cosmic.fs")
local TreeWrites = require("internal.ci.tree_writes")

--- A tree of a file, a directory and a `.git`, under `tmp`.
local function tree(tmp: string): string
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/cosmic/agent"))
  assert(Fs.write(root .. "/cosmic/agent/policy.tl", "return 1\n"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  return root
end

--- An untouched tree is no change, whatever git does in its `.git`.
local function test_an_untouched_tree_is_no_change(tmp: string)
  local root = tree(tmp)
  local before = assert(TreeWrites.snapshot(root))
  assert(Fs.write(root .. "/.git/index", "x"))
  local after = assert(TreeWrites.snapshot(root))
  local changed = TreeWrites.changed(before, after)
  assert(#changed == 0, table.concat(changed, "; "))
end

--- An empty directory a test leaves (#4906's `.git` under a module's directory), a file it adds, one it rewrites and
--- one it removes are each named, sorted by path.
local function test_each_write_is_named(tmp: string)
  local root = tree(tmp)
  assert(Fs.write(root .. "/gone.txt", "x"))
  local before = assert(TreeWrites.snapshot(root))
  assert(Fs.mkdirs(root .. "/cosmic/agent/.git"))
  assert(Fs.write(root .. "/cosmic/agent/policy.tl", "return 22\n"))
  assert(Fs.remove(root .. "/gone.txt"))
  assert(Fs.write(root .. "/new.txt", "x"))
  local changed = TreeWrites.changed(before, (assert(TreeWrites.snapshot(root))))
  assert(table.concat(changed, "|") == "added cosmic/agent/.git|changed cosmic/agent/policy.tl|removed gone.txt|" ..
      "added new.txt", table.concat(changed, "|"))
end

--- The build directory, where it is under the tree, is no part of it: the suite writes its database there.
local function test_the_build_directory_under_the_tree_is_left_out(tmp: string)
  local root = tree(tmp)
  assert(Fs.mkdirs(root .. "/o/bin"))
  local before = assert(TreeWrites.snapshot(root, root .. "/o"))
  assert(Fs.write(root .. "/o/bin/cosmic.ran", "test\n"))
  local changed = TreeWrites.changed(before, (assert(TreeWrites.snapshot(root, root .. "/o"))))
  assert(#changed == 0, table.concat(changed, "; "))
end
