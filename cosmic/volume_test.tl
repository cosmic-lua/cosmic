--- [`cosmic.volume`]: files, directories and links of a mounted volume through cosmic.fs and cosmic.sys.

local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")

--- A volume in memory at `directory`.
local function mounted(directory: string): Volume.Open
  local volume = assert(Volume.memory())
  assert(volume:mount(directory))
  return volume
end

--- The errno of a call of cosmic.sys that failed.
local function errno_of(_: any, _: string?, errno: integer?): integer
  return errno or 0
end

local function names(directory: string): string
  return table.concat(assert(Fs.list(directory)), " ")
end

local function test_files_are_written_read_and_listed(tmp: string)
  local home = tmp .. "/home"
  local volume <close> = mounted(home)
  assert(Fs.mkdirs(home .. "/a/b"))
  assert(Fs.write(home .. "/a/b/one.txt", "first"))
  assert(Fs.append(home .. "/a/b/one.txt", " second"))
  Test.eq(assert(Fs.read(home .. "/a/b/one.txt")), "first second")
  Test.eq(names(home .. "/a"), "b")
  Test.eq(names(tmp), "home")
  local st = assert(Fs.stat(home .. "/a/b/one.txt"))
  Test.eq(st.size, 12)
  Test.eq(st.kind, "file")
  Test.eq(st.mode & 0x1ff, 0x1a4)
  assert(Fs.is_dir(home))
  assert(Fs.rename(home .. "/a", home .. "/c"))
  Test.eq(assert(Fs.read(home .. "/c/b/one.txt")), "first second")
  Test.eq(errno_of(sys.stat(home .. "/a/b")), sys.ENOENT)
  assert(Fs.remove_tree(home .. "/c"))
  Test.eq(names(home), "")
  assert(volume:unmount(home))
  Test.eq(names(tmp), "")
end

local function test_bytes_in_many_pieces_are_as_on_a_disk(tmp: string)
  local volume <close> = mounted(tmp .. "/v")
  -- The same calls on a file of the volume and on one of the system leave the same bytes.
  local inside = assert(sys.open(tmp .. "/v/f", sys.O_RDWR | sys.O_CREAT))
  local outside = assert(sys.open(tmp .. "/f", sys.O_RDWR | sys.O_CREAT))
  local steps: {{integer}} = {
    { 0, 10 }, { 16380, 8 }, { 100000, 1 }, { 5, 40000 }, { 16384, 16384 }, { 99999, 40000 }, { 139998, 3 }, { 300000, 16384 },
  }
  for index, step in ipairs(steps) do
    local data = String.char(64 + index):rep(step[2]!)
    for _, fd in ipairs({ inside, outside }) do
      assert(sys.lseek(fd, step[1]!, sys.SEEK_SET))
      Test.eq(sys.write(fd, data), #data)
    end
  end
  for _, size in ipairs({ 250000, 32768, 32770, 100, 60000 }) do
    for _, fd in ipairs({ inside, outside }) do
      assert(sys.ftruncate(fd, size))
      Test.eq(assert(sys.fstat(fd)).size, size)
    end
    for _, at in ipairs({ 0, 1, 99, 16383, 16384, 32769, 59999, 70000 }) do
      for _, count in ipairs({ 1, 16384, 20000, 400000 }) do
        assert(sys.pread(inside, count, at) == sys.pread(outside, count, at), "the bytes differ at " .. tostring(at))
      end
    end
    assert(Fs.read(tmp .. "/v/f") == Fs.read(tmp .. "/f"))
  end
  Test.eq(Hash.file("sha256", tmp .. "/v/f"), Hash.file("sha256", tmp .. "/f"))
  assert(sys.close(inside))
  assert(sys.close(outside))
end
