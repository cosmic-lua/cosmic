--- The messages of 9P2000.L: their frames, walks, entries and errnos.

local ninep = require("internal.cosmic.ninep")
local sys = require("cosmic.sys")

local function test_a_message_comes_back_the_same()
  local frame = ninep.encode(ninep.Tattach, 7, { 3, ninep.NOFID, "me", "/1", 420 })
  assert(string.unpack("<I4", frame) == #frame)
  local message = assert(ninep.decode(frame))
  assert(message.type == ninep.Tattach and message.tag == 7)
  assert(message:int(1) == 3 and message:int(2) == ninep.NOFID and message:str(3) == "me")
  assert(message:str(4) == "/1" and message:int(5) == 420)
  -- A field of another type reads as its zero.
  assert(message:str(1) == "" and message:int(3) == 0)
  local data = "a\0b" .. ("x"):rep(70000)
  local read = assert(ninep.decode(ninep.encode(ninep.Rread, 1, { data })))
  assert(read:str(1) == data)
end

local function test_a_walk_holds_its_names_and_its_answer_its_qids()
  local walk = assert(ninep.decode(ninep.walk(2, 0, 5, { "a", "b c", "" })))
  assert(walk.type == ninep.Twalk and walk:int(1) == 0 and walk:int(2) == 5)
  assert(#walk.names == 3 and walk.names[2] == "b c" and walk.names[3] == "")
  local walked = assert(ninep.decode(ninep.walked(2, { { type = ninep.QTDIR, version = 0, path = 9 }, { type = 0, version = 4, path = 1 << 40 } })))
  assert(walked.type == ninep.Rwalk and #walked.qids == 2)
  assert(walked.qids[1].type == ninep.QTDIR and walked.qids[2].version == 4 and walked.qids[2].path == (1 << 40))
  local names: mut {string} = {}
  for i = 1, 17 do
    names[i] = tostring(i)
  end
  assert(ninep.decode(ninep.walk(2, 0, 5, names)) == nil, "a walk of more than 16 names")
end

local function test_what_is_not_a_whole_message_is_refused()
  local frame = ninep.encode(ninep.Tclunk, 1, { 4 })
  assert(ninep.decode(frame:sub(1, -2)) == nil, "a cut message")
  assert(ninep.decode(frame .. "x") == nil, "a message with more than its size")
  assert(ninep.decode(string.pack("<I4", #frame + 1) .. frame:sub(5) .. "x") == nil, "a field too many")
  assert(ninep.decode(string.pack("<I4BI2", 7, 250, 1))!.type == 250, "a type that is not known can still be refused")
  assert(ninep.decode("") == nil)
  -- Linux's Tfsync has the flag `datasync`; an older one has not.
  assert(ninep.decode(ninep.encode(ninep.Tfsync, 1, { 4 })) ~= nil)
  local datasync = ninep.encode(ninep.Tfsync, 1, { 4 }) .. string.pack("<I4", 1)
  assert(ninep.decode(string.pack("<I4", #datasync) .. datasync:sub(5)) ~= nil)
end

local function test_a_directory_s_entries_come_back_the_same()
  local data = ninep.entry({ qid = { type = ninep.QTDIR, version = 0, path = 3 }, offset = 1, type = ninep.DT_DIR, name = "d" }) ..
    ninep.entry({ qid = { type = 0, version = 2, path = 4 }, offset = 2, type = ninep.DT_REG, name = "f g" })
  local entries = assert(ninep.entries(data))
  assert(#entries == 2 and entries[1].name == "d" and entries[2].name == "f g" and entries[2].offset == 2)
  assert(entries[1].qid.type == ninep.QTDIR and entries[2].qid.path == 4 and entries[2].type == ninep.DT_REG)
  assert(ninep.entries(data:sub(1, -2)) == nil, "a cut entry")
end

--- An errno goes by its name, as its number differs between systems; one that Linux has no name for goes as EIO.
local function test_an_errno_goes_by_its_name()
  for _, errno in ipairs({ sys.ENOENT, sys.EEXIST, sys.EACCES, sys.ENOSYS, sys.EXDEV, sys.ETIMEDOUT, sys.EAGAIN }) do
    assert(ninep.from_linux(ninep.to_linux(errno)!) == errno, sys.errno_name(errno))
  end
  assert(ninep.to_linux(sys.ENOENT) == 2 and ninep.to_linux(sys.EAGAIN) == 11 and ninep.to_linux(sys.ENOSYS) == 38)
  assert(ninep.to_linux(0) == nil and ninep.from_linux(0) == 5 and ninep.from_linux(4000) == 5)
end

--- What comes from a connection is cut anywhere.
local function test_messages_come_out_of_any_pieces()
  local all = ninep.encode(ninep.Tclunk, 1, { 4 }) .. ninep.encode(ninep.Rread, 2, { ("x"):rep(50) }) ..
    ninep.encode(ninep.Twrite, 3, { 7, 1 << 40, ("y"):rep(40) .. "z" }) .. ninep.encode(ninep.Rflush, 4, {})
  for size = 1, #all do
    local frames = ninep.frames()
    local tags = ""
    for at = 1, #all, size do
      frames:feed(all:sub(at, at + size - 1))
      local message = frames:next(100)
      while message ~= false and message ~= nil do
        tags = tags .. tostring(message.tag)
        if message.type == ninep.Rread then assert(message:str(1) == ("x"):rep(50)) end
        if message.type == ninep.Twrite then
          assert(message:int(1) == 7 and message:int(2) == (1 << 40) and message:str(3) == ("y"):rep(40) .. "z")
        end
        message = frames:next(100)
      end
      assert(message == false)
    end
    assert(tags == "1234", tags)
  end
  local long = ninep.frames()
  long:feed(ninep.encode(ninep.Rread, 2, { ("x"):rep(100) }):sub(1, 20))
  assert(long:next(100) == nil, "one over the size that was agreed is not waited for")
end

--- A message whose data has another size than it says is no message, in one piece or in several.
local function test_data_of_another_size_is_no_message()
  local said = ninep.read_head(1, 30) .. ("x"):rep(30)
  assert(said == ninep.encode(ninep.Rread, 1, { ("x"):rep(30) }))
  local lies = said:sub(1, 7) .. string.pack("<I4", 29) .. said:sub(12)
  for _, cut in ipairs({ #lies, 11, 20 }) do
    local frames = ninep.frames()
    frames:feed(lies:sub(1, cut))
    if cut < #lies then frames:feed(lies:sub(cut + 1)) end
    assert(frames:next(100) == nil, tostring(cut))
  end
end
