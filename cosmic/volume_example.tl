--- Worked examples for [`cosmic.volume`], shown by `cosmic docs` under the symbol each demonstrates and run by
--- `cosmic test` like any other test. See the `examples` table in doc/design.md.

local Fs = require("cosmic.fs")
local Volume = require("cosmic.volume")

local record Example
end

--- A volume mounted at a directory: [`cosmic.fs`] writes and reads its files, and they are there when it is opened again.
function Example.open()
  local dir = assert(Fs.mkdtemp("volume-"))
  do
    local home <close> = assert(Volume.open(dir .. "/home.db"))
    assert(home:mount(dir .. "/home"))
    assert(Fs.mkdirs(dir .. "/home/notes"))
    assert(Fs.write(dir .. "/home/notes/today.txt", "hello"))
  end
  local home <close> = assert(Volume.open(dir .. "/home.db"))
  assert(home:mount(dir .. "/home"))
  assert(Fs.read(dir .. "/home/notes/today.txt") == "hello")
  assert(home:close())
  assert(Fs.remove_tree(dir))
end

--- In-memory files at a path not on disk, discarded when the program exits.
function Example.memory()
  local scratch <close> = assert(Volume.memory())
  assert(scratch:mount("/scratch"))
  assert(Fs.write("/scratch/draft", "not kept"))
  assert(table.concat(assert(Fs.list("/scratch")), " ") == "draft")
end

--- Many files written with few transactions.
function Example.write_files()
  local home <close> = assert(Volume.memory())
  assert(home:mount("/home"))
  assert(Volume.write_files("/home", { ["notes/today.txt"] = "hello", ["plan.txt"] = "" }))
  assert(Fs.read("/home/notes/today.txt") == "hello")
end

--- Taking a snapshot before a change, listing the changes, and restoring the snapshot.
function Example.snapshot()
  local home <close> = assert(Volume.memory())
  assert(home:mount("/home"))
  assert(Fs.write("/home/plan.txt", "first"))
  local before = assert(home:snapshot("before the edit"))
  assert(Fs.write("/home/plan.txt", "second"))
  assert(Fs.write("/home/new.txt", ""))
  local changes = assert(home:changes(before.id))
  assert(changes[1]!.what == "added" and changes[1]!.path == "/new.txt")
  assert(changes[2]!.what == "changed" and changes[2]!.path == "/plan.txt")
  local undone = assert(home:restore(before.id))
  assert(Fs.read("/home/plan.txt") == "first")
  -- Restoring is itself a change that can be undone.
  assert(home:restore(undone.id))
  assert(Fs.read("/home/plan.txt") == "second")
end

return Example
