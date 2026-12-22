local Fs = require("cosmic.fs")
local HeldTree = require("internal.cosmic.held_tree")
local sys = require("cosmic.sys")

--- The descriptors 40 opens take, as text: another list after a tree is closed is a descriptor it left open.
local function free(dir: string): string
  local fds: mut {integer} = {}
  for i = 1, 40 do
    fds[i] = assert(sys.open(dir, sys.O_RDONLY))
  end
  for _, fd in ipairs(fds) do
    assert(sys.close(fd))
  end
  return table.concat(fds, " ")
end

local function write(tree: HeldTree.Tree, path: string)
  local dir, leaf = tree:parent(path)
  assert(dir ~= nil, tostring(leaf))
  assert(dir:write(leaf, path))
end

--- Paths in any order are written where they name, and a second path in a directory uses the one held.
local function test_paths_are_reached_from_the_top(tmp: string)
  assert(Fs.mkdirs(tmp .. "/t/a/b/c"))
  assert(Fs.mkdirs(tmp .. "/t/a/d"))
  assert(Fs.symlink("t", tmp .. "/link"))
  local tree <close> = assert(HeldTree.open(tmp .. "/link"))
  for _, path in ipairs({ "x", "a/x", "a/b/c/x", "a/b/c/y", "a/d/x", "a/b/x", "y", "a/b/c/z" }) do
    write(tree, path)
    assert(Fs.read(tmp .. "/t/" .. path) == path, path)
  end
  local first = assert(tree:parent("a/b/c/x")).fd
  assert(assert(tree:parent("a/b/c/y")).fd == first)
end

--- A directory held from an earlier path and then moved away is not written in: not where nothing is at its name, not
--- where a link to it is, and where another directory is, that one is. One above it counts the same.
local function test_a_directory_moved_away_is_not_followed(tmp: string)
  for i, moved in ipairs({ "a/b", "a" }) do
    local root = tmp .. "/" .. tostring(i)
    assert(Fs.mkdirs(root .. "/t/a/b"))
    local tree <close> = assert(HeldTree.open(root .. "/t"))
    write(tree, "a/b/before")
    local out = root .. "/out"
    assert(Fs.rename(root .. "/t/" .. moved, out))
    local none, why = tree:parent("a/b/x")
    assert(none == nil and why.errno == sys.ENOENT, tostring(why))
    assert(Fs.symlink(out, root .. "/t/" .. moved))
    local linked, link_why = tree:parent("a/b/x")
    assert(linked == nil and (link_why.errno == sys.ELOOP or link_why.errno == sys.ENOTDIR), tostring(link_why))
    assert(Fs.remove(root .. "/t/" .. moved))
    assert(Fs.mkdirs(root .. "/t/a/b"))
    write(tree, "a/b/x")
    assert(Fs.read(root .. "/t/a/b/x") == "a/b/x")
  end
end

--- A tree deeper than the directories it holds is reached all the same, there and back.
local function test_a_deep_tree_is_reached(tmp: string)
  local deep = string.rep("d/", 40)
  assert(Fs.mkdirs(tmp .. "/t/" .. deep .. "e"))
  local tree <close> = assert(HeldTree.open(tmp .. "/t"))
  for _, path in ipairs({ deep .. "e/x", deep .. "e/y", deep .. "x", "d/d/x", deep .. "e/z", string.rep("d/", 32) .. "x" }) do
    write(tree, path)
    assert(Fs.read(tmp .. "/t/" .. path) == path, path)
  end
end

--- Every descriptor is closed with the tree, those a move to another directory leaves behind included.
local function test_a_closed_tree_leaves_nothing_open(tmp: string)
  assert(Fs.mkdirs(tmp .. "/t/a/b/c"))
  assert(Fs.mkdirs(tmp .. "/t/" .. string.rep("d/", 40)))
  local before = free(tmp)
  do
    local tree <close> = assert(HeldTree.open(tmp .. "/t"))
    for _, path in ipairs({ "a/b/c/x", "a/x", "a/b/x", string.rep("d/", 40) .. "x", "a/b/c/x" }) do
      assert(tree:parent(path))
    end
    assert(tree:parent("a/missing/x") == nil)
    assert(tree:parent("a/b/c/x"))
  end
  assert(free(tmp) == before)
end
