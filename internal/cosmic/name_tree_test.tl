--- The files that [`./internal/cosmic/name_tree.tl`] gives, asked with no connection between.

local FileTree = require("internal.cosmic.file_tree")
local Fs = require("cosmic.fs")
local name_tree = require("internal.cosmic.name_tree")
local sys = require("cosmic.sys")

local function test_a_read_after_the_close_reads_no_other_file(tmp: string)
  assert(Fs.write(tmp .. "/a", "a"))
  assert(Fs.write(tmp .. "/b", "b"))
  local tree = name_tree.new()
  local reads: FileTree.How = { reads = true, writes = false, appends = false, empties = false }
  local a = assert(tree:open(tmp .. "/a", reads))
  assert(a:close(true))
  -- This one gets the number of the other.
  local b = assert(tree:open(tmp .. "/b", reads))
  local data, _, errno = a:read(0, 10)
  assert(data == nil and errno == sys.EBADF, tostring(data))
  assert(b:read(0, 10) == "b")
  assert(b:close(true))
end

local function test_a_stored_file_takes_the_place_of_no_link_and_no_pipe(tmp: string)
  local tree = name_tree.new()
  assert(tree:store(tmp .. "/f", 0x180, "text", true))
  assert(Fs.read(tmp .. "/f") == "text")
  assert(sys.symlink("f", tmp .. "/link"))
  assert(sys.mkfifo(tmp .. "/pipe", 0x180))
  local through, _, errno = tree:store(tmp .. "/link", 0x180, "new", false)
  assert(not through and errno == sys.ELOOP)
  local over, _, _ = tree:store(tmp .. "/pipe", 0x180, "new", false)
  assert(not over and assert(sys.lstat(tmp .. "/pipe")).kind == "fifo")
end
