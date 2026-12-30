--- The messages of 9P2000.L for a disk: their frames, walks, entries, errnos and attach names.

local ninep = require("internal.cosmic.ninep")
local sys = require("cosmic.sys")

local function test_a_message_comes_back_the_same()
  local frame = ninep.encode(ninep.Tlcreate, 7, { 3, "note", ninep.O_RDWR | ninep.O_CREAT, 420, 20 })
  assert(string.unpack("<I4", frame) == #frame)
  local message = assert(ninep.decode(frame))
  assert(message.type == ninep.Tlcreate and message.tag == 7)
  assert(message:int(1) == 3 and message:str(2) == "note" and message:int(3) == (ninep.O_RDWR | ninep.O_CREAT))
  assert(message:int(4) == 420 and message:int(5) == 20)
  -- A field of another type reads as its zero.
  assert(message:str(1) == "" and message:int(2) == 0)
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
  assert(ninep.decode(string.pack("<I4BI2", 7, 250, 1)) == nil, "a type that is not known")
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
    assert(ninep.from_linux(ninep.to_linux(errno)) == errno, sys.errno_name(errno))
  end
  assert(ninep.to_linux(sys.ENOENT) == 2 and ninep.to_linux(sys.EAGAIN) == 11 and ninep.to_linux(sys.ENOSYS) == 38)
  assert(ninep.to_linux(0) == 5 and ninep.from_linux(0) == 5 and ninep.from_linux(4000) == 5)
end

local function test_an_attach_name_comes_back_the_same()
  local names = { "WINDOWID", "ODD" }
  local env = { WINDOWID = "k7f2a", ODD = "a\nb\\c=d" }
  local back = ninep.parse_aname(ninep.aname("cosmic.stream", "/1/a\nb", names, env))
  assert(back.kind == "cosmic.stream" and back.path == "/1/a\nb", tostring(back.path))
  assert(back.env["WINDOWID"] == "k7f2a" and back.env["ODD"] == "a\nb\\c=d", back.env["ODD"])
  local plain = ninep.parse_aname(ninep.aname("cosmic.env", nil, names, env))
  assert(plain.kind == "cosmic.env" and plain.path == nil and plain.env["ODD"] == "a\nb\\c=d")
  assert(ninep.parse_aname("cosmic.changes").kind == "cosmic.changes")
  -- What another client names is the files themselves.
  local other = ninep.parse_aname("/home/someone")
  assert(other.kind == "" and other.path == nil and next(other.env) == nil)
end
