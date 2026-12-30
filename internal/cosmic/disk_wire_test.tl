--- The messages of a disk: their frames, errnos and nodes.

local MountedFiles = require("internal.cosmic.mounted_files")
local Packed = require("internal.cosmic.packed")
local disk_wire = require("internal.cosmic.disk_wire")
local sys = require("cosmic.sys")

local function test_a_frame_holds_any_bytes_after_its_length()
  local fields = { "7", "write", "3", "", "a\0b:c" .. ("x"):rep(300) }
  local framed = disk_wire.frame(fields)
  assert(disk_wire.size(framed:sub(1, 8)) == #framed - 8)
  local got = Packed.unpack(framed:sub(9))
  assert(#got == #fields)
  for i, field in ipairs(fields) do
    assert(got[i] == field, tostring(i))
  end
end

local function test_a_message_larger_than_the_maximum_is_refused()
  assert(disk_wire.size(string.pack("<I8", disk_wire.MOST)) == disk_wire.MOST)
  assert(disk_wire.size(string.pack("<I8", disk_wire.MOST + 1)) == nil)
  assert(disk_wire.size(("\xff"):rep(8)) == nil)
end

--- An errno goes by its name, as its number differs between systems; one that has no name goes by its number.
local function test_an_errno_goes_by_its_name()
  for _, errno in ipairs({ sys.ENOENT, sys.EEXIST, sys.EACCES, sys.ENOSYS, sys.EXDEV, sys.ETIMEDOUT }) do
    local name = disk_wire.errno_name(errno)
    assert(name:match("^E[A-Z0-9]+$") ~= nil, name)
    assert(disk_wire.errno_of(name) == errno, name)
  end
  assert(disk_wire.errno_name(sys.ENOENT) == "ENOENT")
  assert(disk_wire.errno_of("12345") == 12345)
  assert(disk_wire.errno_of("ENOTANERRNO") == 5)
  assert(disk_wire.errno_of(nil) == 5)
end

local function test_a_node_comes_back_whole()
  local nodes: {MountedFiles.Node} = {
    { id = 9, path = "/a b/c", kind = "link", mode = 0x1ff, size = 12, modified = 3, changed = 4, target = "../x", live = false },
    { id = -2, path = nil, kind = "fifo", mode = 0, size = 0, modified = 0, changed = 0, target = "", live = true },
  }
  for _, node in ipairs(nodes) do
    local fields: mut {string} = { "1", "ok" }
    disk_wire.put_node(fields, node)
    local back = disk_wire.node(fields, 3)
    assert(back.id == node.id and back.path == node.path and back.kind == node.kind and back.mode == node.mode)
    assert(back.size == node.size and back.modified == node.modified and back.changed == node.changed)
    assert(back.target == node.target and back.live == (node.live == true))
  end
end

local function test_letters_say_how_a_file_is_opened()
  local how: MountedFiles.Opening = { reads = true, writes = false, appends = true, empties = false, waits = true }
  local letters = disk_wire.opening(how)
  assert(letters == "rab", letters)
  local back = disk_wire.how(letters)
  assert(back.reads and not back.writes and back.appends and not back.empties and back.waits)
end
