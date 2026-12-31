--- Internal: the files of a disk that another program serves at a socket in 9P2000.L ([`./internal/cosmic/ninep.tl`],
--- doc/guides/disk.md), for [`./internal/cosmic/volume_calls.tl`]. [`./internal/cosmic/disk_server.tl`] is one other end;
--- any server of 9P2000.L is another.
---
--- Each process has one session with the server, made at its first question. A question waits for its answer and lets
--- nothing else run meanwhile, as a call of a volume does: so SQLite can ask from within its own calls. When the server
--- goes, a question fails, and the next one connects again; each open file opens again at its next use.
---
--- The number of an open file is that of its node, as for a volume. Under it, the session has a fid for each way that the
--- file was opened, which goes when the last descriptor goes. SQLite's locks are the bytes that SQLite's unix VFS locks,
--- so that any server of POSIX locks keeps them right.
---
--- On a disk whose files are written whole, a temporary file, and a new file whose name begins with `.`, is a draft: it
--- stays in this process, as an editor writes one and renames it over another. A rename onto another name gives the
--- server the whole file at once, as a write of that file, so that the server can refuse it with its words.

local Env = require("cosmic.env")
local MountedFiles = require("internal.cosmic.mounted_files")
local Net = require("cosmic.net")
local Packed = require("internal.cosmic.packed")
local ninep = require("internal.cosmic.ninep")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")

local type Node = MountedFiles.Node
local type Files = MountedFiles.Files
local type Holder = MountedFiles.Holder
local type Message = ninep.Message

--- Errnos that cosmic.sys does not name, the same on Linux and macOS.
local EIO <const>, ENOENT <const>, EXDEV <const> = 5, 2, 18

--- The bytes that SQLite's unix VFS locks in a database.
local PENDING <const> = 0x40000000
local RESERVED <const> = PENDING + 1
local SHARED_FIRST <const> = PENDING + 2
local SHARED_SIZE <const> = 510

--- The owner of the Tgetlock that asks whether any holds RESERVED.
local ASKER <const> = 0x7ffffffe

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- Why a question has no answer.
local GONE <const> = "the program that serves these files has ended"

--- Waits until `fd` can be read, or written when `out`.
local function wait(fd: integer, out: boolean): boolean
  local ready, _, errno = sys.poll({ fd }, { if out then sys.POLLOUT else sys.POLLIN end }, -1)
  return ready ~= nil or errno == sys.EINTR
end

--- Writes all of `data` to `fd`.
local function put(fd: integer, data: string): boolean
  local at = 1
  while at <= #data do
    local wrote, _, errno = sys.write(fd, data, at)
    if wrote ~= nil then
      at = at + wrote
    elseif errno == sys.EAGAIN then
      if not wait(fd, true) then return false end
    elseif errno ~= sys.EINTR then
      return false
    end
  end
  return true
end

--- Reads `count` bytes from `fd`, or nil at its end.
local function take(fd: integer, count: integer): string?
  local parts: mut {string} = {}
  local left = count
  while left > 0 do
    local got, _, errno = sys.read(fd, math.min(left, 1 << 20))
    if got == "" then return nil end
    if got ~= nil then
      parts[#parts + 1] = got
      left = left - #got
    elseif errno == sys.EAGAIN then
      if not wait(fd, false) then return nil end
    elseif errno ~= sys.EINTR then
      return nil
    end
  end
  return table.concat(parts)
end

--- Sends `frame` on `fd` and returns the message that answers it, or nil if none comes.
local function exchange(fd: integer, frame: string): Message?
  if not put(fd, frame) then return nil end
  local head = take(fd, 4)
  if head == nil then return nil end
  local size = string.unpack("<I4", head)
  if not (size is integer) or size < 7 or size > ninep.MOST then return nil end
  local rest = take(fd, size - 4)
  if rest == nil then return nil end
  return ninep.decode(head .. rest)
end

--- Returns the reply `message`, or nil, why and an errno if it is an Rlerror, or not of type `answers`.
local function answered(message: Message?, answers: integer): (Message) | (nil, string, integer)
  if message == nil then return nil, GONE, EIO end
  if message.type == ninep.Rlerror then return nil, refused(ninep.from_linux(message:int(1))) end
  if message.type ~= answers then return nil, refused(EIO) end
  return message
end

--- Agrees on the version on the new connection `fd`, and attaches the fid 0 with `aname`. Closes `fd` if either is
--- refused. Returns the size of a message.
local function attach(fd: integer, aname: string): (integer) | (nil, string, integer)
  local function shut()
    local _, _ = sys.close(fd)
  end
  local version, why, errno = answered(exchange(fd, ninep.encode(ninep.Tversion, ninep.NOTAG, { ninep.MSIZE, ninep.VERSION })), ninep.Rversion)
  if version == nil then
    shut()
    return nil, why, errno
  end
  if version:str(2) ~= ninep.VERSION then
    shut()
    return nil, "the disk does not speak " .. ninep.VERSION, 0
  end
  local attached, attach_why, attach_errno = answered(exchange(fd, ninep.encode(ninep.Tattach, 1,
    { 0, ninep.NOFID, "", aname, sys.geteuid() })), ninep.Rattach)
  if attached == nil then
    shut()
    return nil, attach_why, attach_errno
  end
  return math.min(version:int(1), ninep.MSIZE)
end

--- The address in `served`, as [`remote_files.served`] made it.
local function address_of(served: string): Net.Address
  local fields = Packed.unpack(served)
  if fields[1] == "tcp" then
    return Net.tcp("127.0.0.1", math.tointeger(tonumber(fields[2] or "")) or 0)
  end
  return Net.unix(fields[2] or "")
end

--- A number for the files at `served`, the same in every program.
local function device_of(served: string): integer
  local number = 1
  for i = 1, #served do
    number = (number * 257 + served:byte(i)!) % 0x1fffffffffffff
  end
  return (3 << 60) | number
end

--- Returns the names of the parts of `path`.
local function parts_of(path: string): {string}
  local names: mut {string} = {}
  for name in path:gmatch("[^/]+") do
    names[#names + 1] = name
  end
  return names
end

--- Returns the parent of `path`, and its last name.
local function parent_of(path: string): (string, string)
  local parent, name = path:match("^(.*)/([^/]*)$")
  if parent == nil or parent == "" then return "/", name or path end
  return parent, name!
end

--- Returns the kind of a file in the bits of its mode.
local function kind_of(mode: integer): sys.Kind
  local bits = mode & 0xf000
  if bits == ninep.S_IFDIR then return "dir" end
  if bits == ninep.S_IFLNK then return "link" end
  if bits == ninep.S_IFIFO then return "fifo" end
  return "file"
end

--- Returns Linux's flags of an open as `how` says, without O_TRUNC.
local function flags_of(how: MountedFiles.Opening): integer
  local flags = if how.reads and how.writes then ninep.O_RDWR elseif how.writes then ninep.O_WRONLY else 0 end
  if how.appends then flags = flags | ninep.O_APPEND end
  if not how.waits then flags = flags | ninep.O_NONBLOCK end
  return flags
end

--- Why a call was refused, as [`RemoteFiles.explained`] says.
local record Explained
  why: string
  errno: integer
end

--- A file that stays in this process until a rename gives it a name of the disk: its path, nil once it has none, and
--- the count of its descriptors.
local record Draft
  mut path: string?
  mut text: string
  mut mode: integer
  mut modified: integer
  mut count: integer
end

--- The numbers of drafts begin here, far from those of the server's files.
local DRAFTS <const> = 1 << 62

local function time_now(): integer
  return (assert(sys.clock_gettime(sys.CLOCK_REALTIME)))
end

--- What the session holds of one open file: the count of its descriptors, and a fid for each set of flags that it was
--- opened with, -1 for one that was not opened. A fid can be nil after the session began again.
local record Opened
  mut count: integer
  fids: mut {integer: integer}
  --- Each set of flags that the file was opened with, in this session or one before.
  ways: mut {integer: boolean}
end

local class RemoteFiles is Files
  device: integer
  address: Net.Address
  --- The session: its descriptor and the process that made it.
  mut fd: integer
  mut pid: integer
  mut msize: integer
  mut root: integer
  mut last_fid: integer
  --- The fids of this session that were clunked, for new ones, so that their numbers stay small.
  mut free_fids: mut {integer}
  mut freed: mut {integer: boolean}
  --- The open files, by the number of their node.
  opens: mut {integer: Opened}
  --- The path of each node that was seen, by its number.
  paths: mut {integer: string}
  --- A number for each holder of a flock, which the server knows it by.
  holders: mut {Holder: integer}
  mut last_holder: integer
  --- The level of SQLite's lock of each database, by its node and the descriptor.
  mut levels: mut {integer: mut {integer: integer}}
  --- The holders of a flock of each node, by the node.
  mut flocked: mut {integer: mut {integer: boolean}}
  --- The nodes whose locks went with a session that ended. They are not read or written until they close, as
  --- another program may have the locks now.
  lost: mut {integer: boolean}
  --- The variables whose values the server wants, as its `"cosmic.disk"` said.
  mut variables: mut {string}
  --- Whether the server tells why a write, fsync, clunk or rename failed, as its `"cosmic.disk"` said.
  mut explains: boolean
  --- The drafts, by their numbers.
  drafts: mut {integer: Draft}
  mut last_draft: integer

  --- The number of the draft at `path`, or nil.
  function draft_at(self, path: string): integer?
    for id, draft in pairs(self.drafts) do
      if draft.path == path then return id end
    end
    return nil
  end

  function draft_node(self, id: integer): Node
    local draft = self.drafts[id]!
    return { id = id, path = draft.path, kind = "file", mode = draft.mode, size = #draft.text, modified = draft.modified,
      changed = draft.modified, target = "", live = false }
  end

  --- Whether a new file at `path` is a draft: a file whose name begins with `.`, on a disk whose files are written whole.
  function drafts_it(self, path: string): boolean
    local made, _, _ = self:session()
    local _, name = parent_of(path)
    return made ~= nil and self.whole == true and name:sub(1, 1) == "."
  end

  --- Makes a draft at `path`, in a directory of the disk.
  function new_draft(self, path: string, mode: integer): (Node) | (nil, string, integer)
    if self:draft_at(path) ~= nil then return nil, refused(sys.EEXIST) end
    local there, why, errno = self:find(path)
    if there ~= nil then return nil, refused(sys.EEXIST) end
    if errno ~= ENOENT then return nil, why, errno end
    local parent, _ = parent_of(path)
    local folder, folder_why, folder_errno = self:find(parent)
    if folder == nil then return nil, folder_why, folder_errno end
    if folder.kind ~= "dir" then return nil, refused(sys.ENOTDIR) end
    self.last_draft = self.last_draft + 1
    local id = DRAFTS + self.last_draft
    self.drafts[id] = { path = path, text = "", mode = mode, modified = time_now(), count = 0 }
    return self:draft_node(id)
  end

  --- Lets go of the draft `id` where it has neither a name nor a descriptor.
  function drop_draft(self, id: integer)
    local draft = self.drafts[id]
    if draft ~= nil and draft.path == nil and draft.count <= 0 then self.drafts[id] = nil end
  end

  --- Gives the server `text` as the whole file at `path`: a new file, or the one there, emptied, unless `new`. The words
  --- of a failure are the server's, where it tells them.
  function write_whole(self, path: string, text: string, mode: integer, new: boolean): (true) | (false, string, integer)
    local made_it = false
    --- Where the write fails, a file that it made goes again, as a rename that fails leaves nothing.
    local function failed(why: string, errno: integer): (false, string, integer)
      if made_it then local _, _, _ = self:unlink(path) end
      return false, why, errno
    end
    local fid, why, errno = self:walk(path)
    if fid ~= nil and new then
      self:clunk(fid)
      return false, refused(sys.EEXIST)
    end
    if fid ~= nil then
      local opened, open_why, open_errno = self:call(ninep.Tlopen, { fid, ninep.O_WRONLY | ninep.O_TRUNC })
      if opened == nil then
        self:clunk(fid)
        return false, open_why, open_errno
      end
    else
      if errno ~= ENOENT then return false, why, errno end
      local parent, name = parent_of(path)
      local folder, folder_why, folder_errno = self:walk(parent)
      if folder == nil then return false, folder_why, folder_errno end
      local made, made_why, made_errno = self:call(ninep.Tlcreate,
        { folder, name, ninep.O_WRONLY | ninep.O_CREAT | ninep.O_EXCL, mode, sys.getegid() })
      if made == nil then
        self:clunk(folder)
        return false, made_why, made_errno
      end
      -- The fid is the new file's now.
      fid, made_it = folder, true
    end
    local from = 1
    while from <= #text do
      local piece = text:sub(from, from + self.msize - ninep.HEAD - 1)
      local reply, write_why, write_errno = self:call(ninep.Twrite, { fid!, from - 1, piece })
      if reply == nil then
        local said = self:explained(write_why, write_errno)
        self:clunk(fid!)
        return failed(said.why, said.errno)
      end
      local wrote = reply:int(1)
      if wrote <= 0 then
        self:clunk(fid!)
        return failed(refused(EIO))
      end
      from = from + wrote
    end
    -- The server keeps the file at its clunk, and can refuse it there.
    local clunked, clunk_why, clunk_errno = self:done(ninep.Tclunk, { fid! })
    if self.fd >= 0 then self:reuse(fid!) end
    if not clunked then
      local said = self:explained(clunk_why, clunk_errno)
      return failed(said.why, said.errno)
    end
    return true
  end

  function close_session(self)
    if self.fd >= 0 and self.pid == sys.getpid() then local _, _ = sys.close(self.fd) end
    self.fd, self.pid = -1, 0
    for id in pairs(self.levels) do
      self.lost[id] = true
    end
    for id in pairs(self.flocked) do
      self.lost[id] = true
    end
    self.levels, self.flocked = {}, {}
    for _, open in pairs(self.opens) do
      for flags in pairs(open.fids) do
        open.fids[flags] = nil
      end
    end
  end

  function disconnect(self)
    self:close_session()
  end

  --- The descriptor of a new connection, which waits for each read and write.
  function dial(self): (integer) | (nil, string, integer)
    local conn, why = Net.connect(self.address)
    if conn == nil then
      if why.kind == "cancelled" then return nil, refused(sys.EINTR) end
      return nil, GONE, EIO
    end
    local fd, dup_why, dup_errno = sys.dup(conn.fd)
    local _, _ = conn:close()
    if fd == nil then return nil, dup_why, dup_errno end
    if not Wasm.here then local _, _, _ = sys.set_nonblocking(fd, false) end
    return fd
  end

  --- Sends the message of `kind` with `values` and returns its reply of type `kind + 1`.
  function call(self, kind: integer, values: {ninep.Value}): (Message) | (nil, string, integer)
    local made, why, errno = self:session()
    if made == nil then return nil, why, errno end
    local reply = exchange(self.fd, ninep.encode(kind, 1, values))
    if reply == nil then
      self:close_session()
      return nil, GONE, EIO
    end
    return answered(reply, kind + 1)
  end

  function done(self, kind: integer, values: {ninep.Value}): (true) | (false, string, integer)
    local reply, why, errno = self:call(kind, values)
    if reply == nil then return false, why, errno end
    return true
  end

  --- Returns why the last write, fsync, clunk or rename was refused with `errno`: the words of a failure with no errno,
  --- if the server tells them, and errno 0; or `why` and `errno`.
  function explained(self, why: string, errno: integer): Explained
    local plain: Explained = { why = why, errno = errno }
    if not self.explains or errno ~= EIO or self.fd < 0 then return plain end
    local about = self:new_fid()
    local told = exchange(self.fd, ninep.encode(ninep.Txattrwalk, 1, { self.root, about, "cosmic.error" }))
    if told == nil or told.type ~= ninep.Rxattrwalk then return plain end
    local text = exchange(self.fd, ninep.encode(ninep.Tread, 1, { about, 0, told:int(1) }))
    local _ = exchange(self.fd, ninep.encode(ninep.Tclunk, 1, { about }))
    self:reuse(about)
    if text == nil or text.type ~= ninep.Rread or text:str(1) == "" then return plain end
    return { why = text:str(1), errno = 0 }
  end

  function new_fid(self): integer
    local fid = table.remove(self.free_fids)
    if fid ~= nil then
      self.freed[fid] = nil
      return fid
    end
    self.last_fid = self.last_fid + 1
    return self.last_fid
  end

  --- Gives the number `fid`, which no fid of this session has now, to a new one. A number that this session did not
  --- give, as one of a session before, is not taken.
  function reuse(self, fid: integer)
    if fid > 0 and fid <= self.last_fid and self.freed[fid] == nil then
      self.freed[fid] = true
      self.free_fids[#self.free_fids + 1] = fid
    end
  end

  function clunk(self, fid: integer)
    if fid >= 0 and self.fd >= 0 and self.pid == sys.getpid() then
      local _, _ = self:done(ninep.Tclunk, { fid })
      -- A clunk that fails takes the fid all the same.
      if self.fd >= 0 then self:reuse(fid) end
    end
  end

  --- Makes the session of this process, if there is none.
  function session(self): (true) | (nil, string, integer)
    if self.fd >= 0 and self.pid == sys.getpid() then return true end
    self:close_session()
    local fd, why, errno = self:dial()
    if fd == nil then return nil, why, errno end
    -- Another question of this process made one while this one waited for its connection.
    if self.fd >= 0 then
      local _, _ = sys.close(fd)
      return true
    end
    local msize, unattached, unattached_errno = attach(fd, "")
    if msize == nil then return nil, unattached, unattached_errno end
    self.fd, self.pid, self.msize, self.root, self.last_fid, self.free_fids, self.freed = fd, sys.getpid(), msize, 0, 0, {}, {}
    -- What the server tells of itself, if it is one of cosmic.
    self.whole, self.variables, self.explains = false, {}, false
    local about = self:new_fid()
    local told, _, _ = answered(exchange(fd, ninep.encode(ninep.Txattrwalk, 1, { 0, about, "cosmic.disk" })), ninep.Rxattrwalk)
    if told ~= nil then
      local text, _, _ = answered(exchange(fd, ninep.encode(ninep.Tread, 1, { about, 0, told:int(1) })), ninep.Rread)
      local _ = exchange(fd, ninep.encode(ninep.Tclunk, 1, { about }))
      self:reuse(about)
      for line in ((if text ~= nil then text:str(1) else "" end) .. "\n"):gmatch("([^\n]*)\n") do
        if line == "whole" then self.whole = true end
        if line == "error" then self.explains = true end
        local name = line:match("^env (.+)$")
        if name ~= nil then self.variables[#self.variables + 1] = name end
      end
    end
    if #self.variables > 0 then
      local env: mut {string: string} = {}
      for _, name in ipairs(self.variables) do
        env[name] = Env.get(name) or ""
      end
      local root = self:new_fid()
      local attached, _, _ = answered(exchange(fd, ninep.encode(ninep.Tattach, 1,
        { root, ninep.NOFID, "", ninep.aname("cosmic.env", nil, self.variables, env), sys.geteuid() })), ninep.Rattach)
      if attached == nil then
        self:close_session()
        return nil, GONE, EIO
      end
      local _ = exchange(fd, ninep.encode(ninep.Tclunk, 1, { 0 }))
      self.root = root
    end
    return true
  end

  --- Returns a new fid of the file at `path`.
  function walk(self, path: string): (integer) | (nil, string, integer)
    local made, why, errno = self:session()
    if made == nil then return nil, why, errno end
    local names = parts_of(path)
    local fid = self:new_fid()
    local from = self.root
    local at = 1
    repeat
      local some: mut {string} = {}
      for i = at, math.min(at + 15, #names) do
        some[#some + 1] = names[i]!
      end
      local reply = exchange(self.fd, ninep.walk(1, from, fid, some))
      if reply == nil then
        self:close_session()
        return nil, GONE, EIO
      end
      local walked, walk_why, walk_errno = answered(reply, ninep.Rwalk)
      if walked == nil or #walked.qids < #some then
        if from == fid then self:clunk(fid) else self:reuse(fid) end
        if walked == nil then return nil, walk_why, walk_errno end
        return nil, refused(ENOENT)
      end
      from, at = fid, at + #some
    until at > #names
    return fid
  end

  --- Returns the node of `fid`, which is at `path`.
  function node_of(self, fid: integer, path?: string): (Node) | (nil, string, integer)
    local reply, why, errno = self:call(ninep.Tgetattr, { fid, ninep.GETATTR_ALL })
    if reply == nil then return nil, why, errno end
    local attr = ninep.attr(reply)
    local kind = kind_of(attr.mode)
    local target = ""
    if kind == "link" then
      local link, _, _ = self:call(ninep.Treadlink, { fid })
      if link ~= nil then target = link:str(1) end
    end
    local named = if attr.nlink == 0 and kind ~= "dir" then nil else path or self.paths[attr.qid.path] end
    if named ~= nil then self.paths[attr.qid.path] = named end
    return {
      id = attr.qid.path, path = named, kind = kind, mode = attr.mode & 0xfff, size = attr.size,
      modified = attr.mtime, changed = attr.ctime, target = target, live = false,
    }
  end

  --- Returns a fid of the open file `id` that was opened with flags that `fits` takes, opening it again if the session
  --- began again since; nil if none was.
  function fid_of(self, id: integer, fits: function(flags: integer): boolean): integer?
    local open = self.opens[id]
    if open == nil then return nil end
    for flags in pairs(open.ways) do
      if fits(flags) then
        local fid = open.fids[flags]
        if fid ~= nil then return fid end
        local path = self.paths[id]
        if path == nil then return nil end
        local again, _, _ = self:walk(path)
        if again == nil then return nil end
        local reopened, _reopen_why, _reopen_errno: Message?, string?, integer? = nil, nil, nil
        if flags >= 0 then
          reopened, _reopen_why, _reopen_errno = self:call(ninep.Tlopen, { again, flags })
        end
        if flags >= 0 and reopened == nil then
          self:clunk(again)
          return nil
        end
        open.fids[flags] = again
        return again
      end
    end
    return nil
  end

  function reading(self, id: integer): integer?
    return self:fid_of(id, function(flags: integer): boolean
      return flags >= 0 and (flags & 3) ~= ninep.O_WRONLY
    end)
  end

  function writing(self, id: integer, appends: boolean): integer?
    return self:fid_of(id, function(flags: integer): boolean
      return flags >= 0 and (flags & 3) ~= 0 and ((flags & ninep.O_APPEND) ~= 0) == appends
    end)
  end

  function any(self, id: integer): integer?
    return self:fid_of(id, function(_: integer): boolean return true end)
  end

  --- Runs `does` with a fid of the file `id`: one that is open, or one walked to its path for the time.
  function with_fid(self, id: integer, does: function(fid: integer): (true) | (false, string, integer)): (true) | (false, string, integer)
    local fid = self:any(id)
    if fid ~= nil then return does(fid) end
    local path = self.paths[id]
    if path == nil then return false, refused(ENOENT) end
    local walked, why, errno = self:walk(path)
    if walked == nil then return false, why, errno end
    local done, done_why, done_errno = does(walked)
    self:clunk(walked)
    if not done then return false, done_why, done_errno end
    return true
  end

  function find(self, path: string): (Node) | (nil, string, integer)
    local draft = self:draft_at(path)
    if draft ~= nil then return self:draft_node(draft) end
    local fid, why, errno = self:walk(path)
    if fid == nil then return nil, why, errno end
    local node, node_why, node_errno = self:node_of(fid, path)
    self:clunk(fid)
    if node == nil then return nil, node_why, node_errno end
    return node
  end

  function held(self, id: integer): (Node) | (nil, string, integer)
    if self.drafts[id] ~= nil then return self:draft_node(id) end
    local fid = self:any(id)
    if fid ~= nil then return self:node_of(fid) end
    local path = self.paths[id]
    if path == nil then return nil, refused(ENOENT) end
    return self:find(path)
  end

  function stat(self, node: Node): sys.Stat
    local kind_bits = if node.kind == "dir" then 0x4000 elseif node.kind == "fifo" then 0x1000
      elseif node.kind == "link" then 0xa000 else 0x8000 end
    local modified, changed = node.modified, node.changed
    return {
      size = node.size,
      mode = kind_bits | node.mode,
      kind = node.kind,
      mtime = modified // 1000000000,
      mtime_ns = modified % 1000000000,
      atime = modified // 1000000000,
      atime_ns = modified % 1000000000,
      ctime = changed // 1000000000,
      ctime_ns = changed % 1000000000,
      ino = node.id,
      dev = self.device,
      nlink = if node.path == nil then 0 else 1 end,
      uid = sys.geteuid(),
      gid = sys.getegid(),
    }
  end

  function list(self, path: string): (mut {string: sys.Kind}) | (nil, string, integer)
    local fid, why, errno = self:walk(path)
    if fid == nil then return nil, why, errno end
    local opened, open_why, open_errno = self:call(ninep.Tlopen, { fid, ninep.O_DIRECTORY })
    if opened == nil then
      self:clunk(fid)
      return nil, open_why, open_errno
    end
    local names: mut {string: sys.Kind} = {}
    local offset = 0
    while true do
      local reply, read_why, read_errno = self:call(ninep.Treaddir, { fid, offset, self.msize - ninep.HEAD })
      if reply == nil then
        self:clunk(fid)
        return nil, read_why, read_errno
      end
      local entries = ninep.entries(reply:str(1))
      if entries == nil or #entries == 0 then break end
      for _, entry in ipairs(entries) do
        if entry.name ~= "." and entry.name ~= ".." then
          names[entry.name] = if entry.type == ninep.DT_DIR then "dir" elseif entry.type == ninep.DT_LNK then "link"
            elseif entry.type == ninep.DT_FIFO then "fifo" else "file" end
        end
        offset = entry.offset
      end
    end
    self:clunk(fid)
    for _, draft in pairs(self.drafts) do
      local at = draft.path
      if at ~= nil then
        local parent, name = parent_of(at)
        if parent == path or parent == path:gsub("/$", "") then names[name] = "file" end
      end
    end
    return names
  end

  function make(self, path: string, kind: sys.Kind, mode: integer, target?: string): (Node) | (nil, string, integer)
    if kind == "file" and self:drafts_it(path) then return self:new_draft(path, mode) end
    local parent, name = parent_of(path)
    local fid, why, errno = self:walk(parent)
    if fid == nil then return nil, why, errno end
    if kind == "file" then
      local made, made_why, made_errno = self:call(ninep.Tlcreate, { fid, name, ninep.O_RDWR | ninep.O_CREAT | ninep.O_EXCL, mode, sys.getegid() })
      if made == nil then
        self:clunk(fid)
        return nil, made_why, made_errno
      end
      -- The fid is the new file's now.
      local node, node_why, node_errno = self:node_of(fid, path)
      self:clunk(fid)
      if node == nil then return nil, node_why, node_errno end
      return node
    end
    local asks: integer = ninep.Tmknod
    local values: {ninep.Value} = { fid, name, mode | ninep.S_IFIFO, 0, 0, sys.getegid() }
    if kind == "dir" then
      asks, values = ninep.Tmkdir, { fid, name, mode, sys.getegid() }
    elseif kind == "link" then
      asks, values = ninep.Tsymlink, { fid, name, target or "", sys.getegid() }
    end
    local made, made_why, made_errno = self:call(asks, values)
    self:clunk(fid)
    if made == nil then return nil, made_why, made_errno end
    return self:find(path)
  end

  function make_temporary(self, path: string, mode: integer): (Node) | (nil, string, integer)
    local made, why, errno = self:session()
    if made == nil then return nil, why, errno end
    if self.whole == true then return self:new_draft(path, mode) end
    return self:make(path, "file", mode)
  end

  function open(self, node: Node, how: MountedFiles.Opening): (integer) | (nil, string, integer)
    local draft = self.drafts[node.id]
    if draft ~= nil then
      if how.empties then draft.text = "" end
      return node.id
    end
    local path = node.path or self.paths[node.id]
    if path == nil then return nil, refused(ENOENT) end
    self.paths[node.id] = path
    local open = self.opens[node.id] or { count = 0, fids = {}, ways = {} }
    self.opens[node.id] = open
    -- A file opened neither to read nor to write is only held.
    local flags = if how.reads or how.writes then flags_of(how) else -1 end
    if open.fids[flags] ~= nil and not how.empties then return node.id end
    local fid, why, errno = self:walk(path)
    if fid == nil then return nil, why, errno end
    if flags >= 0 then
      local opened, open_why, open_errno = self:call(ninep.Tlopen, { fid, flags | (if how.empties then ninep.O_TRUNC else 0 end) })
      if opened == nil then
        self:clunk(fid)
        return nil, open_why, open_errno
      end
    end
    local before = open.fids[flags]
    if before ~= nil then self:clunk(before) end
    open.fids[flags], open.ways[flags] = fid, true
    return node.id
  end

  --- Returns a new connection to the disk that is raw bytes after its attach with `aname`, and does not wait.
  function raw(self, aname: string, waits: boolean): (integer) | (nil, string, integer)
    local fd, why, errno = self:dial()
    if fd == nil then return nil, why, errno end
    local attached, attach_why, attach_errno = attach(fd, aname)
    if attached == nil then return nil, attach_why, attach_errno end
    if not waits then local _, _, _ = sys.set_nonblocking(fd, true) end
    return fd
  end

  function connect(self, node: Node, how: MountedFiles.Opening): (integer) | (nil, string, integer)
    if how.writes then return nil, refused(sys.EACCES) end
    -- The session says which variables the server wants.
    local _, _, _ = self:session()
    local env: mut {string: string} = {}
    for _, name in ipairs(self.variables) do
      env[name] = Env.get(name) or ""
    end
    -- The descriptor alone goes on, as one of a named pipe would: its reads wait, unless it was opened not to.
    return self:raw(ninep.aname("cosmic.stream", node.path or "/", self.variables, env), how.waits)
  end

  function changes(self): (integer) | (nil, string, integer)
    return self:raw(ninep.aname("cosmic.changes"), false)
  end

  function count(self, id: integer, by: integer): (true) | (false, string, integer)
    local draft = self.drafts[id]
    if draft ~= nil then
      draft.count = draft.count + by
      self:drop_draft(id)
      return true
    end
    local open = self.opens[id] or { count = 0, fids = {}, ways = {} }
    self.opens[id] = open
    open.count = open.count + by
    if open.count > 0 then return true end
    self.opens[id] = nil
    self.lost[id] = nil
    -- The last write of a file that is written whole can fail at its clunk.
    local failed: string? = nil
    local failed_errno = 0
    for _, fid in pairs(open.fids) do
      if fid >= 0 and self.fd >= 0 and self.pid == sys.getpid() then
        local clunked, why, errno = self:done(ninep.Tclunk, { fid })
        if self.fd >= 0 then self:reuse(fid) end
        if not clunked and failed == nil then
          local said = self:explained(why, errno)
          failed, failed_errno = said.why, said.errno
        end
      end
    end
    if failed ~= nil then return false, failed, failed_errno end
    return true
  end

  function settle(self, id: integer): (true) | (false, string, integer)
    if self.drafts[id] ~= nil then return true end
    if self.lost[id] == true then return false, refused(EIO) end
    local fid = self:writing(id, false) or self:writing(id, true)
    if fid == nil then return true end
    local settled, why, errno = self:done(ninep.Tfsync, { fid })
    if not settled then
      local said = self:explained(why, errno)
      return false, said.why, said.errno
    end
    return true
  end

  function unlink(self, path: string): (true) | (false, string, integer)
    local draft = self:draft_at(path)
    if draft ~= nil then
      self.drafts[draft]!.path = nil
      self:drop_draft(draft)
      return true
    end
    local parent, name = parent_of(path)
    local fid, why, errno = self:walk(parent)
    if fid == nil then return false, why, errno end
    local done, done_why, done_errno = self:done(ninep.Tunlinkat, { fid, name, 0 })
    self:clunk(fid)
    if not done then return false, done_why, done_errno end
    return true
  end

  function rmdir(self, path: string): (true) | (false, string, integer)
    local parent, name = parent_of(path)
    local fid, why, errno = self:walk(parent)
    if fid == nil then return false, why, errno end
    local done, done_why, done_errno = self:done(ninep.Tunlinkat, { fid, name, ninep.AT_REMOVEDIR })
    self:clunk(fid)
    if not done then return false, done_why, done_errno end
    return true
  end

  function remove_tree(self, path: string): (true) | (false, string, integer)
    local node, why, errno = self:find(path)
    if node == nil then return false, why, errno end
    if node.kind ~= "dir" then return self:unlink(path) end
    local names, list_why, list_errno = self:list(path)
    if names == nil then return false, list_why, list_errno end
    for name in pairs(names) do
      local done, done_why, done_errno = self:remove_tree(path .. "/" .. name)
      if not done then return false, done_why, done_errno end
    end
    if path == "/" then return true end
    return self:rmdir(path)
  end

  function rename(self, from: string, to: string, new: boolean, also?: MountedFiles.Move): (true) | (false, string, integer)
    -- 9P has no rename of two files in one change.
    if also ~= nil then return false, refused(EXDEV) end
    local moving, over = self:draft_at(from), self:draft_at(to)
    if over ~= nil and new then return false, refused(sys.EEXIST) end
    if moving ~= nil then
      local draft = self.drafts[moving]!
      if moving == over then return true end
      local _, name = parent_of(to)
      local there: integer? = nil
      if over == nil and name:sub(1, 1) == "." then
        local walked, _, _ = self:walk(to)
        there = walked
      end
      if there ~= nil then self:clunk(there) end
      if over == nil and (name:sub(1, 1) ~= "." or there ~= nil) then
        local wrote, why, errno = self:write_whole(to, draft.text, draft.mode, new)
        if not wrote then return false, why, errno end
      elseif over ~= nil then
        self.drafts[over]!.path = nil
        self:drop_draft(over)
        draft.path = to
        return true
      else
        draft.path = to
        return true
      end
      draft.path = nil
      self:drop_draft(moving)
      return true
    end
    if over ~= nil then
      -- A file of the server takes the place of a draft.
      self.drafts[over]!.path = nil
      self:drop_draft(over)
    end
    -- TODO: refuse what is at `to` in the rename itself, once 9P2000.L has a Trenameat with flags; another program can
    -- make it between the two.
    local there, _there_why, _there_errno: Node?, string?, integer? = nil, nil, nil
    if new then there, _there_why, _there_errno = self:find(to) end
    if there ~= nil then return false, refused(sys.EEXIST) end
    local from_parent, from_name = parent_of(from)
    local to_parent, to_name = parent_of(to)
    local old, why, errno = self:walk(from_parent)
    if old == nil then return false, why, errno end
    local into, into_why, into_errno = self:walk(to_parent)
    if into == nil then
      self:clunk(old)
      return false, into_why, into_errno
    end
    local done, done_why, done_errno = self:done(ninep.Trenameat, { old, from_name, into, to_name })
    self:clunk(old)
    self:clunk(into)
    if not done then
      local said = self:explained(done_why, done_errno)
      return false, said.why, said.errno
    end
    for id, path in pairs(self.paths) do
      if path == from then
        self.paths[id] = to
      elseif path:sub(1, #from + 1) == from .. "/" then
        self.paths[id] = to .. path:sub(#from + 1)
      end
    end
    return true
  end

  function set(self, id: integer, mode: integer?, modified: integer?): (true) | (false, string, integer)
    local draft = self.drafts[id]
    if draft ~= nil then
      draft.mode, draft.modified = mode or draft.mode, modified or draft.modified
      return true
    end
    local valid = (if mode ~= nil then ninep.SET_MODE else 0 end) |
      (if modified ~= nil then ninep.SET_MTIME | ninep.SET_MTIME_SET else 0 end)
    local at = modified or 0
    return self:with_fid(id, function(fid: integer): (true) | (false, string, integer)
      return self:done(ninep.Tsetattr, { fid, valid, mode or 0, 0, 0, 0, 0, 0, at // 1000000000, at % 1000000000 })
    end)
  end

  function read(self, id: integer, at: integer, count: integer): (string) | (nil, string, integer)
    local draft = self.drafts[id]
    if draft ~= nil then return draft.text:sub(at + 1, at + count) end
    if self.lost[id] == true then return nil, refused(EIO) end
    local fid = self:reading(id)
    if fid == nil then return nil, refused(sys.EBADF) end
    local parts: mut {string} = {}
    local from, left = at, count
    while left > 0 do
      local reply, why, errno = self:call(ninep.Tread, { fid, from, math.min(left, self.msize - ninep.HEAD) })
      if reply == nil then return nil, why, errno end
      local got = reply:str(1)
      parts[#parts + 1] = got
      if got == "" then break end
      from, left = from + #got, left - #got
    end
    return table.concat(parts)
  end

  function copy(self, id: integer, to: integer): (true) | (nil, string, integer)
    local draft = self.drafts[id]
    if draft ~= nil then
      if not put(to, draft.text) then return nil, refused(EIO) end
      return true
    end
    local fid = self:reading(id)
    local walked: integer? = nil
    if fid == nil then
      local path = self.paths[id]
      if path == nil then return nil, refused(ENOENT) end
      local one, why, errno = self:walk(path)
      if one == nil then return nil, why, errno end
      walked = one
      local opened, open_why, open_errno = self:call(ninep.Tlopen, { one, 0 })
      if opened == nil then
        self:clunk(one)
        return nil, open_why, open_errno
      end
      fid = one
    end
    local at = 0
    local result, why, errno: boolean, string, integer = true, "", 0
    while true do
      local reply, read_why, read_errno = self:call(ninep.Tread, { fid!, at, self.msize - ninep.HEAD })
      if reply == nil then
        result, why, errno = false, read_why, read_errno
        break
      end
      local got = reply:str(1)
      if got == "" then break end
      if not put(to, got) then
        result, why, errno = false, refused(EIO)
        break
      end
      at = at + #got
    end
    if walked ~= nil then self:clunk(walked) end
    if not result then return nil, why, errno end
    return true
  end

  function write(self, id: integer, at: integer?, data: string): (integer) | (nil, string, integer)
    local draft = self.drafts[id]
    if draft ~= nil then
      local where = at or #draft.text
      local text = draft.text .. ("\0"):rep(where - #draft.text)
      draft.text, draft.modified = text:sub(1, where) .. data .. text:sub(where + #data + 1), time_now()
      return where + #data
    end
    if self.lost[id] == true then return nil, refused(EIO) end
    local fid = if at == nil then self:writing(id, true) else nil end
    local where = at
    if fid == nil then
      fid = self:writing(id, false) or self:writing(id, true)
      if fid == nil then return nil, refused(sys.EBADF) end
      if where == nil then
        local node, why, errno = self:node_of(fid)
        if node == nil then return nil, why, errno end
        where = node.size
      end
    end
    local from = 1
    repeat
      local piece = data:sub(from, from + self.msize - ninep.HEAD - 1)
      local reply, why, errno = self:call(ninep.Twrite, { fid!, if where ~= nil then where + from - 1 else 0 end, piece })
      if reply == nil then
        local said = self:explained(why, errno)
        return nil, said.why, said.errno
      end
      local wrote = reply:int(1)
      if wrote <= 0 and #piece > 0 then return nil, refused(EIO) end
      from = from + wrote
    until from > #data
    if where ~= nil then return where + #data end
    local node, why, errno = self:node_of(fid!)
    if node == nil then return nil, why, errno end
    return node.size
  end

  function resize(self, id: integer, size: integer): (true) | (false, string, integer)
    local draft = self.drafts[id]
    if draft ~= nil then
      draft.text, draft.modified = draft.text:sub(1, size) .. ("\0"):rep(size - #draft.text), time_now()
      return true
    end
    if self.lost[id] == true then return false, refused(EIO) end
    return self:with_fid(id, function(fid: integer): (true) | (false, string, integer)
      return self:done(ninep.Tsetattr, { fid, ninep.SET_SIZE, 0, 0, 0, size, 0, 0, 0, 0 })
    end)
  end

  --- Returns what stands for the file at `path`, and for what a directory holds when `whole`.
  function state_of(self, fid: integer, path: string, whole: boolean): string?
    local reply, _, _ = self:call(ninep.Tgetattr, { fid, ninep.GETATTR_ALL })
    if reply == nil then return nil end
    local attr = ninep.attr(reply)
    local parts: mut {string} = { ("%d %d %d %d %d"):format(attr.mode, attr.size, attr.mtime, attr.ctime, attr.qid.version) }
    if whole and kind_of(attr.mode) == "dir" then
      local listed, _, _ = self:list(path)
      local names = listed or {}
      local sorted: mut {string} = {}
      for name in pairs(names) do
        sorted[#sorted + 1] = name
      end
      table.sort(sorted)
      for _, name in ipairs(sorted) do
        local child, _, _ = self:walk((if path == "/" then "" else path end) .. "/" .. name)
        local state = if child ~= nil then self:state_of(child, path .. "/" .. name, false) else nil end
        if child ~= nil then self:clunk(child) end
        parts[#parts + 1] = name .. "\0" .. (state or "")
      end
    end
    return table.concat(parts, "\n")
  end

  function marks(self, ids: {integer: boolean}): ({integer: MountedFiles.Mark}) | (nil, string, integer)
    local made, why, errno = self:session()
    if made == nil then return nil, why, errno end
    local marks: mut {integer: MountedFiles.Mark} = {}
    for id, whole in pairs(ids) do
      local draft = self.drafts[id]
      if draft ~= nil then
        marks[id] = { name = draft.path or "", state = ("%d %d"):format(#draft.text, draft.modified) }
        continue
      end
      local path = self.paths[id]
      local mark: MountedFiles.Mark = { name = "", state = "" }
      local fid, _walk_why, _walk_errno: integer?, string?, integer? = nil, nil, nil
      if path ~= nil then fid, _walk_why, _walk_errno = self:walk(path) end
      if fid ~= nil then
        local node, _, _ = self:node_of(fid, path)
        -- Another file at the path is not the one that was watched.
        if node ~= nil and node.id == id then
          mark = { name = path!, state = self:state_of(fid, path!, whole) or "" }
        end
        self:clunk(fid)
      end
      marks[id] = mark
    end
    return marks
  end

  function try_lock(self, id: integer, owner: Holder, how: string): (boolean) | (nil, string, integer)
    -- Nobody but this process has a draft.
    if self.drafts[id] ~= nil then return true end
    if self.lost[id] == true then
      if how == "unlock" then return true end
      return nil, refused(EIO)
    end
    local number = self.holders[owner]
    if number == nil then
      if how == "unlock" then return true end
      self.last_holder = self.last_holder + 1
      number = self.last_holder
      self.holders[owner] = number
    end
    -- A file that was opened only to be held, such as a directory, has no fid that is open.
    local fid = self:any(id)
    if fid == nil then return nil, refused(sys.EBADF) end
    local kind = if how == "shared" then ninep.RDLCK elseif how == "exclusive" then ninep.WRLCK else ninep.UNLCK end
    local reply, why, errno = self:call(ninep.Tlock, { fid, kind, 0, 0, 0, number, "cosmic" })
    if reply == nil then return nil, why, errno end
    local status = reply:int(1)
    if status == ninep.LOCK_BLOCKED then return false end
    if status ~= ninep.LOCK_SUCCESS then return nil, refused(EIO) end
    local holders = self.flocked[id] or {}
    if how == "unlock" then
      holders[number] = nil
    else
      holders[number] = true
    end
    self.flocked[id] = holders
    if next(holders) == nil then self.flocked[id] = nil end
    return true
  end

  function lock(self, id: integer, owner: Holder, how: string): boolean
    local got, _, _ = self:try_lock(id, owner, how)
    return got == true
  end

  --- Returns whether the bytes from `start`, `length` long, get the lock `kind` for the descriptor `fd`.
  function lock_bytes(self, fid: integer, fd: integer, kind: integer, start: integer, length: integer): boolean
    local reply, _, _ = self:call(ninep.Tlock, { fid, kind, 0, start, length, 0x40000000 | (fd & 0x3fffffff), "cosmic" })
    return reply ~= nil and reply:int(1) == ninep.LOCK_SUCCESS
  end

  --- Takes SQLite's lock `level` on the database `id` for the descriptor `fd`, or goes down to it, by the bytes that
  --- SQLite's unix VFS locks.
  function lock_database(self, id: integer, fd: integer, level: integer): boolean
    if self.drafts[id] ~= nil then return true end
    if self.lost[id] == true then return level == 0 end
    local fid = self:any(id)
    if fid == nil then return false end
    local levels = self.levels[id] or {}
    self.levels[id] = levels
    local now = levels[fd] or 0
    local function become(to: integer): boolean
      if to > 0 then levels[fd] = to else levels[fd] = nil end
      if next(levels) == nil then self.levels[id] = nil end
      return true
    end
    if level == now then return true end
    if level == 0 then
      local _ = self:lock_bytes(fid, fd, ninep.UNLCK, PENDING, 2 + SHARED_SIZE)
      return become(0)
    end
    if level == 1 then
      if now == 0 then
        if not self:lock_bytes(fid, fd, ninep.RDLCK, PENDING, 1) then return false end
        local got = self:lock_bytes(fid, fd, ninep.RDLCK, SHARED_FIRST, SHARED_SIZE)
        local _ = self:lock_bytes(fid, fd, ninep.UNLCK, PENDING, 1)
        if not got then return false end
        return become(1)
      end
      local _ = self:lock_bytes(fid, fd, ninep.RDLCK, SHARED_FIRST, SHARED_SIZE)
      local _ = self:lock_bytes(fid, fd, ninep.UNLCK, PENDING, 2)
      return become(1)
    end
    if level == 2 then
      if not self:lock_bytes(fid, fd, ninep.WRLCK, RESERVED, 1) then return false end
      return become(2)
    end
    if now < 3 then
      if not self:lock_bytes(fid, fd, ninep.WRLCK, PENDING, 1) then return false end
      become(3)
    end
    if level < 4 then return true end
    if not self:lock_bytes(fid, fd, ninep.WRLCK, SHARED_FIRST, SHARED_SIZE) then return false end
    return become(4)
  end

  --- Returns whether any holds SQLite's lock RESERVED or above on the database `id`.
  function reserved(self, id: integer): boolean
    local fid = self:any(id)
    if fid == nil then return false end
    local reply, _, _ = self:call(ninep.Tgetlock, { fid, ninep.WRLCK, RESERVED, 1, ASKER, "cosmic" })
    return reply ~= nil and reply:int(1) ~= ninep.UNLCK
  end
end

local record remote_files
  type RemoteFiles = RemoteFiles
  device_of: function(served: string): integer
end

--- Returns what names the disk at `address` for another process: [`remote_files.at`] takes it.
function remote_files.served(address: Net.Address): string
  if address.kind == "tcp" then return Packed.pack({ "tcp", tostring(address.port or 0) }) end
  return Packed.pack({ "unix", address.path or "" })
end

--- Returns the files of the disk that `served` names.
function remote_files.at(served: string): RemoteFiles
  local holders: mut {Holder: integer} = setmetatable({}, { __mode = "k" })
  return {
    device = device_of(served), address = address_of(served), fd = -1, pid = 0, msize = ninep.MSIZE, root = 0,
    last_fid = 0, free_fids = {}, freed = {}, opens = {}, paths = {}, holders = holders, last_holder = 0, levels = {}, flocked = {}, lost = {}, variables = {}, explains = false,
    drafts = {}, last_draft = 0, whole = false, served = served, locks = nil, log = nil, source = nil, snapshot = nil, key = nil,
    locked = false, placeholder = false, database_locks = {}, told = nil,
  }
end

remote_files.device_of = device_of

return remote_files
