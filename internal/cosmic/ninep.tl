--- Internal: the messages of 9P2000.L, by which a program reads and writes the files that another serves
--- ([`./internal/cosmic/ninep_server.tl`], [`./internal/cosmic/ninep_client.tl`]).
---
--- A message is its size in 4 bytes (the size counts itself), its type in 1 byte, its tag in 2 bytes, and the fields of its
--- type. Each integer is little-endian. A string is its length in 2 bytes and its bytes. Errors are Linux's errno numbers,
--- which this module turns into those of this system by name.
---
--- 9P2000.L has no words for a failure, only an errno. A client that asks for the version [`ninep.WORDED`] and gets it
--- has each failure as an Rerror of 9P2000.u, which holds words and an errno. A server that does not know this version
--- answers "unknown", and the client asks for [`ninep.VERSION`].

local type Failure = require("cosmic.failure")
local sys = require("cosmic.sys")

--- The bytes between a client and its server, for [`./internal/cosmic/ninep_client.tl`].
local interface Wire
  --- The descriptor to wait on when nothing has come.
  fd: integer
  --- Returns bytes that have come, "" if there are none yet, or false at the end.
  take: function(self: Wire): string | false
  write: function(self: Wire, data: string): (true) | (nil, Failure)
  close: function(self: Wire)
end

local record ninep
  type Wire = Wire
  VERSION: string
  WORDED: string
  NOTAG: integer
  NOFID: integer
  MSIZE: integer
  LEAST: integer
  HEAD: integer
  Rlerror: integer
  Tlopen: integer
  Rlopen: integer
  Tgetattr: integer
  Rgetattr: integer
  Tsetattr: integer
  Rsetattr: integer
  Treaddir: integer
  Rreaddir: integer
  Tfsync: integer
  Rfsync: integer
  Tmkdir: integer
  Rmkdir: integer
  Trenameat: integer
  Rrenameat: integer
  Tunlinkat: integer
  Runlinkat: integer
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
  WALKS: integer
  QTDIR: integer
  O_WRONLY: integer
  O_RDWR: integer
  O_TRUNC: integer
  O_APPEND: integer
  O_DIRECTORY: integer
  S_IFDIR: integer
  S_IFREG: integer
  DT_DIR: integer
  DT_REG: integer
  SET_SIZE: integer
  GETATTR_BASIC: integer
  STEADY: integer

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

  --- What takes the bytes of a connection and gives its messages.
  interface Frames
    --- Takes the next bytes.
    feed: function(Frames, data: string)
    --- Returns the next whole message, false where more bytes must come first, or nil for bytes that are no message or one
    --- over `most` bytes: nothing after them can be read.
    next: function(Frames, most: integer): (Message | false)?
  end
end

ninep.VERSION = "9P2000.L"
ninep.WORDED = "9P2000.L.cosmic"
ninep.NOTAG = 0xffff
ninep.NOFID = 0xffffffff
--- The size of a message that either end agrees to at most: a read or a write of 1 MiB and its head.
ninep.MSIZE = (1 << 20) + 4096
--- The least size that a server agrees to: a walk of long names fits.
ninep.LEAST = 4096
--- The bytes of a message that are not the data of a read or a write.
ninep.HEAD = 24

ninep.Rlerror = 7
ninep.Tlopen = 12
ninep.Rlopen = 13
ninep.Tgetattr = 24
ninep.Rgetattr = 25
ninep.Tsetattr = 26
ninep.Rsetattr = 27
ninep.Treaddir = 40
ninep.Rreaddir = 41
ninep.Tfsync = 50
ninep.Rfsync = 51
ninep.Tmkdir = 72
ninep.Rmkdir = 73
ninep.Trenameat = 74
ninep.Rrenameat = 75
ninep.Tunlinkat = 76
ninep.Runlinkat = 77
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

--- The most names in one Twalk.
ninep.WALKS = 16
--- The kind of a directory's qid.
ninep.QTDIR = 0x80
--- Linux's flags of an open.
ninep.O_WRONLY = 0x1
ninep.O_RDWR = 0x2
ninep.O_TRUNC = 0x200
ninep.O_APPEND = 0x400
ninep.O_DIRECTORY = 0x10000
--- The kinds of a file in a mode, and in an entry of a directory.
ninep.S_IFDIR = 0x4000
ninep.S_IFREG = 0x8000
ninep.DT_DIR = 4
ninep.DT_REG = 8
--- What a Tsetattr sets, and what a Tgetattr asks for.
ninep.SET_SIZE = 0x8
ninep.GETATTR_BASIC = 0x7ff
--- What a server of the version [`ninep.WORDED`] has as the field `gen` of an Rgetattr for a file that, once it is open,
--- changes only by who has it open. GETATTR_BASIC does not hold `gen`, so that another client passes it over.
ninep.STEADY = 1

--- The fields of each type, as string.pack has them, after the size, the type and the tag. A qid is "BI4I8". Twalk and
--- Rwalk have lists, which [`ninep.walk`], [`ninep.walked`] and [`ninep.decode`] make apart.
local FORMATS <const>: {integer: string} = {
  [7] = "<I4",
  [12] = "<I4I4", [13] = "<BI4I8I4",
  [24] = "<I4I8", [25] = "<I8BI4I8I4I4I4I8I8I8I8I8I8I8I8I8I8I8I8I8I8I8",
  [26] = "<I4I4I4I4I4I8I8I8I8I8", [27] = "<",
  [40] = "<I4I8I4", [41] = "<s4",
  [50] = "<I4", [51] = "<",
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

--- Returns a message of type `kind` with `tag` and `body`, with its size first.
local function framed(kind: integer, tag: integer, body: string): string
  return string.pack("<I4BI2", #body + 7, kind, tag) .. body
end

--- Returns the message of type `kind` with `tag` and `values`. Raises if a value does not fit its field.
function ninep.encode(kind: integer, tag: integer, values: {ninep.Value}): string
  local format = FORMATS[kind]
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

--- Returns the message in `frame`, a whole message with its size, or nil if its fields are not those of its type.
function ninep.decode(frame: string): ninep.Message?
  if #frame < 7 then return nil end
  local size, kind, tag, at = string.unpack("<I4BI2", frame)
  if size ~= #frame then return nil end
  local values: {ninep.Value} = {}
  local names: mut {string} = {}
  local qids: mut {ninep.Qid} = {}
  local format = FORMATS[kind]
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

local class Buffer is ninep.Frames
  --- The bytes that no message took yet, in parts, and how many they are.
  mut parts: mut {string}
  mut held: integer

  function feed(self, data: string)
    self.parts[#self.parts + 1] = data
    self.held = self.held + #data
  end

  function next(self, most: integer): (ninep.Message | false)?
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
    return ninep.decode(frame)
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
