--- Internal: all files that this program has by a path, with what is mounted here, as a disk that
--- [`./internal/cosmic/ninep_server.tl`] serves. Each call is one of [`cosmic.sys`], so it finds what the program itself finds.
---
--- A wait for a pipe, a terminal or a file of events is that of a task, and holds no other call up.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local database_locks = require("internal.cosmic.database_locks")
local FileTree = require("internal.cosmic.file_tree")
local Mounts = require("internal.cosmic.mounts")
local name_watch = require("internal.cosmic.name_watch")
local Number = require("cosmic.number")
local Poll = require("cosmic.poll")
local process = require("internal.cosmic.process")
local sys = require("cosmic.sys")
local volume_calls = require("internal.cosmic.volume_calls")

--- Errnos that [`cosmic.sys`] does not name. Each system has the same number for them.
local EFBIG <const> = 27
local ENXIO <const> = 6

--- The longest time between two tries to open a pipe that nobody reads yet.
local LONGEST_PAUSE <const> = Clock.ms(20)

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- Returns a number for the file of `st` that no file of another device has: the client sees one device. It is not below 0.
local function number_of(st: sys.Stat): integer
  return (st.ino ~ Number.wrapping_mul(st.dev, 0x1e3779b97f4a7c15)) & math.maxinteger
end

local function kind_of(kind: sys.Kind): FileTree.Kind
  return if kind == "dir" then "dir" elseif kind == "link" then "link" else "file" end
end

--- Returns the time `at` in whole seconds and the nanoseconds after them.
local function parts_of(at: integer?): (integer?, integer?)
  if at == nil then return nil, nil end
  return at // 1000000000, at % 1000000000
end

--- Returns what `st` says. `on_disk` says if it is a disk's, where it is a directory, a link or a plain file, and `told` if its
--- changes are told.
local function look_of(st: sys.Stat, on_disk: boolean, told: boolean, target?: string): FileTree.Look
  return {
    kind = kind_of(st.kind), mode = st.mode & 0xfff, size = st.size, steady = false,
    modified = FileTree.time(st.mtime, st.mtime_ns), changed = FileTree.time(st.ctime, st.ctime_ns), id = number_of(st),
    target = target, nameless = st.nlink == 0,
    on_disk = on_disk and (st.kind == "dir" or st.kind == "link" or st.kind == "file"), untold = not told,
  }
end

--- An open file.
local class Opened is FileTree.Lockable
  is_dir: boolean
  fd: integer
  how: FileTree.How
  number: integer
  --- Whether it is a file of a disk ([`FileTree.Look`]).
  on_disk: boolean
  --- Whether its changes are told.
  told: boolean
  steady: boolean
  grows: boolean
  --- Whether it has an offset: a plain file, or one that a program serves.
  seeks: boolean
  --- Whether the next read waits first: a pipe that nobody writes yet is not at its end.
  mut waits: boolean
  mut closed: boolean
  --- SQLite's locks of it here, from the first call for one on.
  mut taken?: database_locks.Locks
  --- Whether `lock` took one.
  mut flocked: boolean
  --- This file itself.
  mut locks?: FileTree.Lockable

  function look(self): (FileTree.Look) | (nil, string, integer)
    local st, why, errno = sys.fstat(self.fd)
    if st == nil then return nil, why, errno end
    return { ...look_of(st, self.on_disk, self.told), steady = self.steady, grows = self.grows }
  end

  --- Waits until the file is ready for `events`. Returns an errno if it is closed, or if the calling task is cancelled.
  function ready(self, events: integer): integer?
    local came, why = Poll.wait(self.fd, events)
    if self.closed then return sys.EBADF end
    if came == nil then return if why.kind == "cancelled" then sys.EINTR else why.errno end end
    return nil
  end

  --- Reads up to the end or `count`. A file that the system computes, such as one of `/proc`, gives only a part each time; a service
  --- gives one event.
  function read_whole(self, at: integer, count: integer): (string) | (nil, string, integer)
    local data, why, errno = sys.pread(self.fd, count, at)
    if data == nil then return nil, why, errno end
    if not self.on_disk or data == "" or #data == count then return data end
    local parts: mut {string} = { data }
    local size = #data
    while size < count and not self.closed do
      local more, _, _ = sys.pread(self.fd, count - size, at + size)
      if more == nil or more == "" then break end
      parts[#parts + 1] = more
      size = size + #more
    end
    return table.concat(parts)
  end

  function read(self, at: integer, count: integer): (string) | (nil, string, integer)
    -- A read beside this one can have closed it before this began: its number can be another file's by now.
    if self.closed then return nil, refused(sys.EBADF) end
    if self.seeks then return self:read_whole(at, count) end
    while true do
      if self.waits then
        local errno = self:ready(sys.POLLIN)
        if errno ~= nil then return nil, refused(errno) end
        self.waits = false
      end
      local got, why, errno = sys.read(self.fd, count)
      if got ~= nil then return got end
      if errno ~= sys.EAGAIN then return nil, why, errno end
      self.waits = true
    end
  end

  function write(self, at: integer, data: string): (true) | (false, string, integer)
    -- The sums below would raise past the last integer, and a raise here ends the server for all.
    if self.seeks and not self.how.appends and at > math.maxinteger - #data then
      return false, refused(EFBIG)
    end
    local from = 1
    while from <= #data do
      if self.seeks and not self.how.appends then
        local moved, why, errno = sys.lseek(self.fd, at + from - 1, sys.SEEK_SET)
        if moved == nil then return false, why, errno end
      end
      local count, why, errno = sys.write(self.fd, data, from)
      if count ~= nil then
        from = from + count
      elseif errno == sys.EAGAIN and not self.seeks then
        local wait_errno = self:ready(sys.POLLOUT)
        if wait_errno ~= nil then return false, refused(wait_errno) end
      else
        return false, why, errno
      end
    end
    return true
  end

  function resize(self, size: integer): (true) | (false, string, integer)
    return sys.ftruncate(self.fd, size)
  end

  function sync(self): (true) | (false, string, integer)
    return sys.fsync(self.fd)
  end

  function close(self, keeps: boolean): (true) | (false, string, integer)
    self.closed = true
    if not keeps then volume_calls.cut(self.fd) end
    if not self.seeks then Poll.closing(self.fd) end
    -- While SQLite has the file locked here, the system's close comes later, and would keep these locks until then.
    local taken = self.taken
    if (taken ~= nil and taken.level > 0) or volume_calls.is_own(self.fd) then
      local _, _, _ = self:ask_server(0)
    end
    if taken ~= nil then taken:close() end
    if self.flocked then local _, _ = sys.flock(self.fd, "unlock") end
    return sys.close(self.fd)
  end

  function set(self, mode: integer?, modified: integer?): (true) | (false, string, integer)
    if mode ~= nil then
      local done, why, errno = sys.fchmod(self.fd, mode)
      if not done then return false, why, errno end
    end
    if modified == nil then return true end
    local seconds, ns = parts_of(modified)
    return sys.futimens(self.fd, nil, nil, seconds, ns)
  end

  function lock(self, how: string): (boolean) | (nil, string, integer)
    local got, why, errno = sys.flock(self.fd, how, 0)
    if got then
      self.flocked = how ~= "unlock"
      return true
    end
    if errno == sys.ETIMEDOUT then return false end
    return nil, why, errno
  end

  --- Returns the open file of another program that has the locks, or nil if the locks are those of a file here.
  function away(self): FileTree.Open?
    return volume_calls.given(self.fd)
  end

  --- Whether the database is in a volume that a program serves, this one or another, which then has locks for it too.
  function has_server(self): boolean
    return self:away() ~= nil or volume_calls.is_own(self.fd)
  end

  --- Goes to SQLite's lock level `level` among the locks that the program has which serves the volume of the database. For any other
  --- database it does nothing.
  function ask_server(self, level: integer): (boolean) | (nil, string, integer)
    local away = self:away()
    if away == nil then
      if volume_calls.is_own(self.fd) then return volume_calls.lock_own(self.fd, level) end
      return true
    end
    local locks = away.locks
    if locks == nil then return nil, refused(sys.EOPNOTSUPP) end
    return locks:lock_database(level)
  end

  --- Returns SQLite's locks for the database. They are at the file itself, but for one in a volume.
  function locked_by(self): (database_locks.Locks) | (nil, string, integer)
    local known = self.taken
    if known ~= nil then return known end
    local mounted = Mounts.now
    if mounted == nil or not mounted.holds(self.fd) then
      self.taken = database_locks.of(self.fd)
    else
      local beside = volume_calls.database_lock(self.fd)
      if beside == nil then return nil, refused(sys.EOPNOTSUPP) end
      local made, why, errno = database_locks.at(mounted.first(beside))
      if made == nil then return nil, why, errno end
      self.taken = made
    end
    return self.taken!
  end

  --- Takes the same locks as SQLite itself does, so a program here that has the database open is kept out too. For a database
  --- of a volume that a program serves, those are the ones of a file here and then the server's.
  function lock_database(self, level: integer): (boolean) | (nil, string, integer)
    if self:has_server() and volume_calls.database_lock(self.fd) == nil then
      return self:ask_server(level)
    end
    local taken, why, errno = self:locked_by()
    if taken == nil then return nil, why, errno end
    return taken:go_with(level, function(to: integer): (boolean) | (nil, string, integer)
      return self:ask_server(to)
    end)
  end

  --- Who asks from elsewhere has no memory in common with the programs here, so it has no open log.
  function lock_log(self, _: integer, _: boolean): (boolean) | (nil, string, integer)
    return nil, refused(sys.EOPNOTSUPP)
  end

  function reserved(self): (boolean) | (nil, string, integer)
    local away = self:away()
    if away ~= nil then
      local locks = away.locks
      if locks == nil then return nil, refused(sys.EOPNOTSUPP) end
      return locks:reserved()
    end
    if volume_calls.is_own(self.fd) then return volume_calls.reserved_own(self.fd) end
    local taken, why, errno = self:locked_by()
    if taken == nil then return nil, why, errno end
    return taken:reserved()
  end
end

local class Names is FileTree.Disk
  --- This tree itself.
  mut disk?: FileTree.Disk
  --- What tells of changes, once another program asked for them.
  mut watch?: name_watch.Watched
  mut closed: boolean

  --- Has the changes of what is at `path` told from now on, if another program asks for them: call it before a look. Returns false if
  --- they are not told.
  function tells(self, path: string): boolean
    local watch = self.watch
    if watch == nil then return false end
    -- The folder first: a file that comes in between is then told of.
    local told = path == "/" or watch:covers(FileTree.parent_of(path), true)
    local st, _, _ = sys.lstat(path)
    local itself = st ~= nil and (st.kind == "dir" or (st.kind == "file" and (sys.WATCH_FILES_APART ~= 0 or st.nlink > 1)))
    if st ~= nil and watch.computed[st.dev] == true then return false end
    return told and (not itself or watch:covers(path, true))
  end

  function look(self, path: string): (FileTree.Look) | (nil, string, integer, boolean?)
    local told = self:tells(path)
    local st, target, on_disk = volume_calls.look(path)
    if st == nil then return nil, target, on_disk, nil end
    return look_of(st, on_disk, told, target)
  end

  function list(self, path: string): ({string: FileTree.Kind}) | (nil, string, integer)
    local _ = self:tells(path)
    local found, why, errno = volume_calls.list(path)
    if found == nil then return nil, why, errno end
    local names: mut {string: FileTree.Kind} = {}
    for name, kind in pairs(found) do
      if name ~= "." and name ~= ".." then names[name] = kind_of(kind) end
    end
    return names
  end

  --- Opens `path` with `flags` beside those that `how` says.
  function begin(self, path: string, how: FileTree.How, flags: integer, mode: integer): (FileTree.Open) | (nil, string, integer)
    local all = flags | sys.O_NONBLOCK | sys.O_NOFOLLOW | sys.O_NOCTTY | (if not how.writes then sys.O_RDONLY elseif how.reads then sys.O_RDWR else sys.O_WRONLY end) |
      (if how.writes and how.empties then sys.O_TRUNC else 0 end) | (if how.appends then sys.O_APPEND else 0 end)
    local pause = Clock.ms(1)
    local told = self:tells(path)
    local fd, why, errno = sys.open(path, all, mode)
    while fd == nil and errno == ENXIO do
      -- A pipe that nobody reads. The open waits for who does, as it does without O_NONBLOCK.
      local st, _, _ = sys.lstat(path)
      if st == nil or st.kind ~= "fifo" then break end
      if Clock.sleep(pause) == nil then return nil, refused(sys.EINTR) end
      pause = math.min(pause * 2, LONGEST_PAUSE)
      fd, why, errno = sys.open(path, all, mode)
    end
    if fd == nil and errno == sys.ENOENT then
      -- `look` says that a directory is above each mount, also one that is not there.
      local above, _, _ = self:look(path)
      if above ~= nil and above.kind == "dir" then
        if how.writes then return nil, refused(sys.EISDIR) end
        return FileTree.directory(above)
      end
    end
    if fd == nil then return nil, why, errno end
    local st, stat_why, stat_errno = sys.fstat(fd)
    if st == nil then
      local _, _ = sys.close(fd)
      return nil, stat_why, stat_errno
    end
    if st.kind == "dir" then
      local _, _ = sys.close(fd)
      return FileTree.directory(look_of(st, true, told))
    end
    local given = volume_calls.given(fd)
    local on_disk, steady, grows = true, false, false
    if given ~= nil then
      local look, look_why, look_errno = given:look()
      if look == nil then
        volume_calls.cut(fd)
        local _, _ = sys.close(fd)
        return nil, look_why, look_errno
      end
      on_disk, steady, grows = look.on_disk == true, look.steady, look.grows == true
    end
    local seeks = st.kind == "file" or st.kind == "block"
    local opened: Opened = {
      is_dir = false, fd = fd, how = how, number = number_of(st), on_disk = on_disk and seeks, told = told, steady = steady,
      grows = grows, seeks = seeks, waits = st.kind == "fifo", closed = false, taken = nil, flocked = false, locks = nil, asked = nil, where = nil,
    }
    opened.locks = opened
    return opened
  end

  function open(self, path: string, how: FileTree.How): (FileTree.Open) | (nil, string, integer)
    return self:begin(path, how, 0, 0)
  end

  --- The umask of this program holds for the new file too.
  function create(self, path: string, how: FileTree.How, mode: integer, new: boolean): (FileTree.Open) | (nil, string, integer)
    -- Else the file would hide a directory above a mount that is not there.
    local st, _, _ = self:look(path)
    if st ~= nil and st.kind == "dir" then
      return nil, refused(if new then sys.EEXIST else sys.EISDIR end)
    end
    return self:begin(path, how, sys.O_CREAT | (if new then sys.O_EXCL else 0 end), mode)
  end

  function make_directory(self, path: string, mode: integer): (true) | (false, string, integer)
    local made, why, errno = sys.mkdir(path, mode)
    if made then return true end
    -- `look` says that a directory is above each mount, also one that is not there. Then it has to be made first.
    local above = path:match("^(.+)/[^/]+$")
    if errno ~= sys.ENOENT or above == nil then return false, why, errno end
    local there, _, _ = self:look(above)
    if there == nil then return false, why, errno end
    local _, _ = Fs.mkdirs(above)
    return sys.mkdir(path, mode)
  end

  function make(self, path: string): (true) | (false, string, integer)
    return self:make_directory(path, 0x1ed)
  end

  function store(self, path: string, mode: integer, data: string, kept: boolean): (true) | (false, string, integer)
    local st, _, _ = self:look(path)
    if st ~= nil and st.kind == "link" then return false, refused(sys.ELOOP) end
    if st ~= nil and st.kind == "dir" then return false, refused(sys.EISDIR) end
    local writes = if kept then Fs.save else Fs.write end
    local done, why = writes(path, data, mode)
    if done == nil then
      return false, tostring(why), if why.errno > 0 then why.errno else sys.EINVAL end
    end
    return true
  end

  function link(self, path: string, target: string): (true) | (false, string, integer)
    return sys.symlink(target, path)
  end

  function take_away(self, path: string, what: FileTree.Removal): (true) | (false, string, integer)
    if what == "tree" then return sys.remove_tree(path) end
    if what == "dir" then return sys.rmdir(path) end
    return sys.unlink(path)
  end

  function remove(self, path: string): (true) | (false, string, integer)
    local look, why, errno = self:look(path)
    if look == nil then return false, why, errno end
    return self:take_away(path, if look.kind == "dir" then "dir" else "file" end)
  end

  function rename(self, from: string, to: string): (true) | (false, string, integer)
    return sys.rename(from, to)
  end

  function rename_new(self, from: string, to: string): (true) | (false, string, integer)
    return sys.rename_new(from, to)
  end

  function set(self, path: string, mode: integer?, modified: integer?): (true) | (false, string, integer)
    if mode ~= nil then
      local look, why, errno = self:look(path)
      if look == nil then return false, why, errno end
      -- The system would change what the link leads to.
      if look.kind == "link" then return false, refused(sys.EOPNOTSUPP) end
      local done, chmod_why, chmod_errno = sys.chmod(path, mode)
      if not done then return false, chmod_why, chmod_errno end
    end
    if modified == nil then return true end
    local seconds, ns = parts_of(modified)
    return sys.utimensat(path, nil, nil, seconds, ns)
  end

  function marks(self, _: {integer: boolean}): ({integer: FileTree.Mark}) | (nil, string, integer)
    return nil, refused(sys.EOPNOTSUPP)
  end

  function counted(self, seen: integer): (integer, {FileTree.Change}?) | (nil, integer)
    -- A question that came just before the close can begin after it. What it would open then, nobody closes.
    if self.closed then return nil, sys.EINTR end
    if self.watch == nil then
      local made, _ = name_watch.open()
      if made == nil then return nil, sys.EOPNOTSUPP end
      -- That can wait. Another question can have done it meanwhile, or the close came.
      if self.closed or self.watch ~= nil then made:close() else self.watch = made end
      if self.closed then return nil, sys.EINTR end
    end
    local count, changed = self.watch!.changes:since(seen)
    if count == nil then return nil, changed end
    return count, changed
  end

  --- Watches no more.
  function close(self)
    self.closed = true
    if self.watch ~= nil then self.watch!:close() end
    self.watch = nil
  end
end

local record name_tree
  type Names = Names
end

--- Returns the files that this program has by a path, for the tasks of a [`Poll.run`]. Close it once nobody has it.
function name_tree.new(): Names
  -- A write to a pipe that nobody reads any more is then refused, and does not end this program.
  local _, _ = process.ignore_sigpipe()
  local made: Names = { disk = nil, watch = nil, closed = false, path_of = nil, whole = nil, hear = nil, fetch = nil, listen = nil }
  made.disk = made
  return made
end

return name_tree
