--- Internal: serves any files that [`./internal/cosmic/mounted_files.tl`] describes, a volume's or those that functions
--- say, as a disk at a socket that speaks 9P2000.L ([`./internal/cosmic/ninep.tl`], doc/guides/disk.md).
--- [`./internal/cosmic/remote_files.tl`] is the other end.
---
--- Each connection is one session, and the server answers its requests in their order. What a session opened and the
--- locks it took are its own: they go when its connection ends, also when its program was killed.
---
--- The locks of a Tlock: one of the whole file (start 0, length 0) is a flock. Those of the bytes that SQLite locks in a
--- database (as its unix VFS does) are SQLite's locks of the database, which a volume in a file keeps beside it, so that a
--- program that opens the volume itself agrees. Other byte ranges are refused.
---
--- Not served: Tauth (none is needed), Txattrcreate, Tlink, and a Tread of a fifo, which only the attach name
--- [`cosmic.stream`] serves.
--- TODO: serve a Tread of a fifo, once a client other than remote_files needs one.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local MountedFiles = require("internal.cosmic.mounted_files")
local type Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local ninep = require("internal.cosmic.ninep")
local Raw = require("internal.cosmic.sqlite")
local sys = require("cosmic.sys")

local type Files = MountedFiles.Files
local type Holder = MountedFiles.Holder
local type Node = MountedFiles.Node
local type Message = ninep.Message

local record Options
  --- The variables whose values each session tells, for the files to be other ones for each.
  variables?: {string}
  --- Whether a file is read and written whole, so that no database can be one: told to each session.
  whole?: boolean
  --- The files for a session that told these values.
  for_asker?: function(asker: {string: string}): Files
  --- Writes the stream at `path` to `reader`, for one who told `asker`, until it ends. Without it, no stream is served.
  stream?: function(path: string, asker: {string: string}, reader: Stream.Writer): (true) | (nil, string, integer)
end

--- The bytes that SQLite's unix VFS locks in a database.
local PENDING <const> = 0x40000000
local RESERVED <const> = PENDING + 1
local SHARED_FIRST <const> = PENDING + 2
local SHARED_SIZE <const> = 510

--- Linux's errnos that a reply needs.
local EIO <const>, EBADF <const>, EINVAL <const>, ENODATA <const>, EOPNOTSUPP <const>, EPROTO <const> =
  5, 9, 22, 61, 95, 71

--- A number for each lock of SQLite that a session takes, apart from the descriptors of this process.
local last_key = 0

--- Returns the file beside the database `id` of `files` that holds SQLite's locks for every program, as
--- [`./internal/cosmic/volume_calls.tl`] names it; nil for files that nobody but this process has.
local function beside(files: Files, id: integer): string?
  local locks = files.locks
  if locks == nil then return nil end
  return locks .. tostring(id) .. "-db"
end

--- Returns whether the lock `key` gets SQLite's lock `level` on the database `id`, or goes down to it. A volume in a
--- file has it on the file beside, as a program that opens the volume itself does.
local function database_lock(files: Files, id: integer, key: integer, level: integer): boolean
  local path = beside(files, id)
  if path ~= nil then return Raw.beside_lock(path, key, level) end
  return files:lock_database(id, key, level)
end

--- Returns whether another than the lock `key` holds SQLite's lock RESERVED or above on the database `id`.
local function reserved(files: Files, id: integer, key: integer): boolean
  local path = beside(files, id)
  if path ~= nil then return Raw.beside_lock(path, key, -1) end
  for other, level in pairs(files.database_locks[id] or {}) do
    if other ~= key and level > 1 then return true end
  end
  return false
end

--- Returns `path` joined with `name`, or its parent for "..".
local function joined(path: string, name: string): string
  if name == ".." then
    local up = path:match("^(.*)/[^/]*$")
    return if up == nil or up == "" then "/" else up end
  end
  if name == "." or name == "" then return path end
  return (if path == "/" then "" else path end) .. "/" .. name
end

--- Whether `name` can be a step of a walk: no "/" and no NUL, and at most 255 bytes.
local function is_step(name: string): boolean
  return #name <= 255 and name:find("[/%z]") == nil
end

--- Whether `name` names a file that a directory holds, which is made, removed or renamed: a step, and not "", "." or "..".
local function is_name(name: string): boolean
  return is_step(name) and name ~= "" and name ~= "." and name ~= ".."
end

--- Returns the qid of `node`.
local function qid_of(node: Node): ninep.Qid
  local kind = if node.kind == "dir" then ninep.QTDIR elseif node.kind == "link" then ninep.QTSYMLINK else ninep.QTFILE end
  return { type = kind, version = (node.modified ~ node.size) & 0xffffffff, path = node.id }
end

--- Returns the kind bits of `node`'s mode.
local function kind_bits(node: Node): integer
  if node.kind == "dir" then return ninep.S_IFDIR end
  if node.kind == "link" then return ninep.S_IFLNK end
  if node.kind == "fifo" then return ninep.S_IFIFO end
  return ninep.S_IFREG
end

--- Returns the type of an entry of a directory for `kind`.
local function entry_type(kind: sys.Kind): integer
  if kind == "dir" then return ninep.DT_DIR end
  if kind == "link" then return ninep.DT_LNK end
  if kind == "fifo" then return ninep.DT_FIFO end
  return ninep.DT_REG
end

--- Returns how the Linux flags `flags` of an open open a file.
local function opening(flags: integer): MountedFiles.Opening
  local access = flags & 3
  return {
    reads = access == 0 or access == ninep.O_RDWR,
    writes = access == ninep.O_WRONLY or access == ninep.O_RDWR,
    appends = (flags & ninep.O_APPEND) ~= 0,
    empties = (flags & ninep.O_TRUNC) ~= 0,
    waits = (flags & ninep.O_NONBLOCK) == 0,
  }
end

--- What a fid stands for.
local record Fid
  files: Files
  path: string
  --- The number that the files gave the file when it was opened, which the session counts; nil before.
  mut id: integer?
  mut how: MountedFiles.Opening?
  --- The entries of a directory that was opened, made at its first Treaddir.
  mut entries: {ninep.Entry}?
  --- The value of an extended attribute, for a fid of Txattrwalk.
  xattr: string?
end

--- What a session holds of SQLite's locks of one database, by one owner: the bytes it locks, 0 for none, 1 to read and 2
--- to write, and the level that those come to.
local record Bytes
  mut pending: integer
  mut reserved: integer
  mut shared: integer
  mut level: integer
end

--- Returns the level of SQLite's lock that `bytes` hold, from `before`: PENDING alone keeps the level that was.
local function level_of(bytes: Bytes, before: integer): integer
  if bytes.shared == 2 then return 4 end
  if bytes.reserved > 0 then return 2 end
  if bytes.pending == 2 then return math.max(before, 1) end
  if bytes.shared == 1 or bytes.pending == 1 then return 1 end
  return 0
end

--- Returns whether the range from `start`, `length` long (0 for all from there), covers any byte from `first` that is
--- `count` long.
local function covers(start: integer, length: integer, first: integer, count: integer): boolean
  if start >= first + count then return false end
  return length == 0 or start + length > first
end

--- What one connection opened and holds.
local class Session
  mut files: Files
  options: Options
  mut msize: integer
  fids: mut {integer: Fid}
  --- The holders of flocks, by the file and the owner of a Tlock.
  mut holders: mut {string: {holder: Holder, id: integer}}
  --- The keys of SQLite's locks, and the bytes that each locks, by the file and the owner of a Tlock.
  mut databases: mut {string: {id: integer, key: integer, bytes: Bytes}}
  --- The words of the last write, fsync, clunk or rename that failed with no errno, which the extended attribute
  --- `cosmic.error` tells; "" for none. Such a failure goes as EIO.
  mut why: string

  function holder(self, id: integer, owner: string): Holder
    local at = tostring(id) .. ":" .. owner
    local held = self.holders[at]
    if held == nil then
      held = { holder = { lock = -1 }, id = id }
      self.holders[at] = held
    end
    return held.holder
  end

  function database(self, id: integer, owner: string): {id: integer, key: integer, bytes: Bytes}
    local at = tostring(id) .. ":" .. owner
    local held = self.databases[at]
    if held == nil then
      last_key = last_key - 1
      held = { id = id, key = last_key, bytes = { pending = 0, reserved = 0, shared = 0, level = 0 } }
      self.databases[at] = held
    end
    return held
  end

  --- Lets go of the fid `number`: the count of its open file. Returns the failure of the count.
  function clunk(self, number: integer): (true) | (false, string, integer)
    local fid = self.fids[number]
    if fid == nil then return true end
    self.fids[number] = nil
    local id = fid.id
    if id == nil then return true end
    return fid.files:count(id, -1)
  end

  --- Lets go of all that the session holds.
  function release(self)
    for _, held in pairs(self.databases) do
      local _ = database_lock(self.files, held.id, held.key, 0)
    end
    self.databases = {}
    for _, held in pairs(self.holders) do
      local _ = self.files:lock(held.id, held.holder, "unlock")
    end
    self.holders = {}
    local numbers: mut {integer} = {}
    for number in pairs(self.fids) do
      numbers[#numbers + 1] = number
    end
    for _, number in ipairs(numbers) do
      local _, _, _ = self:clunk(number)
    end
  end

  --- Returns the reply to `message`.
  function answer(self, message: Message): string
    local tag = message.tag
    --- Refuses with `errno`. Keeps `why` for the attribute `cosmic.error` where there is no errno.
    local function no(errno: integer, why?: string): string
      if why ~= nil and errno == 0 then self.why = why end
      return ninep.lerror(tag, ninep.to_linux(errno))
    end
    local function linux(ecode: integer): string
      return ninep.lerror(tag, ecode)
    end
    local function reply(kind: integer, values: {ninep.Value}): string
      return ninep.encode(kind, tag, values)
    end
    local function node_of(fid: Fid): (Node) | (nil, string, integer)
      local id = fid.id
      if id ~= nil then return fid.files:held(id) end
      return fid.files:find(fid.path)
    end
    local function qid_values(node: Node, ...: ninep.Value): {ninep.Value}
      local qid = qid_of(node)
      local values: mut {ninep.Value} = { qid.type, qid.version, qid.path }
      for _, value in ipairs({ ... }) do
        values[#values + 1] = value
      end
      return values
    end
    --- Opens the file of `fid`, as `flags` say, counts it, and answers with a reply of type `answers`.
    local function open(fid: Fid, node: Node, flags: integer, answers: integer): string
      local how = opening(flags)
      if node.kind == "fifo" then return linux(EOPNOTSUPP) end
      if node.kind ~= "dir" then
        local id, why, errno = fid.files:open(node, how)
        if id == nil then
          local _ = why
          return no(errno)
        end
        local _, _, _ = fid.files:count(id, 1)
        fid.id = id
      end
      fid.how = how
      return reply(answers, qid_values(node, self.msize - ninep.HEAD))
    end
    --- Runs `does` with the number of `fid`'s open file, which it opens for the time if it is not open.
    local function with_open(fid: Fid, node: Node, does: function(id: integer): (true) | (false, string, integer)): (true) | (false, string, integer)
      local id = fid.id
      if id ~= nil then return does(id) end
      local opened, why, errno = fid.files:open(node, { reads = false, writes = true, appends = false, empties = false, waits = false })
      if opened == nil then return false, why, errno end
      local _, _, _ = fid.files:count(opened, 1)
      local done, done_why, done_errno = does(opened)
      local _, _, _ = fid.files:count(opened, -1)
      if not done then return false, done_why, done_errno end
      return true
    end
    local kind = message.type
    local fid = self.fids[message:int(1)]
    if kind == ninep.Tflush then
      return reply(ninep.Rflush, {})
    end
    if kind == ninep.Twalk then
      if fid == nil then return linux(EBADF) end
      local qids: mut {ninep.Qid} = {}
      local path = fid.path
      for i, name in ipairs(message.names) do
        if not is_step(name) then
          if i == 1 then return linux(EINVAL) end
          return ninep.walked(tag, qids)
        end
        local next_path = joined(path, name)
        local node, _, errno = fid.files:find(next_path)
        if node == nil then
          if i == 1 then return no(errno) end
          return ninep.walked(tag, qids)
        end
        local qid = qid_of(node)
        qids[#qids + 1] = qid
        path = next_path
      end
      local _, _, _ = self:clunk(message:int(2))
      self.fids[message:int(2)] = { files = fid.files, path = path, id = nil, how = nil, entries = nil, xattr = nil }
      return ninep.walked(tag, qids)
    end
    if kind == ninep.Tclunk then
      if fid == nil then return linux(EBADF) end
      -- The fid goes even if the count fails, as 9P has it.
      local counted, why, errno = self:clunk(message:int(1))
      if not counted then return no(errno, why) end
      return reply(ninep.Rclunk, {})
    end
    if kind == ninep.Tstatfs then
      return reply(ninep.Rstatfs, { 0x01021997, 4096, 1 << 30, 1 << 29, 1 << 29, 1 << 20, 1 << 19, 0, 255 })
    end
    if fid == nil then return linux(EBADF) end
    local files = fid.files
    if kind == ninep.Tgetattr then
      local node, _, errno = node_of(fid)
      if node == nil then return no(errno) end
      local qid = qid_of(node)
      local modified, changed = node.modified, node.changed
      local nlink = if node.path == nil then 0 elseif node.kind == "dir" then 2 else 1 end
      return reply(ninep.Rgetattr, {
        0x7ff, qid.type, qid.version, qid.path, kind_bits(node) | node.mode, sys.geteuid(), sys.getegid(), nlink, 0,
        node.size, 4096, (node.size + 511) // 512,
        modified // 1000000000, modified % 1000000000, modified // 1000000000, modified % 1000000000,
        changed // 1000000000, changed % 1000000000, 0, 0, 0, 0,
      })
    elseif kind == ninep.Tsetattr then
      local node, _, errno = node_of(fid)
      if node == nil then return no(errno) end
      local valid = message:int(2)
      local mode: integer? = if (valid & ninep.SET_MODE) ~= 0 then message:int(3) & 0xfff else nil end
      local modified: integer? = nil
      if (valid & ninep.SET_MTIME_SET) ~= 0 then
        modified = message:int(9) * 1000000000 + message:int(10)
      elseif (valid & ninep.SET_MTIME) ~= 0 then
        modified = Clock.now_ns()
      end
      local done, _, done_errno = with_open(fid, node, function(id: integer): (true) | (false, string, integer)
        if (valid & ninep.SET_SIZE) ~= 0 then
          local resized, why, resize_errno = files:resize(id, message:int(6))
          if not resized then return false, why, resize_errno end
        end
        if mode ~= nil or modified ~= nil then
          local set, why, set_errno = files:set(id, mode, modified)
          if not set then return false, why, set_errno end
        end
        return true
      end)
      if not done then return no(done_errno) end
      return reply(ninep.Rsetattr, {})
    elseif kind == ninep.Tlopen then
      local node, _, errno = node_of(fid)
      if node == nil then return no(errno) end
      return open(fid, node, message:int(2), ninep.Rlopen)
    elseif kind == ninep.Tlcreate then
      if not is_name(message:str(2)) then return linux(EINVAL) end
      local path = joined(fid.path, message:str(2))
      local flags = message:int(3)
      local node, _, errno = files:find(path)
      if node ~= nil and (flags & ninep.O_EXCL) ~= 0 then return no(sys.EEXIST) end
      if node == nil then
        -- A file made only if it is new may be a temporary one, to be renamed: function files hold such a draft.
        if (flags & ninep.O_EXCL) ~= 0 then
          node, _, errno = files:make_temporary(path, message:int(4) & 0xfff)
        else
          node, _, errno = files:make(path, "file", message:int(4) & 0xfff)
        end
      end
      if node == nil then return no(errno) end
      -- The fid is the new file's now, so what it had open before is not.
      if fid.id ~= nil then local _, _, _ = files:count(fid.id!, -1) end
      self.fids[message:int(1)] = { files = files, path = path, id = nil, how = nil, entries = nil, xattr = nil }
      return open(self.fids[message:int(1)]!, node, flags & ~(ninep.O_CREAT | ninep.O_EXCL), ninep.Rlcreate)
    elseif kind == ninep.Tmkdir or kind == ninep.Tsymlink or kind == ninep.Tmknod then
      if not is_name(message:str(2)) then return linux(EINVAL) end
      local path = joined(fid.path, message:str(2))
      local made_kind: sys.Kind = "dir"
      local mode, target = message:int(3) & 0xfff, nil
      if kind == ninep.Tsymlink then
        made_kind, mode, target = "link", 0x1ff, message:str(3)
      elseif kind == ninep.Tmknod then
        local bits = message:int(3) & 0xf000
        if bits == ninep.S_IFIFO then
          made_kind = "fifo"
        elseif bits == ninep.S_IFREG or bits == 0 then
          made_kind = "file"
        else
          return linux(EOPNOTSUPP)
        end
      end
      local node, _, errno = files:make(path, made_kind, mode, target)
      if node == nil then return no(errno) end
      local answers = if kind == ninep.Tmkdir then ninep.Rmkdir elseif kind == ninep.Tsymlink then ninep.Rsymlink else ninep.Rmknod end
      return reply(answers, qid_values(node))
    elseif kind == ninep.Treadlink then
      local node, _, errno = node_of(fid)
      if node == nil then return no(errno) end
      if node.kind ~= "link" then return linux(EINVAL) end
      return reply(ninep.Rreadlink, { node.target })
    elseif kind == ninep.Treaddir then
      local entries = fid.entries
      if entries == nil or message:int(2) == 0 then
        local names, _, errno = files:list(fid.path)
        if names == nil then return no(errno) end
        local sorted: mut {string} = {}
        for name in pairs(names) do
          sorted[#sorted + 1] = name
        end
        table.sort(sorted)
        local made: mut {ninep.Entry} = {}
        for i, name in ipairs(sorted) do
          local node, _, _ = files:find(joined(fid.path, name))
          local qid: ninep.Qid = if node ~= nil then qid_of(node) else { type = 0, version = 0, path = 0 } end
          made[#made + 1] = { qid = qid, offset = i, type = entry_type(names[name]!), name = name }
        end
        fid.entries = made
        entries = made
      end
      local room = math.min(message:int(3), self.msize - ninep.HEAD)
      local parts: mut {string} = {}
      local used = 0
      for i = message:int(2) + 1, #entries! do
        local packed = ninep.entry(entries![i]!)
        if used + #packed > room then break end
        parts[#parts + 1] = packed
        used = used + #packed
      end
      return reply(ninep.Rreaddir, { table.concat(parts) })
    elseif kind == ninep.Tread then
      local xattr = fid.xattr
      if xattr ~= nil then
        return reply(ninep.Rread, { xattr:sub(message:int(2) + 1, message:int(2) + message:int(3)) })
      end
      local id = fid.id
      if id == nil then return linux(EBADF) end
      local got, _, errno = files:read(id, message:int(2), math.min(message:int(3), self.msize - ninep.HEAD))
      if got == nil then return no(errno) end
      return reply(ninep.Rread, { got })
    elseif kind == ninep.Twrite then
      local id, how = fid.id, fid.how
      if id == nil or how == nil then return linux(EBADF) end
      local data = message:str(3)
      local ends, why, errno = files:write(id, if how.appends then nil else message:int(2) end, data)
      if ends == nil then return no(errno, why) end
      return reply(ninep.Rwrite, { #data })
    elseif kind == ninep.Tfsync then
      local id = fid.id
      if id == nil then return reply(ninep.Rfsync, {}) end
      local settled, why, errno = files:settle(id)
      if not settled then return no(errno, why) end
      return reply(ninep.Rfsync, {})
    elseif kind == ninep.Tremove or kind == ninep.Tunlinkat then
      if kind == ninep.Tunlinkat and not is_name(message:str(2)) then return linux(EINVAL) end
      local path = if kind == ninep.Tremove then fid.path else joined(fid.path, message:str(2)) end
      local node, _, errno = files:find(path)
      local done: boolean = false
      if node ~= nil then
        local rmdir = node.kind == "dir" and (kind == ninep.Tremove or (message:int(3) & ninep.AT_REMOVEDIR) ~= 0)
        if node.kind == "dir" and not rmdir then return no(sys.EISDIR) end
        if rmdir then
          done, _, errno = files:rmdir(path)
        else
          done, _, errno = files:unlink(path)
        end
      end
      if kind == ninep.Tremove then local _, _, _ = self:clunk(message:int(1)) end
      if not done then return no(errno or sys.ENOENT) end
      return reply(if kind == ninep.Tremove then ninep.Rremove else ninep.Runlinkat end, {})
    elseif kind == ninep.Trenameat or kind == ninep.Trename then
      local from, to: string, string
      if kind == ninep.Trename then
        local into = self.fids[message:int(2)]
        if into == nil then return linux(EBADF) end
        if not is_name(message:str(3)) then return linux(EINVAL) end
        from, to = fid.path, joined(into.path, message:str(3))
      else
        local into = self.fids[message:int(3)]
        if into == nil then return linux(EBADF) end
        if not is_name(message:str(2)) or not is_name(message:str(4)) then return linux(EINVAL) end
        from, to = joined(fid.path, message:str(2)), joined(into.path, message:str(4))
      end
      local done, why, errno = files:rename(from, to, false)
      if not done then return no(errno, why) end
      return reply(if kind == ninep.Trename then ninep.Rrename else ninep.Rrenameat end, {})
    elseif kind == ninep.Txattrwalk then
      local name = message:str(3)
      local text = ""
      if name == "cosmic.error" then
        text, self.why = self.why, ""
      elseif name == "cosmic.disk" then
        local lines: mut {string} = { "error" }
        if self.options.whole == true then lines[#lines + 1] = "whole" end
        for _, variable in ipairs(self.options.variables or {}) do
          lines[#lines + 1] = "env " .. variable
        end
        text = table.concat(lines, "\n")
      else
        return linux(ENODATA)
      end
      local _, _, _ = self:clunk(message:int(2))
      self.fids[message:int(2)] = { files = files, path = fid.path, id = nil, how = nil, entries = nil, xattr = text }
      return reply(ninep.Rxattrwalk, { #text })
    elseif kind == ninep.Tlock or kind == ninep.Tgetlock then
      local id = fid.id
      if id == nil then return linux(EBADF) end
      local locks = kind == ninep.Tlock
      local lock_type, start = message:int(2), message:int(if locks then 4 else 3 end)
      local length = message:int(if locks then 5 else 4 end)
      local owner = tostring(message:int(if locks then 6 else 5 end)) .. ":" .. message:str(if locks then 7 else 6 end)
      if not locks then
        local held = self.databases[tostring(id) .. ":" .. owner]
        local own = if held ~= nil then held.key else self:database(id, owner).key end
        local taken = lock_type == ninep.WRLCK and covers(start, length, RESERVED, 1) and reserved(files, id, own)
        if taken then return reply(ninep.Rgetlock, { ninep.WRLCK, RESERVED, 1, 0, "" }) end
        return reply(ninep.Rgetlock, { ninep.UNLCK, start, length, message:int(5), message:str(6) })
      end
      local function status(got: boolean): string
        return reply(ninep.Rlock, { if got then ninep.LOCK_SUCCESS else ninep.LOCK_BLOCKED end })
      end
      if start == 0 and length == 0 then
        local how = if lock_type == ninep.RDLCK then "shared" elseif lock_type == ninep.WRLCK then "exclusive" else "unlock" end
        local got = files:lock(id, self:holder(id, owner), how)
        if how == "unlock" then
          self.holders[tostring(id) .. ":" .. owner] = nil
          -- SQLite lets go of its locks so, as a POSIX lock of the whole file.
          local held = self.databases[tostring(id) .. ":" .. owner]
          if held ~= nil then
            local _ = database_lock(files, id, held.key, 0)
            self.databases[tostring(id) .. ":" .. owner] = nil
          end
        end
        return status(got)
      end
      if start + length <= PENDING or start >= SHARED_FIRST + SHARED_SIZE or (length == 0 and start < PENDING) then
        return reply(ninep.Rlock, { ninep.LOCK_ERROR })
      end
      local held = self:database(id, owner)
      local bytes = held.bytes
      local before: Bytes = { pending = bytes.pending, reserved = bytes.reserved, shared = bytes.shared, level = bytes.level }
      local value = if lock_type == ninep.RDLCK then 1 elseif lock_type == ninep.WRLCK then 2 else 0 end
      if covers(start, length, PENDING, 1) then bytes.pending = value end
      if covers(start, length, RESERVED, 1) then bytes.reserved = value end
      if covers(start, length, SHARED_FIRST, SHARED_SIZE) then bytes.shared = value end
      local level = level_of(bytes, bytes.level)
      if level ~= bytes.level then
        if not database_lock(files, id, held.key, level) then
          bytes.pending, bytes.reserved, bytes.shared = before.pending, before.reserved, before.shared
          return status(false)
        end
        bytes.level = level
      end
      if level == 0 and bytes.pending == 0 and bytes.reserved == 0 and bytes.shared == 0 then
        self.databases[tostring(id) .. ":" .. owner] = nil
      end
      return status(true)
    end
    return linux(EOPNOTSUPP)
  end
end

--- A disk that is served. Close it to stop.
local class Served
  listener: Net.Listener
  tasks: mut {Poll.Task: boolean}
  --- The sessions that have not ended.
  sessions: mut {Session: boolean}
  --- How many changes the files had, and where those who watch wait for the next.
  mut changed: integer
  news: Poll.Notifier
  mut closed: boolean

  --- Stops taking connections, and ends each session, which lets go of what it holds at once: the files may close next.
  function close(self)
    if self.closed then return end
    self.closed = true
    local _, _ = self.listener:close()
    for session in pairs(self.sessions) do
      session:release()
    end
    for task in pairs(self.tasks) do
      task:cancel()
    end
  end

  function __close(self)
    self:close()
  end

  function spawn(self, does: function())
    local task: Poll.Task? = nil
    task = Poll.spawn(function()
      local _ <close> = Defer.new(function()
        local ended = task
        if ended ~= nil then self.tasks[ended] = nil end
      end)
      does()
    end)
    if not task:has_ended() then self.tasks[task] = true end
  end
end

--- Reads one message from `conn`, of at most `most` bytes. Returns nil at its end, or if the message is too large or not
--- one of 9P2000.L.
local function receive(conn: Net.Conn, most: integer): Message?
  local head, _ = Stream.read_exact(conn, 4)
  if head == nil then return nil end
  local size = string.unpack("<I4", head)
  if not (size is integer) or size < 7 or size > most then return nil end
  local rest, _ = Stream.read_exact(conn, size - 4)
  if rest == nil then return nil end
  return ninep.decode(head .. rest)
end

--- Writes the stream at `path` to `conn`, and stops when the reader goes.
local function streams(files: Files, options: Options, conn: Net.Conn, tag: integer, path: string, asker: {string: string})
  local stream = options.stream
  if stream == nil then
    local _, _ = conn:write(ninep.lerror(tag, 6))
    return
  end
  local node, _, errno = files:find(path)
  if node == nil or node.kind ~= "fifo" then
    local _, _ = conn:write(ninep.lerror(tag, if node == nil then ninep.to_linux(errno) else 13 end))
    return
  end
  if conn:write(ninep.encode(ninep.Rattach, tag, { 0, 0, node.id })) == nil then return end
  local telling = Poll.spawn(function()
    -- A reader that goes ends the writes, whatever the function makes of that.
    local _, _ = pcall(stream, path, asker, conn)
    local _, _ = conn:close()
  end)
  -- A reader sends nothing: this ends as it goes, or with the stream.
  while true do
    local more = conn:read()
    if more == nil or more == false then break end
  end
  telling:cancel()
end

--- Writes a byte to `conn` after each change of the files, until the watcher goes.
local function tells(served: Served, conn: Net.Conn, tag: integer)
  if conn:write(ninep.encode(ninep.Rattach, tag, { ninep.QTDIR, 0, 0 })) == nil then return end
  local seen = served.changed
  local telling = Poll.spawn(function()
    while true do
      while seen == served.changed do
        if served.news:wait() == nil then return end
      end
      seen = served.changed
      if conn:write("c") == nil then return end
    end
  end)
  -- A watcher sends nothing: this ends as it goes.
  while true do
    local more = conn:read()
    if more == nil or more == false then break end
  end
  telling:cancel()
end

--- Answers one connection until it ends.
local function converse(served: Served, files: Files, options: Options, conn: Net.Conn)
  local session: Session = { files = files, options = options, msize = ninep.MSIZE, fids = {}, holders = {}, databases = {}, why = "" }
  served.sessions[session] = true
  local _ <close> = Defer.new(function()
    served.sessions[session] = nil
    session:release()
  end)
  local agreed = false
  while true do
    local message = receive(conn, if agreed then session.msize else ninep.MOST end)
    if message == nil then return end
    local answer = ""
    if message.type == ninep.Tversion then
      -- A new version starts the session again.
      session:release()
      local version = message:str(2)
      -- The answer is at most what the client asked for, and a message too small to carry a walk is refused.
      local msize = math.min(message:int(1), ninep.MOST)
      agreed = version:sub(1, #ninep.VERSION) == ninep.VERSION and msize >= 4096
      -- A session that is refused can still read the next Tversion.
      session.msize = math.max(msize, 4096)
      answer = ninep.encode(ninep.Rversion, message.tag, { msize, if agreed then ninep.VERSION else "unknown" end })
    elseif not agreed then
      answer = ninep.lerror(message.tag, EPROTO)
    elseif message.type == ninep.Tattach then
      local attach = ninep.parse_aname(message:str(4))
      local for_asker = options.for_asker
      local its = if for_asker ~= nil and attach.kind ~= "" then for_asker(attach.env) else files end
      if attach.kind == "cosmic.stream" then
        streams(its, options, conn, message.tag, attach.path or "/", attach.env)
        return
      elseif attach.kind == "cosmic.changes" then
        tells(served, conn, message.tag)
        return
      end
      local root, _, errno = its:find("/")
      if root == nil then
        answer = ninep.lerror(message.tag, ninep.to_linux(errno))
      else
        local _, _, _ = session:clunk(message:int(1))
        session.fids[message:int(1)] = { files = its, path = "/", id = nil, how = nil, entries = nil, xattr = nil }
        -- The locks that a session lets go of at its end are those of the files of its last attach.
        session.files = its
        answer = ninep.encode(ninep.Rattach, message.tag, { ninep.QTDIR, 0, root.id })
      end
    else
      local ran, raised = pcall(function() answer = session:answer(message) end)
      if not ran then
        local _ = raised
        answer = ninep.lerror(message.tag, EIO)
      end
    end
    if conn:write(answer) == nil then return end
  end
end

local record disk_server
  type Options = Options
  type Served = Served
  receive: function(conn: Net.Conn, most: integer): Message?
end

disk_server.receive = receive

--- Serves `files` to each connection of `listener`, in tasks of [`Poll.run`], until it is closed.
function disk_server.serve(files: Files, listener: Net.Listener, options?: Options): Served
  local given = options or {}
  local served: Served = { listener = listener, tasks = {}, sessions = {}, changed = 0, news = Poll.notifier(), closed = false }
  -- Who watches here is told too.
  local before = files.told
  files.told = function()
    if before ~= nil then before() end
    served.changed = served.changed + 1
    served.news:notify_all()
  end
  served:spawn(function()
    while true do
      local conn, trouble = listener:accept()
      if conn ~= nil then
        served:spawn(function()
          local _ <close> = Defer.new(function() local _, _ = conn:close() end)
          converse(served, files, given, conn)
        end)
      elseif trouble.kind == "closed" or trouble.kind == "cancelled" or Clock.sleep(Clock.ms(20)) == nil then
        -- Any other trouble, such as no descriptor left, may pass.
        return
      end
    end
  end)
  return served
end

return disk_server
