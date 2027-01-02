--- Internal: the messages of 9P2000.L and of plain 9P2000, by which a program reads and writes the files that another serves
--- ([`./internal/cosmic/ninep_server.tl`], [`./internal/cosmic/ninep_client.tl`]).
---
--- A message is its size in 4 bytes (the size counts itself), its type in 1 byte, its tag in 2 bytes, and the fields of its
--- type. Each integer is little-endian. A string is its length in 2 bytes and its bytes. Errors are Linux's errno numbers,
--- which this module turns into those of this system by name.
---
--- 9P2000.L has no words for a failure, only an errno. A client that asks for the version [`ninep.WORDED`] and gets it
--- has each failure as an Rerror of 9P2000.u, which holds words and an errno, but for a walk to what is not there: that
--- is an Rwalk with the names that are, or none. A server that does not know this version
--- answers "unknown", and the client asks for [`ninep.VERSION`].
---
--- Plain 9P2000 ([`ninep.PLAIN`]), which Inferno calls Styx, is what the clients of Plan 9, of Inferno and of most Go
--- programs speak. It has other types for an open and for what a file is, and its failures have only words. The server
--- answers it too. cosmic's client does not ask for it.

local type Failure = require("cosmic.failure")
local type FileTree = require("internal.cosmic.file_tree")
local sys = require("cosmic.sys")

--- The bytes between a client and its server, for [`./internal/cosmic/ninep_client.tl`].
local interface Wire
  --- The descriptor to wait on when nothing has come.
  fd: integer
  --- Whether another task brings what comes, so that only a task can wait for it.
  carried: boolean
  --- Returns bytes that have come, "" if there are none yet, or false at the end.
  take: function(self: Wire): string | false
  write: function(self: Wire, data: string): (true) | (nil, Failure)
  close: function(self: Wire)
end

local record ninep
  type Wire = Wire
  changes: function(changes: {FileTree.Change}): string
  changed: function(data: string): {FileTree.Change}?
  marks: function(data: string, count: integer): {FileTree.Mark}?
  VERSION: string
  WORDED: string
  PLAIN: string
  NOTAG: integer
  NOFID: integer
  MSIZE: integer
  LEAST: integer
  HEAD: integer
  STORE_HEAD: integer
  Rlerror: integer
  Tlopen: integer
  Rlopen: integer
  Tlcreate: integer
  Rlcreate: integer
  Tsymlink: integer
  Rsymlink: integer
  Treadlink: integer
  Rreadlink: integer
  Tgetattr: integer
  Rgetattr: integer
  Tsetattr: integer
  Rsetattr: integer
  Treaddir: integer
  Rreaddir: integer
  Tfsync: integer
  Rfsync: integer
  Tlock: integer
  Rlock: integer
  Tgetlock: integer
  Rgetlock: integer
  Tmkdir: integer
  Rmkdir: integer
  Trenameat: integer
  Rrenameat: integer
  Tunlinkat: integer
  Runlinkat: integer
  Trenamenew: integer
  Tstore: integer
  Rstore: integer
  Rrenamenew: integer
  Tnews: integer
  Rnews: integer
  Tmarks: integer
  Rmarks: integer
  Tversion: integer
  Rversion: integer
  Tattach: integer
  Rattach: integer
  Rerror: integer
  Tflush: integer
  Rflush: integer
  Twalk: integer
  Rwalk: integer
  Tread: integer
  Rread: integer
  Twrite: integer
  Rwrite: integer
  Tclunk: integer
  Rclunk: integer
  Topen: integer
  Ropen: integer
  Tcreate: integer
  Rcreate: integer
  Tremove: integer
  Rremove: integer
  Tstat: integer
  Rstat: integer
  Twstat: integer
  Rwstat: integer
  WALKS: integer
  QTDIR: integer
  QTSYMLINK: integer
  QTAPPEND: integer
  OTRUNC: integer
  ORCLOSE: integer
  DMDIR: integer
  DMAPPEND: integer
  O_WRONLY: integer
  O_RDWR: integer
  O_TRUNC: integer
  O_APPEND: integer
  O_DIRECTORY: integer
  O_EXCL: integer
  S_IFMT: integer
  S_IFDIR: integer
  S_IFREG: integer
  S_IFLNK: integer
  DT_DIR: integer
  DT_REG: integer
  DT_LNK: integer
  SET_MODE: integer
  SET_UID: integer
  SET_GID: integer
  SET_SIZE: integer
  SET_MTIME: integer
  SET_MTIME_GIVEN: integer
  REMOVE_DIR: integer
  REMOVE_TREE: integer
  STORE_KEPT: integer
  GETATTR_BASIC: integer
  STEADY: integer
  ON_DISK: integer
  UNTOLD: integer
  BEGINNING: integer
  LOCK_SHARED: integer
  LOCK_EXCLUSIVE: integer
  LOCK_NONE: integer
  LOCK_DONE: integer
  LOCK_BLOCKED: integer

  --- Bytes of a file, and what a lock of them is: LOCK_SHARED, LOCK_EXCLUSIVE or LOCK_NONE. All of the file is from 0 on
  --- with the length 0.
  record Range
    kind: integer
    start: integer
    length: integer
  end

  --- What SQLite locks in a database for each of its lock levels. To go to a level is one Tlock of its range, also down from a
  --- higher one. There is none for PENDING (3), which SQLite never asks for.
  DATABASE: {integer: Range}
  --- The first byte of the locks of a database's write-ahead log, as SQLite has them in the memory that programs share: the
  --- one to write the log, and after it the one to write the log back to the database. Each is one byte, with LOCK_EXCLUSIVE
  --- or LOCK_NONE.
  LOG: integer

  --- One value of a message.
  type Value = integer | string

  --- One message: its type, its tag, and the values of its type in their order. A Twalk has its names apart, and an Rwalk
  --- its qids. One of a type that this module does not know has only its type and its tag.
  interface Message
    type: integer
    tag: integer
    values: {Value}
    names: {string}
    qids: {Qid}

    --- Returns the integer at `at`, or 0 if there is none.
    int: function(Message, at: integer): integer
    --- Returns the string at `at`, or "" if there is none.
    str: function(Message, at: integer): string
  end

  --- What stands for a file: its kind, a number that a change of the file changes (0 for a file that can change at any
  --- time), and a number that no other file of the server has.
  record Qid
    type: integer
    version: integer
    path: integer
  end

  --- One entry of an Rreaddir.
  record Entry
    qid: Qid
    --- Where the next Treaddir begins.
    offset: integer
    type: integer
    name: string
  end

  --- The attributes of a file in plain 9P2000. A Twstat leaves a field as it is if the field has all its bits set or is an
  --- empty string.
  record Stat
    --- The kind and the number of the device: of use to a Plan 9 kernel alone.
    type: integer
    dev: integer
    qid: Qid
    --- The permission bits, with DMDIR and DMAPPEND.
    mode: integer
    --- When it was read and when it changed last, in seconds since 1970.
    atime: integer
    mtime: integer
    length: integer
    name: string
    uid: string
    gid: string
    muid: string
  end

  --- What takes the bytes of a connection and gives its messages.
  interface Frames
    --- Takes the next bytes.
    feed: function(Frames, data: string)
    --- Returns the next whole message, false where more bytes must come first, or nil for bytes that are no message or one
    --- over `most` bytes: nothing after them can be read. `plain` is for the messages of plain 9P2000.
    next: function(Frames, most: integer, plain?: boolean): (Message | false)?
  end
end

ninep.VERSION = "9P2000.L"
ninep.WORDED = "9P2000.L.cosmic"
ninep.PLAIN = "9P2000"
ninep.NOTAG = 0xffff
ninep.NOFID = 0xffffffff
--- The size of a message that either end agrees to at most: a read or a write of 1 MiB and its head.
ninep.MSIZE = (1 << 20) + 4096
--- The least size that a server agrees to: a walk of long names fits.
ninep.LEAST = 4096
--- The bytes of a message that are not the data of a read or a write.
ninep.HEAD = 24
--- The bytes of a Tstore that are neither the name nor the data.
ninep.STORE_HEAD = 25

ninep.Rlerror = 7
ninep.Tlopen = 12
ninep.Rlopen = 13
--- Opens a file that it makes. The fid of the directory then stands for the file.
ninep.Tlcreate = 14
ninep.Rlcreate = 15
ninep.Tsymlink = 16
ninep.Rsymlink = 17
ninep.Treadlink = 22
ninep.Rreadlink = 23
ninep.Tgetattr = 24
ninep.Rgetattr = 25
ninep.Tsetattr = 26
ninep.Rsetattr = 27
ninep.Treaddir = 40
ninep.Rreaddir = 41
ninep.Tfsync = 50
ninep.Rfsync = 51
ninep.Tlock = 52
ninep.Rlock = 53
ninep.Tgetlock = 54
ninep.Rgetlock = 55
ninep.Tmkdir = 72
ninep.Rmkdir = 73
ninep.Trenameat = 74
ninep.Rrenameat = 75
ninep.Tunlinkat = 76
ninep.Runlinkat = 77
--- These four are cosmic's own, for a tree that is a disk: a Trenameat that takes the place of
--- nothing, a wait for a change of the disk since the last Rnews on the same fid, which the first one does not wait for, and the
--- [`FileTree.Mark`] of each file that is asked for, by a fid of the whole disk. ENAMETOOLONG says to ask for fewer at once. A Tmarks has "<i8B" for each file, its number and 1 for all that a directory
--- holds, and an Rmarks "<s4s4", its name and its state. An Rnews has 1 and what changed ([`ninep.changes`]), or 0 if all can have
--- changed. A Tstore makes a file with
--- the bits and the bytes given, in the place of the file that has its name; ELOOP if that is a link. STORE_KEPT in its flags
--- has the disk keep it first.
ninep.Trenamenew = 78
ninep.Rrenamenew = 79
ninep.Tnews = 80
ninep.Rnews = 81
ninep.Tmarks = 82
ninep.Rmarks = 83
ninep.Tstore = 84
ninep.Rstore = 85
ninep.Tversion = 100
ninep.Rversion = 101
ninep.Tattach = 104
ninep.Rattach = 105
ninep.Rerror = 107
ninep.Tflush = 108
ninep.Rflush = 109
ninep.Twalk = 110
ninep.Rwalk = 111
ninep.Tread = 116
ninep.Rread = 117
ninep.Twrite = 118
ninep.Rwrite = 119
ninep.Tclunk = 120
ninep.Rclunk = 121
--- These are of plain 9P2000 alone, and those below 100 of 9P2000.L alone.
ninep.Topen = 112
ninep.Ropen = 113
ninep.Tcreate = 114
ninep.Rcreate = 115
ninep.Tremove = 122
ninep.Rremove = 123
ninep.Tstat = 124
ninep.Rstat = 125
ninep.Twstat = 126
ninep.Rwstat = 127

--- The most names in one Twalk.
ninep.WALKS = 16
--- The kind of a directory's qid.
ninep.QTDIR = 0x80
ninep.QTSYMLINK = 0x02
--- The bit in the kind of a qid, and in the mode of a [`ninep.Stat`], of a file whose writes all go to its end.
ninep.QTAPPEND = 0x40
ninep.DMAPPEND = 0x40000000
--- The bit of a directory in the mode of a [`ninep.Stat`].
ninep.DMDIR = 0x80000000
--- The flags of an open of plain 9P2000, beside 0 to read, 1 to write, 2 for both and 3 to execute.
ninep.OTRUNC = 0x10
ninep.ORCLOSE = 0x40
--- Linux's flags of an open.
ninep.O_WRONLY = 0x1
ninep.O_RDWR = 0x2
ninep.O_TRUNC = 0x200
ninep.O_APPEND = 0x400
ninep.O_DIRECTORY = 0x10000
ninep.O_EXCL = 0x80
--- The kinds of a file in a mode, and in an entry of a directory.
ninep.S_IFMT = 0xf000
ninep.S_IFDIR = 0x4000
ninep.S_IFREG = 0x8000
ninep.S_IFLNK = 0xa000
ninep.DT_DIR = 4
ninep.DT_REG = 8
ninep.DT_LNK = 10
--- What a Tsetattr sets, and what a Tgetattr asks for.
ninep.SET_MODE = 0x1
ninep.SET_UID = 0x2
ninep.SET_GID = 0x4
ninep.SET_SIZE = 0x8
ninep.SET_MTIME = 0x20
--- Without this one, the time is that of the change.
ninep.SET_MTIME_GIVEN = 0x100
ninep.GETATTR_BASIC = 0x7ff
--- What a Tunlinkat takes away: an empty directory, or whatever is there with all in it. Without either, a file or a link.
--- The second is a word of cosmic's own.
ninep.REMOVE_DIR = 0x200
ninep.REMOVE_TREE = 0x40000000
ninep.STORE_KEPT = 0x1
--- What a server of the version [`ninep.WORDED`] has as the field `gen` of an Rgetattr for a file that, once it is open,
--- changes only by who has it open. GETATTR_BASIC does not hold `gen`, so that another client passes it over.
ninep.STEADY = 1
--- What the same field has for a file or a folder of a disk ([`FileTree.Look.on_disk`]).
ninep.ON_DISK = 2
--- The same, if the server does not tell of a change of it ([`FileTree.Look.untold`]).
ninep.UNTOLD = 3
--- The offset of a Tread that asks a server of the version [`ninep.WORDED`] for the beginning of a file that is steady or of a
--- disk. The server refuses this read for any other file, so it takes no event and waits for nothing. A client can therefore send it with
--- the open, before it knows what the file is.
ninep.BEGINNING = -1

--- The kinds of a lock, and two of the answers to a Tlock.
ninep.LOCK_SHARED = 0
ninep.LOCK_EXCLUSIVE = 1
ninep.LOCK_NONE = 2
ninep.LOCK_DONE = 0
ninep.LOCK_BLOCKED = 1

--- The first of the bytes that SQLite locks. The next one is for RESERVED, and 510 more are for who reads.
local PENDING <const> = 0x40000000
ninep.DATABASE = {
  [0] = { kind = ninep.LOCK_NONE, start = PENDING, length = 512 },
  [1] = { kind = ninep.LOCK_SHARED, start = PENDING + 2, length = 510 },
  [2] = { kind = ninep.LOCK_EXCLUSIVE, start = PENDING + 1, length = 1 },
  [4] = { kind = ninep.LOCK_EXCLUSIVE, start = PENDING + 2, length = 510 },
}

ninep.LOG = 120

--- The fields of each type, as string.pack has them, after the size, the type and the tag. A qid is "BI4I8". Twalk and
--- Rwalk have lists, which [`ninep.walk`], [`ninep.walked`] and [`ninep.decode`] make apart.
local FORMATS <const>: {integer: string} = {
  [7] = "<I4",
  [12] = "<I4I4", [13] = "<BI4I8I4",
  [14] = "<I4s2I4I4I4", [15] = "<BI4I8I4",
  [16] = "<I4s2s2I4", [17] = "<BI4I8",
  [22] = "<I4", [23] = "<s2",
  [24] = "<I4I8", [25] = "<I8BI4I8I4I4I4I8I8I8I8I8I8I8I8I8I8I8I8I8I8I8",
  [26] = "<I4I4I4I4I4I8I8I8I8I8", [27] = "<",
  [40] = "<I4I8I4", [41] = "<s4",
  [50] = "<I4", [51] = "<",
  [52] = "<I4BI4I8I8I4s2", [53] = "<B",
  [54] = "<I4BI8I8I4s2", [55] = "<BI8I8I4s2",
  [78] = "<I4s2I4s2", [79] = "<",
  [80] = "<I4", [81] = "<Bs4",
  [82] = "<I4s4", [83] = "<s4",
  [84] = "<I4s2I4I4s4", [85] = "<",
  [72] = "<I4s2I4I4", [73] = "<BI4I8",
  [74] = "<I4s2I4s2", [75] = "<",
  [76] = "<I4s2I4", [77] = "<",
  [100] = "<I4s2", [101] = "<I4s2",
  [104] = "<I4I4s2s2I4", [105] = "<BI4I8",
  [107] = "<s2I4",
  [108] = "<I2", [109] = "<",
  [116] = "<I4I8I4", [117] = "<s4",
  [118] = "<I4I8s4", [119] = "<I4",
  [120] = "<I4", [121] = "<",
}

--- The same for plain 9P2000. The data of an Rstat and of a Twstat is a [`ninep.Stat`], by [`ninep.stat`].
local PLAIN_FORMATS <const>: {integer: string} = {
  [100] = "<I4s2", [101] = "<I4s2",
  [104] = "<I4I4s2s2", [105] = "<BI4I8",
  [107] = "<s2",
  [108] = "<I2", [109] = "<",
  [112] = "<I4B", [113] = "<BI4I8I4",
  [114] = "<I4s2I4B", [115] = "<BI4I8I4",
  [116] = "<I4I8I4", [117] = "<s4",
  [118] = "<I4I8s4", [119] = "<I4",
  [120] = "<I4", [121] = "<",
  [122] = "<I4", [123] = "<",
  [124] = "<I4", [125] = "<s2",
  [126] = "<I4s2", [127] = "<",
}

--- Returns a message of type `kind` with `tag` and `body`, with its size first.
local function framed(kind: integer, tag: integer, body: string): string
  return string.pack("<I4BI2", #body + 7, kind, tag) .. body
end

--- Returns the message of type `kind` with `tag` and `values`, of plain 9P2000 if `plain`. Raises if a value does not fit
--- its field.
function ninep.encode(kind: integer, tag: integer, values: {ninep.Value}, plain?: boolean): string
  local format = (if plain == true then PLAIN_FORMATS else FORMATS end)[kind]
  if format == nil then error("ninep: no message of type " .. tostring(kind), 2) end
  return framed(kind, tag, string.pack(format, table.unpack(values)))
end

--- Returns a Twalk from `fid` to `newfid` through `names`.
function ninep.walk(tag: integer, fid: integer, newfid: integer, names: {string}): string
  local parts: mut {string} = { string.pack("<I4I4I2", fid, newfid, #names) }
  for _, name in ipairs(names) do
    parts[#parts + 1] = string.pack("<s2", name)
  end
  return framed(ninep.Twalk, tag, table.concat(parts))
end

--- Returns an Rwalk with `qids`.
function ninep.walked(tag: integer, qids: {ninep.Qid}): string
  local parts: mut {string} = { string.pack("<I2", #qids) }
  for _, qid in ipairs(qids) do
    parts[#parts + 1] = string.pack("<BI4I8", qid.type, qid.version, qid.path)
  end
  return framed(ninep.Rwalk, tag, table.concat(parts))
end

local class Decoded is ninep.Message
  function int(self, at: integer): integer
    local value = self.values[at]
    return if value is integer then value else 0 end
  end

  function str(self, at: integer): string
    local value = self.values[at]
    return if value is string then value else "" end
  end
end

--- Returns the values of `format` in `frame` from `at` on and where the next begins; nil if they are not there.
local function fields(format: string, frame: string, at: integer): ({ninep.Value}, integer) | (nil, integer)
  local got = table.pack(pcall(string.unpack, format, frame, at))
  if got[1] ~= true then return nil, at end
  local values: mut {ninep.Value} = {}
  for i = 2, got.n - 1 do
    local value: any = got[i]
    if value is integer or value is string then values[#values + 1] = value end
  end
  local after: any = got[got.n]
  if not (after is integer) then return nil, at end
  return values, after
end

--- Returns the qid that is the values from `at` on.
local function qid_of(values: {ninep.Value}, at: integer): ninep.Qid
  local kind, version, path = values[at], values[at + 1], values[at + 2]
  return {
    type = if kind is integer then kind else 0 end,
    version = if version is integer then version else 0 end,
    path = if path is integer then path else 0 end,
  }
end

--- Returns the message in `frame`, a whole message with its size, or nil if its fields are not those of its type. It is one
--- of plain 9P2000 if `plain`.
function ninep.decode(frame: string, plain?: boolean): ninep.Message?
  if #frame < 7 then return nil end
  local size, kind, tag, at = string.unpack("<I4BI2", frame)
  if size ~= #frame then return nil end
  local values: {ninep.Value} = {}
  local names: mut {string} = {}
  local qids: mut {ninep.Qid} = {}
  local format = (if plain == true then PLAIN_FORMATS else FORMATS end)[kind]
  if kind == ninep.Twalk then
    local head, after = fields("<I4I4I2", frame, at)
    if head == nil then return nil end
    local count = head[3]
    if not (count is integer) or count > ninep.WALKS then return nil end
    values, at = head, after
    for i = 1, count do
      local name, after_name = fields("<s2", frame, at)
      local text = if name ~= nil then name[1] else nil end
      if not (text is string) then return nil end
      names[i], at = text, after_name
    end
  elseif kind == ninep.Rwalk then
    local head, after = fields("<I2", frame, at)
    if head == nil then return nil end
    local count = head[1]
    if not (count is integer) or #frame ~= after - 1 + count * 13 then return nil end
    at = after
    for i = 1, count do
      local qid, after_qid = fields("<BI4I8", frame, at)
      if qid == nil then return nil end
      qids[i], at = qid_of(qid, 1), after_qid
    end
  elseif format ~= nil then
    local got, after = fields(format, frame, at)
    if got == nil then return nil end
    values, at = got, after
    -- Linux sends a Tfsync with the flag `datasync`, and older ones without it.
    if kind == ninep.Tfsync and at + 4 == #frame + 1 then at = at + 4 end
  else
    at = #frame + 1
  end
  if at ~= #frame + 1 then return nil end
  local decoded: Decoded = { type = kind, tag = tag, values = values, names = names, qids = qids }
  return decoded
end

--- Returns the entries in the data of an Rreaddir, or nil if the data is not whole entries.
function ninep.entries(data: string): {ninep.Entry}?
  local entries: mut {ninep.Entry} = {}
  local at = 1
  while at <= #data do
    local got, after = fields("<BI4I8I8Bs2", data, at)
    if got == nil then return nil end
    local offset, kind, name = got[4], got[5], got[6]
    if not (offset is integer) or not (kind is integer) or not (name is string) then return nil end
    entries[#entries + 1] = { qid = qid_of(got, 1), offset = offset, type = kind, name = name }
    at = after
  end
  return entries
end

--- Returns `entry` as the data of an Rreaddir.
function ninep.entry(entry: ninep.Entry): string
  return string.pack("<BI4I8I8Bs2", entry.qid.type, entry.qid.version, entry.qid.path, entry.offset, entry.type, entry.name)
end

--- How far a change goes, by the first byte of it in an Rnews.
local EXTENTS <const>: {FileTree.Extent: string} = { file = "=", name = "*", folder = "/" }

--- Returns `changes` as the last field of an Rnews.
function ninep.changes(changes: {FileTree.Change}): string
  local parts: mut {string} = {}
  for _, change in ipairs(changes) do
    parts[#parts + 1] = EXTENTS[change.what]! .. change.path
  end
  return table.concat(parts, "\0")
end

--- Returns the changes in `data`, or nil if it has something else.
function ninep.changed(data: string): {FileTree.Change}?
  local changes: mut {FileTree.Change} = {}
  for one in data:gmatch("[^\0]+") do
    local what: FileTree.Extent? = nil
    for extent, first in pairs(EXTENTS) do
      if one:sub(1, 1) == first then what = extent end
    end
    if what == nil or one:sub(2, 2) ~= "/" then return nil end
    changes[#changes + 1] = { path = one:sub(2), what = what }
  end
  return changes
end

--- Returns the `count` marks in the data of an Rmarks, or nil if it has not that many.
function ninep.marks(data: string, count: integer): {FileTree.Mark}?
  local marks: mut {FileTree.Mark} = {}
  local at = 1
  for i = 1, count do
    local got, after = fields("<s4s4", data, at)
    if got == nil then return nil end
    local name, state = got[1], got[2]
    if not (name is string) or not (state is string) then return nil end
    marks[i], at = { name = name, state = state }, after
  end
  return marks
end

--- The fields of a stat after its size.
local STAT <const> = "<I2I4BI4I8I4I4I4I8s2s2s2s2"

--- Returns `stat` as the data of an Rstat or a Twstat, and as one entry in the data of a directory's Rread.
function ninep.stat(stat: ninep.Stat): string
  return string.pack("<s2", string.pack(STAT, stat.type, stat.dev, stat.qid.type, stat.qid.version, stat.qid.path, stat.mode,
    stat.atime, stat.mtime, stat.length, stat.name, stat.uid, stat.gid, stat.muid))
end

--- Returns the stats in `data`, or nil if `data` is not whole stats.
function ninep.stats(data: string): {ninep.Stat}?
  local stats: mut {ninep.Stat} = {}
  local at = 1
  while at <= #data do
    local sized, after = fields("<s2", data, at)
    local body = if sized ~= nil then sized[1] else nil end
    if not (body is string) then return nil end
    local got, ends = fields(STAT, body, 1)
    if got == nil or ends ~= #body + 1 then return nil end
    local its: Decoded = { type = ninep.Rstat, tag = 0, values = got, names = {}, qids = {} }
    stats[#stats + 1] = {
      type = its:int(1), dev = its:int(2), qid = qid_of(got, 3), mode = its:int(6), atime = its:int(7), mtime = its:int(8),
      length = its:int(9), name = its:str(10), uid = its:str(11), gid = its:str(12), muid = its:str(13),
    }
    at = after
  end
  return stats
end

--- Returns the head of an Rread with `size` bytes of data, which are sent after it. [`ninep.encode`] would copy them.
function ninep.read_head(tag: integer, size: integer): string
  return string.pack("<I4BI2I4", size + 11, ninep.Rread, tag, size)
end

--- How many bytes come before the data of an Rread and of a Twrite, the messages that can be long.
local BEFORE <const>: {integer: integer} = { [117] = 11, [118] = 23 }

local class Buffer is ninep.Frames
  --- The bytes that no message took yet, in parts, and how many they are.
  mut parts: mut {string}
  mut held: integer

  function feed(self, data: string)
    self.parts[#self.parts + 1] = data
    self.held = self.held + #data
  end

  --- Takes a message of `size` bytes that is in several parts, of which the first `before` bytes are in the first part and the
  --- rest is its data. The data is copied once, as the parts are joined. Returns nil if it has another size than the message says.
  function long(self, size: integer, before: integer): ninep.Message?
    local first = self.parts[1]!
    local _, kind, tag = string.unpack("<I4BI2", first)
    local parts: mut {string} = { first:sub(before + 1) }
    local rest: mut {string} = {}
    local left = size - #first
    for i = 2, #self.parts do
      local part = self.parts[i]!
      if #part <= left then
        parts[#parts + 1] = part
      else
        if left > 0 then parts[#parts + 1] = part:sub(1, left) end
        rest[#rest + 1] = if left > 0 then part:sub(left + 1) else part end
      end
      left = math.max(left - #part, 0)
    end
    self.parts, self.held = rest, self.held - size
    local data = table.concat(parts)
    if string.unpack("<I4", first, before - 3) ~= #data then return nil end
    local values: {ninep.Value} = { data }
    if kind == ninep.Twrite then
      local fid, at = string.unpack("<I4I8", first, 8)
      values = { fid, at, data }
    end
    local decoded: Decoded = { type = kind, tag = tag, values = values, names = {}, qids = {} }
    return decoded
  end

  function next(self, most: integer, plain?: boolean): (ninep.Message | false)?
    if self.held < 4 then return false end
    local first = self.parts[1]!
    if #first < 4 then
      first = table.concat(self.parts)
      self.parts = { first }
    end
    local size = string.unpack("<I4", first)
    if size < 7 or size > most then return nil end
    if self.held < size then return false end
    if #first < size then
      local kind = first:byte(5)
      local before = if kind ~= nil then BEFORE[kind] else nil end
      if before ~= nil and #first >= before then return self:long(size, before) end
      first = table.concat(self.parts)
      self.parts = { first }
    end
    -- What a peer sends at once is a few messages, so what is after this one is short, or a part of a long one.
    local frame = if #first == size then first else first:sub(1, size) end
    if #first == size then
      table.remove(self.parts, 1)
    else
      self.parts[1] = first:sub(size + 1)
    end
    self.held = self.held - size
    return ninep.decode(frame, plain)
  end
end

--- Returns a [`ninep.Frames`] with no bytes yet.
function ninep.frames(): ninep.Frames
  local made: Buffer = { parts = {}, held = 0 }
  return made
end

--- Linux's number of each errno, by name.
local LINUX <const>: {string: integer} = {
  EPERM = 1, ENOENT = 2, ESRCH = 3, EINTR = 4, EIO = 5, ENXIO = 6, E2BIG = 7, ENOEXEC = 8, EBADF = 9, ECHILD = 10,
  EAGAIN = 11, ENOMEM = 12, EACCES = 13, EFAULT = 14, EBUSY = 16, EEXIST = 17, EXDEV = 18, ENODEV = 19,
  ENOTDIR = 20, EISDIR = 21, EINVAL = 22, ENFILE = 23, EMFILE = 24, ENOTTY = 25, ETXTBSY = 26, EFBIG = 27,
  ENOSPC = 28, ESPIPE = 29, EROFS = 30, EMLINK = 31, EPIPE = 32, EDOM = 33, ERANGE = 34, EDEADLK = 35,
  ENAMETOOLONG = 36, ENOLCK = 37, ENOSYS = 38, ENOTEMPTY = 39, ELOOP = 40, ENODATA = 61, EPROTO = 71,
  EOVERFLOW = 75, EILSEQ = 84, ENOTSOCK = 88, EDESTADDRREQ = 89, EMSGSIZE = 90, EPROTOTYPE = 91, ENOPROTOOPT = 92,
  EPROTONOSUPPORT = 93, EOPNOTSUPP = 95, ENOTSUP = 95, EAFNOSUPPORT = 97, EADDRINUSE = 98, EADDRNOTAVAIL = 99,
  ENETDOWN = 100, ENETUNREACH = 101, ENETRESET = 102, ECONNABORTED = 103, ECONNRESET = 104, ENOBUFS = 105, EISCONN = 106,
  ENOTCONN = 107, ETIMEDOUT = 110, ECONNREFUSED = 111, EHOSTDOWN = 112, EHOSTUNREACH = 113, EALREADY = 114,
  EINPROGRESS = 115, ESTALE = 116, EDQUOT = 122, ECANCELED = 125,
}

--- This system's number of each of Linux's, made at the first use.
local here_by_linux: {integer: integer}? = nil

local function here(): {integer: integer}
  local known = here_by_linux
  if known ~= nil then return known end
  local made: mut {integer: integer} = {}
  for number = 1, 255 do
    local name = sys.errno_name(number)
    local linux = if name ~= nil then LINUX[name] else nil end
    if linux ~= nil and made[linux] == nil then made[linux] = number end
  end
  -- macOS has two numbers for what is one on Linux.
  made[95] = sys.EOPNOTSUPP
  here_by_linux = made
  return made
end

--- Returns Linux's number for this system's errno `errno`; nil for one that is not known there.
function ninep.to_linux(errno: integer): integer?
  local name = sys.errno_name(errno)
  return if name ~= nil then LINUX[name] else nil end
end

--- Returns this system's errno for Linux's number `ecode`; EIO for one that this system has no name for.
function ninep.from_linux(ecode: integer): integer
  return here()[ecode] or 5
end

return ninep
