--- Worked examples for [`cosmic.volume`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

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

--- Files that are gone with the program, at a path that the disk does not have.
function Example.memory()
  local scratch <close> = assert(Volume.memory())
  assert(scratch:mount("/scratch"))
  assert(Fs.write("/scratch/draft", "not kept"))
  assert(table.concat(assert(Fs.list("/scratch")), " ") == "draft")
end

return Example
