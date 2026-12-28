--- A simulated disk that loses power, for testing code that keeps files. [`Disk.record`] records each change this
--- process makes beneath a directory, in order, while the changes still go to the real files.
--- [`Record.after_power_loss`] then writes to a new directory what the disk could hold if power failed after any
--- recorded change.
---
---     local disk <close> = Disk.record(tmp .. "/live")
---     assert(save(tmp .. "/live/state", "new"))
---     disk:after_power_loss(tmp .. "/left", disk:count(), source)
---     assert(load(tmp .. "/left/state") == "new")
---
--- Beyond what a sync guarantees, `source` draws what the disk keeps, so repeating the draws repeats the run. A draw
--- of 0 always keeps the most. The rules match a file system with a journal of its names (ext4, XFS, APFS):
---
--- - Name changes (creating, moving, linking, or removing a file) are kept in order up to some point.
--- - Syncing a file keeps its bytes, its name, and every name change before its last name change. Syncing a directory
---   keeps the name changes in that directory and every name change before them.
--- - Bytes written since the file's last sync are kept or lost write by write, regardless of what happened to the
---   names. A single write may be kept in only some of its 512-byte sectors. Lost bytes read as their previous
---   contents, as zeros, or the file ends before them. So a file moved into place without a sync may exist and be
---   empty.
--- - A failed sync keeps nothing, and no later sync keeps the writes it was meant to flush. The system treats those
---   bytes as written.
---
--- A file's mode is treated as kept immediately. The fixture intercepts only [`cosmic.sys`] calls made through that
--- table, and raises on any call that changes the directory in a way it does not track. On the checked core, it also
--- tracks what SQLite does to databases opened while recording and to their journals (core/database_record.c).

local Defer = require("cosmic.defer")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local type Fuzz = require("cosmic.fuzz")
local testing = require("internal.cosmic.testing")
local Untyped = require("internal.build.untyped_fixture")

--- The bytes a disk writes whole or not at all.
local SECTOR <const> = 512
local ZEROS <const> = ("\0"):rep(SECTOR)

--- One thing on the disk, by its inode: a file, a directory or a link.
local record Node
  kind: sys.Kind
  mut mode: integer
  --- What a link names.
  target: string
  --- A file's bytes when the record began.
  bytes: string
end

--- The kind of a recorded change. A "lost" entry is a failed sync.
local enum What
  "name"
  "write"
  "size"
  "sync"
  "lost"
end

local record Change
  what: What
  --- The directory whose name changed, or the file.
  node: integer
  --- The entry name and the node it now names, or 0 if none.
  name: string
  child: integer
  --- Where the write starts, or the size set.
  at: integer
  data: string
  --- For a move, the source directory (0 if not a move) and old name. Both directory entries change at once.
  old_dir: integer
  old_name: string
end

--- A file as its 512-byte sectors.
local record Sectors
  mut size: integer
  parts: mut {integer: string}
end

local type Call = function(): (true) | (false, string, integer)
local type OfFile = function(fd: integer): (true) | (false, string, integer)
local type Names = mut {string: integer}

--- Sets the size of `file`: past its end it reads as zeros.
local function resize(file: Sectors, size: integer)
  if size < file.size then
    local last = size // SECTOR
    for i = last + 1, file.size // SECTOR do
      file.parts[i] = nil
    end
    local part = file.parts[last]
    if part ~= nil then
      file.parts[last] = part:sub(1, size % SECTOR) .. ZEROS:sub(size % SECTOR + 1)
    end
  end
  file.size = size
end

--- Writes `data` at `at` in each sector for which `keeps` returns true.
local function write_sectors(file: Sectors, at: integer, data: string, keeps: function(): boolean)
  local from = at
  while from < at + #data do
    local index, within = from // SECTOR, from % SECTOR
    local count = math.min(SECTOR - within, at + #data - from)
    if keeps() then
      local old = file.parts[index] or ZEROS
      local start = from - at + 1
      file.parts[index] = old:sub(1, within) .. data:sub(start, start + count - 1) .. old:sub(within + count + 1)
      file.size = math.max(file.size, from + count)
    end
    from = from + count
  end
end

local function sectors_of(bytes: string): Sectors
  local file: Sectors = { size = 0, parts = {} }
  write_sectors(file, 0, bytes, function(): boolean return true end)
  return file
end

local function bytes_of(file: Sectors): string
  local out: mut {string} = {}
  for i = 0, (file.size + SECTOR - 1) // SECTOR - 1 do
    out[#out + 1] = file.parts[i] or ZEROS
  end
  return table.concat(out):sub(1, file.size)
end

--- Maps each change code from [`testing.database_changes`] for an existing file to a [`What`] value.
local KINDS <const>: {string: What} = { w = "write", t = "size", s = "sync", l = "lost" }

local class Record
  --- The directory recorded, by its real path.
  root: string
  nodes: mut {Node}
  --- The names of each directory when the record began.
  names: mut {integer: Names}
  changes: mut {Change}
  --- Maps "device:inode" to its current node. An inode number can be reused once its file is gone.
  now: mut {string: integer}
  --- The original [`cosmic.sys`] functions that this record replaced.
  real: mut {string: any}
  --- The replacement functions.
  ours: mut {string: any}
  --- Whether SQLite's changes are noted too.
  databases: boolean
  mut closed: boolean

  --- Returns the number of recorded changes so far.
  function count(self): integer
    self:take_databases()
    return #self.changes
  end

  --- Internal: records SQLite changes since the last check, which precede any change made here.
  function take_databases(self)
    if not self.databases then return end
    local text = testing.database_changes()
    local at = 1
    while at <= #text do
      local kind, device, inode, number, data: string, integer, integer, integer, string
      kind, device, inode, number, data, at = string.unpack("<c1 i8 i8 i8 s4", text, at)
      local key = ("%d:%d"):format(device, inode)
      if kind == "c" or kind == "d" then
        -- The inode number now belongs to a new file or is free for reuse.
        self.now[key] = nil
        local dir = self:place(data)
        if dir ~= nil and kind == "c" then
          self.nodes[#self.nodes + 1] = { kind = "file", mode = number, target = "", bytes = "" }
          self.now[key] = #self.nodes
          self:name(dir, Fs.basename(data), #self.nodes, 0, "")
        elseif dir ~= nil then
          self:name(dir, Fs.basename(data), 0, 0, "")
          if number ~= 0 then self:note("sync", dir, 0, "") end
        end
      else
        local node = self.now[key]
        local what = KINDS[kind]!
        if node ~= nil then self:note(what, node, number, data) end
      end
    end
  end

  --- Internal: adds and returns a node for `st` at `path`.
  function add_node(self, st: sys.Stat, path: string, whole: boolean): integer
    local target, bytes = "", ""
    if st.kind == "link" then
      target = assert(sys.readlink(path))
    elseif st.kind == "file" and whole then
      bytes = assert(Fs.read(path))
    end
    self.nodes[#self.nodes + 1] = { kind = st.kind, mode = st.mode & 0xfff, target = target, bytes = bytes }
    self.now[("%d:%d"):format(st.dev, st.ino)] = #self.nodes
    return #self.nodes
  end

  --- Internal: records `path` and everything beneath it, and returns its node.
  function read_tree(self, path: string): integer
    local st = assert(sys.lstat(path))
    local node = self:add_node(st, path, true)
    if st.kind == "dir" then
      local names: Names = {}
      for name in pairs(assert(sys.readdir(path))) do
        names[name] = self:read_tree(path .. "/" .. name)
      end
      self.names[node] = names
    end
    return node
  end

  --- Internal: records a name change in directory `node`. `child` is the node it now names (0 for nothing), moved
  --- from `old_name` in `old_dir` if `old_dir` is not 0.
  function name(self, node: integer, name: string, child: integer, old_dir: integer, old_name: string)
    self.changes[#self.changes + 1] =
      { what = "name", node = node, name = name, child = child, at = 0, data = "",
        old_dir = old_dir, old_name = old_name }
  end

  --- Internal: notes a change of the file `node`, or a sync.
  function note(self, what: What, node: integer, at: integer, data: string)
    self.changes[#self.changes + 1] =
      { what = what, node = node, name = "", child = 0, at = at, data = data,
        old_dir = 0, old_name = "" }
  end

  --- Internal: returns the node for `st`, or nil if it is not beneath the root.
  function node_of(self, st: sys.Stat?): integer?
    if st == nil then return nil end
    self:take_databases()
    return self.now[("%d:%d"):format(st.dev, st.ino)]
  end

  --- Internal: returns the node of the file open on `fd`.
  function held(self, fd: integer): integer?
    local st, _ = sys.fstat(fd)
    return self:node_of(st)
  end

  --- Internal: returns the node named by `path`, or the link itself if `path` is a link.
  function entry(self, path: string): integer?
    local st, _ = sys.lstat(path)
    return self:node_of(st)
  end

  --- Internal: returns the node of the parent directory of `path`, or nil if it is not recorded.
  function place(self, path: string): integer?
    local st, _ = sys.stat(Fs.dirname(path))
    return self:node_of(st)
  end

  --- Internal: records that `path` was just created.
  function made(self, path: string)
    local dir, name = self:place(path), Fs.basename(path)
    if dir == nil then return end
    local node = self:add_node(assert(sys.lstat(path)), path, false)
    self:name(dir, name, node, 0, "")
    if self.nodes[node]!.kind == "dir" then self.names[node] = {} end
  end

  --- Internal: forgets the inode of `st` when its last name is removed. Another file may reuse its inode number.
  function forget(self, st: sys.Stat?)
    if st ~= nil and (st.kind == "dir" or st.nlink <= 1) then
      self.now[("%d:%d"):format(st.dev, st.ino)] = nil
    end
  end

  --- Internal: records that `path` was removed.
  function gone(self, path: string)
    local dir, name = self:place(path), Fs.basename(path)
    if dir ~= nil then self:name(dir, name, 0, 0, "") end
  end

  --- Writes to `into`, a directory that does not exist yet, what the disk could hold if power failed right after
  --- change `last`. This includes everything synced by then and whatever `source` draws from the rest.
  function after_power_loss(self, into: string, last: integer, source: Fuzz.Source)
    -- Name changes guaranteed to survive, up to the last one secured by a sync.
    local touched: mut {integer: integer} = {}
    -- Writes since each file's last sync, and writes guaranteed by a sync.
    local pending: mut {integer: mut {integer}} = {}
    local sure: mut {integer: boolean} = {}
    local names: mut {integer} = {}
    local floor = 0
    for i = 1, last do
      local c = self.changes[i]!
      if c.what == "name" then
        names[#names + 1] = i
        if c.old_dir ~= 0 then touched[c.old_dir] = #names end
        touched[c.node] = #names
        if c.child ~= 0 then touched[c.child] = #names end
      elseif c.what == "write" or c.what == "size" then
        local waiting = pending[c.node] or {}
        waiting[#waiting + 1] = i
        pending[c.node] = waiting
      else
        if c.what == "sync" then
          floor = math.max(floor, touched[c.node] or 0)
          for _, at in ipairs(pending[c.node] or {}) do
            sure[at] = true
          end
        end
        pending[c.node] = nil
      end
    end
    local kept_names = #names - source:int(0, #names - floor)
    -- The first change of a name that is lost.
    local lost_from = if kept_names < #names then names[kept_names + 1]! else last + 1 end
    local dirs: mut {integer: Names} = {}
    local files: mut {integer: Sectors} = {}
    for i, node in ipairs(self.nodes) do
      if node.kind == "dir" then
        local held: Names = {}
        for name, child in pairs(self.names[i] or {}) do
          held[name] = child
        end
        dirs[i] = held
      end
    end
    -- How the bytes with no sync fare: all kept, all lost, or each write by itself.
    local fate = source:int(0, 3)
    local function draw(): boolean
      if fate == 0 then return true end
      if fate == 1 then return false end
      return source:int(0, 1) == 0
    end
    for i = 1, last do
      local c = self.changes[i]!
      if c.what == "name" then
        if i < lost_from then
          if c.old_dir ~= 0 then dirs[c.old_dir]![c.old_name] = nil end
          local held = dirs[c.node]!
          if c.child ~= 0 then held[c.name] = c.child else held[c.name] = nil end
        end
      elseif c.what == "write" or c.what == "size" then
        local file = files[c.node]
        if file == nil then
          file = sectors_of(self.nodes[c.node]!.bytes)
          files[c.node] = file
        end
        if c.what == "size" then
          if sure[i] == true or draw() then resize(file, c.at) end
        else
          local torn = sure[i] ~= true and fate == 3 and source:int(0, 3) == 3
          local whole = sure[i] == true or torn or draw()
          write_sectors(file, c.at, c.data, function(): boolean
            if torn then return source:int(0, 1) == 0 end
            return whole
          end)
          -- The file may have grown over bytes that never came.
          if not whole and fate >= 2 and c.at + #c.data > file.size and source:int(0, 1) == 1 then
            file.size = c.at + #c.data
          end
        end
      end
    end
    local written: mut {integer: string} = {}
    local function write(node: integer, path: string)
      local n = self.nodes[node]!
      local before = written[node]
      if n.kind == "dir" then
        assert(Fs.mkdirs(path))
        for name, child in pairs(dirs[node]!) do
          write(child, path .. "/" .. name)
        end
        assert(sys.chmod(path, n.mode))
      elseif n.kind == "link" then
        assert(sys.symlink(n.target, path))
      elseif n.kind == "file" and before ~= nil then
        assert(sys.link(before, path))
      elseif n.kind == "file" then
        local file = files[node]
        assert(Fs.write(path, if file == nil then n.bytes else bytes_of(file) end, 0x180))
        assert(sys.chmod(path, n.mode))
        written[node] = path
      end
    end
    -- The fixture's own calls are not part of the record.
    self:aside(function() write(1, into) end)
  end

  --- Internal: replaces the system function `name` with `call`.
  function take(self, name: string, call: any)
    Untyped.put(self.real, name, testing.swap_call(name, call))
    Untyped.put(self.ours, name, call)
  end

  --- Internal: runs `work` with the system's own calls.
  function aside(self, work: function())
    for name, call in pairs(self.real) do
      local _ = testing.swap_call(name, call)
    end
    local ok, why = pcall(work)
    for name, call in pairs(self.ours) do
      local _ = testing.swap_call(name, call)
    end
    if not ok then error(why, 0) end
  end

  --- Restores the original [`cosmic.sys`] functions.
  function close(self)
    if self.closed then return end
    self.closed = true
    if self.databases then testing.record_databases(false) end
    for name, call in pairs(self.real) do
      local _ = testing.swap_call(name, call)
    end
  end

  function __close(self)
    self:close()
  end
end

local record Disk
  type Record = Record
end

--- Makes [`sys.fsync`] succeed without syncing until the returned value closes. Keep it in a `<close>` variable. Each
--- real sync waits on other writes on the host, and hundreds of syncs on a busy disk exceed a test's deadline. A
--- [`Disk.record`] started after this call still records each sync. SQLite manages its own syncs: for a test that
--- does not test power loss, open the database with `synchronous = "off"`.
function Disk.unsynced(): Defer
  local fsync = testing.swap_call("fsync", function(_fd: integer): (true) | (false, string, integer)
    return true
  end)
  return Defer.new(function() local _ = testing.swap_call("fsync", fsync) end)
end

--- Returns the path to `name` under the directory open on descriptor `dir`.
local function under(dir: integer, name: string): string
  return ("/proc/self/fd/%d/%s"):format(dir, name)
end

--- Starts recording changes under directory `root` until the returned record closes. Keep it in a `<close>` variable.
function Disk.record(root: string): Record
  local disk: Record = {
    root = root, nodes = {}, names = {}, changes = {}, now = {}, real = {}, ours = {},
    databases = testing.configuration == "sanitized", closed = false,
  }
  local _ = disk:read_tree(root)
  if disk.databases then testing.record_databases(true) end

  local open, openat, open_temporary = sys.open, sys.openat, sys.open_temporary
  local function opened(path: string, flags: integer, was: boolean, fd: integer)
    if not was and (flags & sys.O_CREAT) ~= 0 then
      disk:made(path)
    elseif (flags & sys.O_TRUNC) ~= 0 then
      local node = disk:held(fd)
      if node ~= nil then disk:note("size", node, 0, "") end
    end
  end
  disk:take("open", function(path: string, flags: integer, mode?: integer): (integer) | (nil, string, integer)
    local before, _ = sys.stat(path)
    local fd, why, errno = open(path, flags, mode)
    if fd == nil then return nil, why, errno end
    opened(path, flags, before ~= nil, fd)
    return fd
  end)
  disk:take("openat", function(dir: integer, name: string, flags: integer, mode?: integer): (integer) | (nil, string, integer)
    local before, _ = sys.lstat(under(dir, name))
    local fd, why, errno = openat(dir, name, flags, mode)
    if fd == nil then return nil, why, errno end
    opened(under(dir, name), flags, before ~= nil, fd)
    return fd
  end)
  disk:take("open_temporary", function(path: string, mode?: integer): (sys.TemporaryFile) | (nil, string, integer)
    local file, why, errno = open_temporary(path, mode)
    if file == nil then return nil, why, errno end
    disk:made(file.path)
    return file
  end)

  local write, ftruncate = sys.write, sys.ftruncate
  disk:take("write", function(fd: integer, data: string, from?: integer, count?: integer): (integer) | (nil, string, integer)
    local st, _ = sys.fstat(fd)
    local node = disk:node_of(st)
    if node == nil then return write(fd, data, from, count) end
    local put, why, errno = write(fd, data, from, count)
    if put == nil then return nil, why, errno end
    -- Read the offset after the write: an append descriptor had a different position before it.
    local at = assert(sys.lseek(fd, 0, sys.SEEK_CUR)) - put
    local first = from or 1
    disk:note("write", node, at, data:sub(first, first + put - 1))
    return put
  end)
  disk:take("ftruncate", function(fd: integer, length: integer): (true) | (false, string, integer)
    local ok, why, errno = ftruncate(fd, length)
    if not ok then return false, why, errno end
    local node = disk:held(fd)
    if node ~= nil then disk:note("size", node, length, "") end
    return true
  end)

  local fchmod, chmod = sys.fchmod, sys.chmod
  disk:take("fchmod", function(fd: integer, mode: integer): (true) | (false, string, integer)
    local ok, why, errno = fchmod(fd, mode)
    if not ok then return false, why, errno end
    local node = disk:held(fd)
    if node ~= nil then disk.nodes[node]!.mode = mode end
    return true
  end)
  disk:take("chmod", function(path: string, mode: integer): (true) | (false, string, integer)
    local ok, why, errno = chmod(path, mode)
    if not ok then return false, why, errno end
    local st, _ = sys.stat(path)
    local node = disk:node_of(st)
    if node ~= nil then disk.nodes[node]!.mode = mode end
    return true
  end)

  local function syncs(sync: OfFile): OfFile
    return function(fd: integer): (true) | (false, string, integer)
      local ok, why, errno = sync(fd)
      if not ok then return false, why, errno end
      local node = disk:held(fd)
      if node ~= nil then disk:note("sync", node, 0, "") end
      return true
    end
  end
  disk:take("fsync", syncs(sys.fsync))
  disk:take("full_fsync", syncs(sys.full_fsync))

  local function moved(from: string, to: string, call: Call): (true) | (false, string, integer)
    local node = disk:entry(from)
    local replaced, _ = sys.lstat(to)
    local old = disk:node_of(replaced)
    local ok, why, errno = call()
    if not ok then return false, why, errno end
    -- Two names of one file: a rename does nothing.
    if node ~= nil and node == old then return true end
    disk:forget(replaced)
    local dir, name = disk:place(to), Fs.basename(to)
    if node == nil and dir ~= nil then
      error("disk: moved in from outside the record: " .. from, 0)
    end
    if node ~= nil and dir == nil then error("disk: moved out of the record: " .. to, 0) end
    if node ~= nil and dir ~= nil then
      disk:name(dir, name, node, disk:place(from) or 0, Fs.basename(from))
    end
    return true
  end
  local rename, rename_new = sys.rename, sys.rename_new
  disk:take("rename", function(from: string, to: string): (true) | (false, string, integer)
    return moved(from, to, function(): (true) | (false, string, integer) return rename(from, to) end)
  end)
  disk:take("rename_new", function(from: string, to: string): (true) | (false, string, integer)
    return moved(from, to, function(): (true) | (false, string, integer)
      return rename_new(from, to)
    end)
  end)
  local renameat = sys.renameat
  disk:take("renameat", function(dir: integer, from: string, to: string): (true) | (false, string, integer)
    return moved(under(dir, from), under(dir, to), function(): (true) | (false, string, integer)
      return renameat(dir, from, to)
    end)
  end)
  local link = sys.link
  disk:take("link", function(existing: string, path: string): (true) | (false, string, integer)
    local ok, why, errno = link(existing, path)
    if not ok then return false, why, errno end
    local dir, name = disk:place(path), Fs.basename(path)
    local node = disk:entry(path)
    if dir ~= nil then disk:name(dir, name, assert(node), 0, "") end
    return true
  end)
  local symlink = sys.symlink
  disk:take("symlink", function(target: string, path: string): (true) | (false, string, integer)
    local ok, why, errno = symlink(target, path)
    if not ok then return false, why, errno end
    disk:made(path)
    return true
  end)
  local mkdir, mkdirat, mkdtemp = sys.mkdir, sys.mkdirat, sys.mkdtemp
  disk:take("mkdir", function(path: string, mode?: integer): (true) | (false, string, integer)
    local ok, why, errno = mkdir(path, mode)
    if not ok then return false, why, errno end
    disk:made(path)
    return true
  end)
  disk:take("mkdirat", function(dir: integer, name: string, mode?: integer): (true) | (false, string, integer)
    local ok, why, errno = mkdirat(dir, name, mode)
    if not ok then return false, why, errno end
    disk:made(under(dir, name))
    return true
  end)
  disk:take("mkdtemp", function(template: string): (string) | (nil, string, integer)
    local path, why, errno = mkdtemp(template)
    if path == nil then return nil, why, errno end
    disk:made(path)
    return path
  end)
  local function removes(path: string, call: Call): (true) | (false, string, integer)
    local st, _ = sys.lstat(path)
    local ok, why, errno = call()
    if not ok then return false, why, errno end
    disk:gone(path)
    disk:forget(st)
    return true
  end
  local unlink = sys.unlink
  disk:take("unlink", function(path: string): (true) | (false, string, integer)
    return removes(path, function(): (true) | (false, string, integer) return unlink(path) end)
  end)
  local rmdir = sys.rmdir
  disk:take("rmdir", function(path: string): (true) | (false, string, integer)
    return removes(path, function(): (true) | (false, string, integer) return rmdir(path) end)
  end)
  local unlinkat = sys.unlinkat
  disk:take("unlinkat", function(dir: integer, name: string): (true) | (false, string, integer)
    return removes(under(dir, name), function(): (true) | (false, string, integer)
      return unlinkat(dir, name)
    end)
  end)
  local rmdirat = sys.rmdirat
  disk:take("rmdirat", function(dir: integer, name: string): (true) | (false, string, integer)
    return removes(under(dir, name), function(): (true) | (false, string, integer)
      return rmdirat(dir, name)
    end)
  end)
  local remove_tree = sys.remove_tree
  disk:take("remove_tree", function(path: string): (true) | (false, string, integer)
    local node = disk:entry(path)
    if node == nil then return remove_tree(path) end
    -- One name at a time, as the system's own does.
    local function clear(at: string): (true) | (false, string, integer)
      local st, why, errno = sys.lstat(at)
      if st == nil then return false, why, errno end
      if st.kind ~= "dir" then return sys.unlink(at) end
      local names, list_why, list_errno = sys.readdir(at)
      if names == nil then return false, list_why, list_errno end
      for entry in pairs(names) do
        local ok, clear_why, clear_errno = clear(at .. "/" .. entry)
        if not ok then return false, clear_why, clear_errno end
      end
      return sys.rmdir(at)
    end
    return clear(path)
  end)
  local copy_file_range = sys.copy_file_range
  disk:take("copy_file_range", function(from: integer, to: integer, count: integer): (integer) | (nil, string, integer)
    -- Its caller copies with reads and writes instead.
    if disk:held(to) ~= nil then return nil, "not on this disk", sys.EXDEV end
    return copy_file_range(from, to, count)
  end)
  for _, name in ipairs({ "symlinkat", "remove_held", "mkfifo", "chmodat" }) do
    disk:take(name, function() error("disk: " .. name .. " is not followed", 0) end)
  end
  return disk
end

--- Returns a source that draws from `input`, using two bytes per draw and 0 once `input` runs out, so a run's draws
--- fit in one string.
function Disk.draws(input: string): Fuzz.Source
  local at = 1
  return {
    int = function(_self: Fuzz.Source, min: integer, max: integer): integer
      local a, b = input:byte(at, at + 1)
      at = at + 2
      if a == nil then return min end
      return min + (a * 256 + (b or 0)) % (max - min + 1)
    end,
  }
end

return Disk
