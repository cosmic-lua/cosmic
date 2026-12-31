--- Internal: the messages of 9P2000.L, the protocol of a disk at a socket (doc/guides/disk.md), for
--- [`./internal/cosmic/disk_server.tl`] and [`./internal/cosmic/remote_files.tl`].
---
--- A message is its size in 4 bytes (the size counts itself), its type in 1 byte, its tag in 2 bytes, and the fields of its
--- type. Each integer is little-endian. A string is its length in 2 bytes and its bytes. Errors are Linux's errno numbers,
--- which this module turns into those of this system by name.
---
--- The extensions of cosmic use only messages of 9P2000.L, and a server without them refuses them:
---
--- - the extended attribute `"cosmic.disk"` of the root: one line for each fact, `whole` (each file is read and written whole),
---   `env NAME` (the server wants the variable NAME of each session) or `error` (it has `cosmic.error`);
--- - the attach names that [`ninep.aname`] makes: `"cosmic.env"` gives those variables; `"cosmic.stream"` and
---   `"cosmic.changes"` make the connection one of raw bytes after Rattach: the bytes of a stream, or a byte after each
---   change;
--- - the extended attribute `cosmic.error`: the words of the last failure with no errno.

local sys = require("cosmic.sys")

local record ninep
  VERSION: string
  NOTAG: integer
  NOFID: integer
  MSIZE: integer
  MOST: integer
  HEAD: integer
  Tlerror: integer
  Rlerror: integer
  Tstatfs: integer
  Rstatfs: integer
  Tlopen: integer
  Rlopen: integer
  Tlcreate: integer
  Rlcreate: integer
  Tsymlink: integer
  Rsymlink: integer
  Tmknod: integer
  Rmknod: integer
  Trename: integer
  Rrename: integer
  Treadlink: integer
  Rreadlink: integer
  Tgetattr: integer
  Rgetattr: integer
  Tsetattr: integer
  Rsetattr: integer
  Txattrwalk: integer
  Rxattrwalk: integer
  Txattrcreate: integer
  Rxattrcreate: integer
  Treaddir: integer
  Rreaddir: integer
  Tfsync: integer
  Rfsync: integer
  Tlock: integer
  Rlock: integer
  Tgetlock: integer
  Rgetlock: integer
  Tlink: integer
  Rlink: integer
  Tmkdir: integer
  Rmkdir: integer
  Trenameat: integer
  Rrenameat: integer
  Tunlinkat: integer
  Runlinkat: integer
  Tversion: integer
  Rversion: integer
  Tauth: integer
  Rauth: integer
  Tattach: integer
  Rattach: integer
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
  Tremove: integer
  Rremove: integer
  QTDIR: integer
  QTSYMLINK: integer
  QTFILE: integer
  O_WRONLY: integer
  O_RDWR: integer
  O_CREAT: integer
  O_EXCL: integer
  O_TRUNC: integer
  O_APPEND: integer
  O_NONBLOCK: integer
  O_DIRECTORY: integer
  S_IFIFO: integer
  S_IFDIR: integer
  S_IFREG: integer
  S_IFLNK: integer
  DT_FIFO: integer
  DT_DIR: integer
  DT_REG: integer
  DT_LNK: integer
  SET_MODE: integer
  SET_SIZE: integer
  SET_MTIME: integer
  SET_MTIME_SET: integer
  GETATTR_ALL: integer
  RDLCK: integer
  WRLCK: integer
  UNLCK: integer
  LOCK_SUCCESS: integer
  LOCK_BLOCKED: integer
  LOCK_ERROR: integer
  AT_REMOVEDIR: integer
  --- One value of a message.
  type Value = integer | string

  --- One message: its type, its tag, and the values of its type in their order. A Twalk has its names apart, and an
  --- Rwalk its qids.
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

  --- What [`ninep.attr`] reads from an Rgetattr.
  record Attr
    qid: Qid
    mode: integer
    nlink: integer
    size: integer
    mtime: integer
    ctime: integer
  end

  record Qid
    type: integer
    version: integer
    path: integer
  end

  --- What an attach name says, as [`ninep.aname`] made it.
  record Attach
    --- "cosmic.env", "cosmic.stream", "cosmic.changes", or "" for the files themselves.
    kind: string
    --- The path of a stream.
    path: string?
    env: {string: string}
  end

  --- One entry of an Rreaddir.
  record Entry
    qid: Qid
    offset: integer
    type: integer
    name: string
  end
end

ninep.VERSION = "9P2000.L"
ninep.NOTAG = 0xffff
ninep.NOFID = 0xffffffff
--- The size of a message that a client asks for: a read or a write of 1 MiB and its head.
ninep.MSIZE = (1 << 20) + 4096
--- The most that a server agrees to, so that a peer cannot make the other hold more.
ninep.MOST = 1 << 24
--- The bytes of a message that are not the data of a read or a write.
ninep.HEAD = 24

ninep.Tlerror = 6
ninep.Rlerror = 7
ninep.Tstatfs = 8
ninep.Rstatfs = 9
ninep.Tlopen = 12
ninep.Rlopen = 13
ninep.Tlcreate = 14
ninep.Rlcreate = 15
ninep.Tsymlink = 16
ninep.Rsymlink = 17
ninep.Tmknod = 18
ninep.Rmknod = 19
ninep.Trename = 20
ninep.Rrename = 21
ninep.Treadlink = 22
ninep.Rreadlink = 23
ninep.Tgetattr = 24
ninep.Rgetattr = 25
ninep.Tsetattr = 26
ninep.Rsetattr = 27
ninep.Txattrwalk = 30
ninep.Rxattrwalk = 31
ninep.Txattrcreate = 32
ninep.Rxattrcreate = 33
ninep.Treaddir = 40
ninep.Rreaddir = 41
ninep.Tfsync = 50
ninep.Rfsync = 51
ninep.Tlock = 52
ninep.Rlock = 53
ninep.Tgetlock = 54
ninep.Rgetlock = 55
ninep.Tlink = 70
ninep.Rlink = 71
ninep.Tmkdir = 72
ninep.Rmkdir = 73
ninep.Trenameat = 74
ninep.Rrenameat = 75
ninep.Tunlinkat = 76
ninep.Runlinkat = 77
ninep.Tversion = 100
ninep.Rversion = 101
ninep.Tauth = 102
ninep.Rauth = 103
ninep.Tattach = 104
ninep.Rattach = 105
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
ninep.Tremove = 122
ninep.Rremove = 123

--- The kinds of a qid.
ninep.QTDIR = 0x80
ninep.QTSYMLINK = 0x02
ninep.QTFILE = 0
--- Linux's flags of an open.
ninep.O_WRONLY = 0x1
ninep.O_RDWR = 0x2
ninep.O_CREAT = 0x40
ninep.O_EXCL = 0x80
ninep.O_TRUNC = 0x200
ninep.O_APPEND = 0x400
ninep.O_NONBLOCK = 0x800
ninep.O_DIRECTORY = 0x10000
--- The kinds of a file in a mode, and in an entry of a directory.
ninep.S_IFIFO = 0x1000
ninep.S_IFDIR = 0x4000
ninep.S_IFREG = 0x8000
ninep.S_IFLNK = 0xa000
ninep.DT_FIFO = 1
ninep.DT_DIR = 4
ninep.DT_REG = 8
ninep.DT_LNK = 10
--- What a Tsetattr sets.
ninep.SET_MODE = 0x1
ninep.SET_SIZE = 0x8
ninep.SET_MTIME = 0x20
ninep.SET_MTIME_SET = 0x100
ninep.GETATTR_ALL = 0x3fff
--- The kinds of a lock, and what a Tlock answers.
ninep.RDLCK = 0
ninep.WRLCK = 1
ninep.UNLCK = 2
ninep.LOCK_SUCCESS = 0
ninep.LOCK_BLOCKED = 1
ninep.LOCK_ERROR = 2
ninep.AT_REMOVEDIR = 0x200

--- The fields of each type, as string.pack has them, after the size, the type and the tag. A qid is "BI4I8". Twalk and
--- Rwalk have lists, which [`ninep.encode`] and [`ninep.decode`] make apart. A Tfsync of Linux can have one more field.
local FORMATS <const>: {integer: string} = {
  [7] = "I4",
  [8] = "I4", [9] = "I4I4I8I8I8I8I8I8I4",
  [12] = "I4I4", [13] = "BI4I8I4",
  [14] = "I4s2I4I4I4", [15] = "BI4I8I4",
  [16] = "I4s2s2I4", [17] = "BI4I8",
  [18] = "I4s2I4I4I4I4", [19] = "BI4I8",
  [20] = "I4I4s2", [21] = "",
  [22] = "I4", [23] = "s2",
  [24] = "I4I8", [25] = "I8BI4I8I4I4I4I8I8I8I8I8I8I8I8I8I8I8I8I8I8I8",
  [26] = "I4I4I4I4I4I8I8I8I8I8", [27] = "",
  [30] = "I4I4s2", [31] = "I8",
  [32] = "I4s2I8I4", [33] = "",
  [40] = "I4I8I4", [41] = "s4",
  [50] = "I4", [51] = "",
  [52] = "I4BI4I8I8I4s2", [53] = "B",
  [54] = "I4BI8I8I4s2", [55] = "BI8I8I4s2",
  [70] = "I4I4s2", [71] = "",
  [72] = "I4s2I4I4", [73] = "BI4I8",
  [74] = "I4s2I4s2", [75] = "",
  [76] = "I4s2I4", [77] = "",
  [100] = "I4s2", [101] = "I4s2",
  [102] = "I4s2s2I4", [103] = "BI4I8",
  [104] = "I4I4s2s2I4", [105] = "BI4I8",
  [108] = "I2", [109] = "",
  [116] = "I4I8I4", [117] = "s4",
  [118] = "I4I8s4", [119] = "I4",
  [120] = "I4", [121] = "",
  [122] = "I4", [123] = "",
}

--- Returns the codes of `format`, such as {"I4", "s2"}.
local function codes(format: string): {string}
  local each: mut {string} = {}
  for code in format:gmatch("[BIs]%d?") do
    each[#each + 1] = code
  end
  return each
end

--- The codes of each type, made once.
local CODES <const>: {integer: {string}} = (function(): {integer: {string}}
  local made: mut {integer: {string}} = {}
  for kind, format in pairs(FORMATS) do
    made[kind] = codes(format)
  end
  return made
end)()

--- Returns a message of type `kind` with `tag` and `body`, with its size first.
local function framed(kind: integer, tag: integer, body: string): string
  return string.pack("<I4BI2", #body + 7, kind, tag) .. body
end

--- Returns the message of type `kind` with `tag` and `values`. Raises if a value does not fit its field.
function ninep.encode(kind: integer, tag: integer, values: {ninep.Value}): string
  local each = CODES[kind]
  if each == nil then error("ninep: no message of type " .. tostring(kind), 2) end
  local parts: mut {string} = {}
  for i, code in ipairs(each) do
    local value = values[i]
    if value == nil then
      error("ninep: the message of type " .. tostring(kind) .. " has no value " .. tostring(i), 2)
    end
    parts[i] = string.pack("<" .. code, value)
  end
  return framed(kind, tag, table.concat(parts))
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

--- Returns an Rlerror of Linux's errno `ecode`.
function ninep.lerror(tag: integer, ecode: integer): string
  return ninep.encode(ninep.Rlerror, tag, { ecode })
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

--- Returns the value of `code` in `frame` at `at`, and where the next begins; nil if it is not there.
local function field(code: string, frame: string, at: integer): (ninep.Value, integer) | (nil, integer)
  if at > #frame + 1 then return nil, at end
  local ok, value, after = pcall(string.unpack, "<" .. code, frame, at)
  if not ok or not (after is integer) then return nil, at end
  if value is integer or value is string then return value, after end
  return nil, at
end

--- Returns the integer of `code` in `frame` at `at` and where the next begins; nil if it is not there.
local function int_field(code: string, frame: string, at: integer): (integer, integer) | (nil, integer)
  local value, after = field(code, frame, at)
  if value is integer then return value, after end
  return nil, at
end

--- Returns the qid in `frame` at `at` and where the next begins; nil if it is not there.
local function qid_field(frame: string, at: integer): (ninep.Qid, integer) | (nil, integer)
  local kind, after_kind = int_field("B", frame, at)
  if kind == nil then return nil, at end
  local version, after_version = int_field("I4", frame, after_kind)
  if version == nil then return nil, at end
  local path, after_path = int_field("I8", frame, after_version)
  if path == nil then return nil, at end
  return { type = kind, version = version, path = path }, after_path
end

--- Returns the message in `frame`, a whole message with its size, or nil if it is not one that this module knows.
function ninep.decode(frame: string): ninep.Message?
  local size, after_size = int_field("I4", frame, 1)
  local message_type, after_type = int_field("B", frame, after_size)
  local tag, at = int_field("I2", frame, after_type)
  if size ~= #frame or message_type == nil or tag == nil then return nil end
  local values: mut {ninep.Value} = {}
  local names: mut {string} = {}
  local qids: mut {ninep.Qid} = {}
  if message_type == ninep.Twalk then
    local fid, after_fid = int_field("I4", frame, at)
    local newfid, after_newfid = int_field("I4", frame, after_fid)
    local count, after_count = int_field("I2", frame, after_newfid)
    if fid == nil or newfid == nil or count == nil or count > 16 then return nil end
    values[#values + 1] = fid
    values[#values + 1] = newfid
    at = after_count
    for i = 1, count do
      local name, after_name = field("s2", frame, at)
      if not (name is string) then return nil end
      names[i], at = name, after_name
    end
  elseif message_type == ninep.Rwalk then
    local count, after_count = int_field("I2", frame, at)
    if count == nil then return nil end
    at = after_count
    for i = 1, count do
      local qid, after_qid = qid_field(frame, at)
      if qid == nil then return nil end
      qids[i], at = qid, after_qid
    end
  else
    local each = CODES[message_type]
    if each == nil then return nil end
    for i, code in ipairs(each) do
      local value, after = field(code, frame, at)
      if value == nil then return nil end
      values[i], at = value, after
    end
    -- Linux sends a Tfsync with the flag `datasync`, and older ones without it.
    if message_type == ninep.Tfsync and at + 4 == #frame + 1 then at = at + 4 end
  end
  if at ~= #frame + 1 then return nil end
  local decoded: Decoded = { type = message_type, tag = tag, values = values, names = names, qids = qids }
  return decoded
end

--- Returns the qid in `message`'s values from `at` on: its type, version and path.
function ninep.qid(message: ninep.Message, at: integer): ninep.Qid
  return { type = message:int(at), version = message:int(at + 1), path = message:int(at + 2) }
end

--- Returns what an Rgetattr says of a file.
function ninep.attr(message: ninep.Message): ninep.Attr
  return {
    qid = ninep.qid(message, 2),
    mode = message:int(5),
    nlink = message:int(8),
    size = message:int(10),
    mtime = message:int(15) * 1000000000 + message:int(16),
    ctime = message:int(17) * 1000000000 + message:int(18),
  }
end

--- Returns the entries in the data of an Rreaddir, or nil if the data is not whole entries.
function ninep.entries(data: string): {ninep.Entry}?
  local entries: mut {ninep.Entry} = {}
  local at = 1
  while at <= #data do
    local qid, after_qid = qid_field(data, at)
    if qid == nil then return nil end
    local offset, after_offset = int_field("I8", data, after_qid)
    local entry_type, after_type = int_field("B", data, after_offset)
    if offset == nil or entry_type == nil then return nil end
    local name, after_name = field("s2", data, after_type)
    if not (name is string) then return nil end
    entries[#entries + 1] = { qid = qid, offset = offset, type = entry_type, name = name }
    at = after_name
  end
  return entries
end

--- Returns `entry` as the data of an Rreaddir.
function ninep.entry(entry: ninep.Entry): string
  return string.pack("<BI4I8I8Bs2", entry.qid.type, entry.qid.version, entry.qid.path, entry.offset, entry.type, entry.name)
end

--- Linux's number of each errno, by name.
local LINUX <const>: {string: integer} = {
  EPERM = 1, ENOENT = 2, ESRCH = 3, EINTR = 4, EIO = 5, ENXIO = 6, E2BIG = 7, ENOEXEC = 8, EBADF = 9, ECHILD = 10,
  EAGAIN = 11, ENOMEM = 12, EACCES = 13, EFAULT = 14, EBUSY = 16, EEXIST = 17, EXDEV = 18, ENODEV = 19,
  ENOTDIR = 20, EISDIR = 21, EINVAL = 22, ENFILE = 23, EMFILE = 24, ENOTTY = 25, ETXTBSY = 26, EFBIG = 27,
  ENOSPC = 28, ESPIPE = 29, EROFS = 30, EMLINK = 31, EPIPE = 32, EDOM = 33, ERANGE = 34, EDEADLK = 35,
  ENAMETOOLONG = 36, ENOLCK = 37, ENOSYS = 38, ENOTEMPTY = 39, ELOOP = 40, ENODATA = 61, EPROTO = 71,
  EOVERFLOW = 75, ENOTSOCK = 88, EOPNOTSUPP = 95, ENOTSUP = 95, ECONNREFUSED = 111, ENOTCONN = 107,
  ETIMEDOUT = 110, ESTALE = 116, EDQUOT = 122, ECANCELED = 125,
}

--- This system's number of each errno, by name, made once.
local here_by_name: {string: integer}? = nil

local function here(): {string: integer}
  local known = here_by_name
  if known ~= nil then return known end
  local made: mut {string: integer} = {}
  for number = 1, 255 do
    local name = sys.errno_name(number)
    if name ~= nil and made[name] == nil then made[name] = number end
  end
  -- Some systems name only one of a pair.
  local unsupported = made["ENOTSUP"] or made["EOPNOTSUPP"]
  if unsupported ~= nil then
    made["ENOTSUP"] = made["ENOTSUP"] or unsupported
    made["EOPNOTSUPP"] = made["EOPNOTSUPP"] or unsupported
  end
  here_by_name = made
  return made
end

--- Linux's name of each errno, by number.
local LINUX_NAMES <const>: {integer: string} = (function(): {integer: string}
  local names: mut {integer: string} = {}
  for name, number in pairs(LINUX) do
    if names[number] == nil or name == "EOPNOTSUPP" then names[number] = name end
  end
  return names
end)()

--- Returns Linux's number for this system's errno `errno`; EIO for one that Linux has no name for.
function ninep.to_linux(errno: integer): integer
  local name = sys.errno_name(errno)
  return if name ~= nil then LINUX[name] or 5 else 5 end
end

--- Returns this system's errno for Linux's number `ecode`; EIO for one that this system has no name for.
function ninep.from_linux(ecode: integer): integer
  local name = LINUX_NAMES[ecode]
  return if name ~= nil then here()[name] or 5 else 5 end
end

--- Returns `text` with each backslash and newline escaped, for one line of an attach name.
local function escaped(text: string): string
  return (text:gsub("\\", "\\\\"):gsub("\n", "\\n"))
end

--- Returns `line` with what [`escaped`] did undone.
local function unescaped(line: string): string
  return (line:gsub("\\(.)", function(c: string): string
    return if c == "n" then "\n" else c end
  end))
end

--- Returns the attach name for `kind` ("cosmic.env", "cosmic.stream" or "cosmic.changes"): a line of its kind, a line of
--- the path of a stream, and a line `NAME=VALUE` for each of `env`, in the order of `names`.
function ninep.aname(kind: string, path?: string, names?: {string}, env?: {string: string}): string
  local lines: mut {string} = { kind }
  if path ~= nil then lines[#lines + 1] = escaped(path) end
  for _, name in ipairs(names or {}) do
    lines[#lines + 1] = escaped(name .. "=" .. ((env or {})[name] or ""))
  end
  return table.concat(lines, "\n")
end

--- Returns what the attach name `aname` says.
function ninep.parse_aname(aname: string): ninep.Attach
  local lines: mut {string} = {}
  for line in (aname .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  local kind = lines[1] or ""
  if kind ~= "cosmic.env" and kind ~= "cosmic.stream" and kind ~= "cosmic.changes" then
    return { kind = "", path = nil, env = {} }
  end
  local first = 2
  local path: string? = nil
  if kind == "cosmic.stream" then
    path = unescaped(lines[2] or "/")
    first = 3
  end
  local env: mut {string: string} = {}
  for i = first, #lines do
    local name, value = unescaped(lines[i]!):match("^([^=]*)=(.*)$")
    if name ~= nil then env[name] = value! end
  end
  return { kind = kind, path = path, env = env }
end

return ninep
