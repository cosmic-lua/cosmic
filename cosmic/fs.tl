--- Files and directories.
---
--- Every call goes through the syscall table, so one call behaves the
--- same on Linux and on macOS. Every fallible call that produces a value
--- ([`Fs.read`], [`Fs.stat`], [`Fs.status`], [`Fs.list`], [`Fs.walk`],
--- [`Fs.create`], [`Fs.dir`], [`Fs.cache_dir`] and the rest) returns
--- `(T) | (nil, Failure)`: the value alone, or nil and a [`Failure`] that
--- names the path and the errno (0 where no system call failed, as for
--- `relative`, which reads nothing). A refusal of [`Fs.cache_dir`],
--- [`Fs.program_cache_dir`] or [`Fs.data_dir`] before any directory is
--- known (no absolute base, or a bad name) names no path. A predicate ([`Fs.in_place`]) has
--- the same shape, with false a valid result. [`Fs.write`],
--- [`Fs.write_output`], [`Fs.mkdirs`], [`Fs.remove`],
--- [`Fs.remove_tree`], [`Fs.rename`], [`Fs.chmod`], [`Fs.symlink`],
--- [`Fs.set_mtime`], [`Fs.append`] and [`Fs.copy_tree`] only have an
--- effect, and return `(true) | (nil, Failure)`.
---
--- [`Fs.open_read`] and [`Fs.open_write`] return an [`Fs.File`], read
--- and written in pieces with `f:read(count)` and `f:write(data)`, and
--- closed by a `<close>` variable:
--- `local f <close> = assert(Fs.open_read(path))`. `assert` narrows the
--- `T | nil` an opener returns, which `<close>` refuses, to `T`. The
--- standard streams are Files too: [`Fs.stdin`], [`Fs.stdout`] and
--- [`Fs.stderr`]. A failure of a File's method names no path.
---
--- `basename`, `dirname`, `within` and `relative` work on a path's
--- text alone and read nothing. The first three cannot fail, so each
--- returns a plain value. `relative` returns nil and a Failure, with
--- errno 0, when the path is not within the directory.
---
--- The syscall table itself is [`cosmic.sys`]. A call this module does not
--- wrap -- `getcwd` (the current directory), `chdir`, `pread`, `umask` and others -- is there, and
--- `cosmic docs cosmic.sys` lists every one.

local Env = require("cosmic.env")
local type Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local sys = require("cosmic.sys")
local Waits = require("internal.cosmic.waits")

--- Removes the scratch directory `path` ([`Fs.scratch`]) with its `owner` file last: everything else first, then `owner`,
--- then the directory. A removal that fails partway leaves `owner`, so the next sweep can still lock it, prove its holder
--- dead, and try again; one that took `owner` first would leave a directory no sweep proves dead.
local function remove_owned(path: string)
  -- A link where the directory was is removed, never followed, as [`Fs.remove_tree`] removes one.
  local st, _ = sys.lstat(path)
  if st == nil then return end
  if st.kind ~= "dir" then
    local _, _ = sys.unlink(path)
    return
  end
  -- A directory that cannot be listed keeps its `owner`, for a later sweep to try again.
  local entries, _ = sys.readdir(path)
  if entries == nil then return end
  for name in pairs(entries) do
    if name ~= "owner" then
      local removed, _ = sys.remove_tree(path .. "/" .. name)
      if not removed then return end
    end
  end
  local _, _ = sys.unlink(path .. "/owner")
  local _, _ = sys.rmdir(path)
end

--- A private directory made by [`Fs.scratch`], removed with everything
--- in it when a `<close>` variable holding it ends its scope.
local class Scratch
  --- The directory, a child of the one [`Fs.scratch`] was given.
  path: string
  --- A descriptor of the `owner` file inside `path`, which is on the
  --- directory's own filesystem and locked for as long as the
  --- scratch directory is open. Leave the file alone, and neither
  --- read nor close the descriptor.
  mut owner: integer

  function __close(self)
    -- A second close would close whatever descriptor reused `owner`.
    if self.owner < 0 then return end
    remove_owned(self.path)
    local _, _ = sys.close(self.owner)
    self.owner = -1
  end
end

--- Flushes `fd` to storage. What has none to flush to, a device, a FIFO or a file of a file system with no sync, fails
--- fsync EINVAL or EOPNOTSUPP: no failure, as there is no more to ask of it.
local function flush(fd: integer): (true) | (false, string, integer)
  local ok, why, errno = sys.fsync(fd)
  if ok or errno == sys.EINVAL or errno == sys.EOPNOTSUPP then return true end
  return false, why, errno
end

--- Writes all of `data` to `fd`; a write that moves nothing fails
--- "`blame`write made no progress", `blame` being "fs: " where no caller
--- names the file.
--- The errno of a failed write is the third value, 0 where no system
--- call failed.
local function write_all(fd: integer, data: string, blame: string): (true) | (false, string, integer)
  local at = 1
  while at <= #data do
    local put, trouble, errno = sys.write(fd, data, at)
    if put == nil then
      return false, trouble, errno
    end
    if put == 0 then
      return false, blame .. "write made no progress", 0
    end
    at = at + put
  end
  return true
end

--- An open file: one [`Fs.open_read`] or [`Fs.open_write`] opened, a
--- standard stream, or a descriptor given to [`Fs.from_fd`]. It is read,
--- written and flushed with `f:read(count)`, `f:write(data)` and
--- `f:sync()`, and closed by `f:close()` or at the end of a `<close>`
--- variable's block -- `local f <close> = assert(Fs.open_read(path))` --
--- so a file read or written in pieces is closed on every way out of it.
--- A call that takes a descriptor (a child's `stdout`,
--- [`Stream.from_fd`], [`Proc.tty`]) is given `f.fd`, or `f:release()`
--- where it is to close the descriptor itself, after which closing the
--- File closes nothing. A read, a sync or a write of any bytes fails
--- with EBADF once the File is closed or released.
local class File
  --- The descriptor, -1 once closed or released. Leave the closing to
  --- `close`, or take it with `release`.
  mut fd: integer

  --- The descriptor, handed to the caller, who closes it from here: the
  --- File no longer holds it, so neither `close` nor a `<close>`
  --- variable's end closes it. -1 once closed or released.
  function release(self): integer
    local fd = self.fd
    self.fd = -1
    return fd
  end

  --- The next bytes, at most `count` of them, or `false` at the end of
  --- the file, as a [`Stream.Reader`] returns them; nil and a Failure when the
  --- read fails. It returns what one read of the system gives, which may
  --- be fewer than `count` before the end, and where a descriptor that
  --- does not block has nothing yet, it waits: in a task of
  --- [`Poll.run`] the others run meanwhile. One that blocks holds the whole
  --- program. A `count` below 1 raises.
  function read(self, count: integer): (string | false) | (nil, Failure)
    if count < 1 then
      error("fs: read's count must be at least 1, got " .. tostring(count), 2)
    end
    while true do
      local data, why, errno = sys.read(self.fd, count)
      if data == "" then return false end
      if data ~= nil then return data end
      if errno ~= sys.EAGAIN then return nil, Failure.of_errno(errno, why) end
      -- A descriptor that does not block, as none does in a web page.
      local parks, owned = Waits.parks, Waits.owned
      if parks ~= nil and owned ~= nil and parks() then
        local woken, reason = owned(self.fd, sys.POLLIN, nil)
        if not woken then return nil, Failure.of_words(reason) end
        continue
      end
      local ready, trouble, poll_errno = sys.poll({ self.fd }, { sys.POLLIN }, -1)
      if ready == nil then return nil, Failure.of_errno(poll_errno, trouble) end
    end
  end

  --- Writes all of `data`, with no newline added and nothing held back
  --- to flush.
  function write(self, data: string): (true) | (nil, Failure)
    local ok, why, errno = write_all(self.fd, data, "fs: ")
    if not ok then return nil, Failure.of_errno(errno, why) end
    return true
  end

  --- Flushes the file's data and metadata to storage.
  function sync(self): (true) | (nil, Failure)
    local ok, why, errno = flush(self.fd)
    if not ok then return nil, Failure.of_errno(errno, why) end
    return true
  end

  --- Closes the descriptor, once: true, or nil and a Failure when the
  --- close fails (a write the system held back that it could not make).
  --- A later close does nothing and returns true.
  function close(self): (true) | (nil, Failure)
    -- A second close would close whatever descriptor reused `fd`.
    if self.fd < 0 then return true end
    local fd = self.fd
    self.fd = -1
    local ok, why, errno = sys.close(fd)
    if not ok then return nil, Failure.of_errno(errno, why) end
    return true
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- What [`Fs.status`] finds at a path: whether anything is there,
--- whether it is a directory, and its [`Fs.Stat`] when it is there. A
--- missing path is a Status, not a failure.
local record Status
  --- Whether anything is at the path.
  exists: boolean
  --- Whether a directory is at the path.
  is_dir: boolean
  --- What [`Fs.stat`] returns for the path, there only where it exists.
  stat?: sys.Stat
end

-- cosmic.fs reads and copies with loops of its own, not cosmic.stream's:
-- it is a harness module (internal/build/harness_epoch.tl's `library`), and
-- requiring cosmic.stream would add it, cosmic.poll, cosmic.clock and the
-- rest it requires to `library`, where an edit to any one moves every
-- test key. cosmic.stream also requires cosmic.fs, so the require would
-- be a cycle.

local chunk_size = 1 << 16

--- What the regular file or stream `fd` holds from its position on, at most `limit` bytes; `named` is its path in a
--- failure. The caller closes `fd`.
local function read_fd(fd: integer, named: string, limit?: integer): (string) | (nil, Failure)
  -- A regular file says how big it is, so its bytes come in one read
  -- into one string of that size; chunks follow only for whatever it
  -- holds past that, or for a file that does not say (a pipe, /proc).
  local st, _ = sys.fstat(fd)
  local ask = chunk_size
  if st ~= nil and st.kind == "file" and st.size > chunk_size then
    ask = st.size
  end
  local left = limit or math.maxinteger
  local parts: mut {string} = {}
  while left > 0 do
    local chunk, _, errno = sys.read(fd, math.min(ask, left))
    if chunk == nil then return nil, Failure.system(errno, named) end
    if #chunk == 0 then break end
    parts[#parts + 1] = chunk
    left = left - #chunk
    ask = chunk_size
  end
  -- A file read whole in one read is that read's string, not a copy.
  if #parts == 1 then return parts[1] end
  return table.concat(parts)
end

--- A descriptor closed with its scope, and none where it is -1. Made before the descriptor is, it closes that where a
--- later step raises, as one that finds no memory does.
local class Descriptor
  mut fd: integer

  function __close(self)
    if self.fd >= 0 then local _, _ = sys.close(self.fd) end
  end
end

--- How many temporary files [`Fs.Dir`]'s `write` made, to name the next one.
local dir_writes = 0

--- What [`Fs.dir`] returns.
--- A directory held by a descriptor, as [`Fs.dir`] opens it: reached
--- with no link on its path, and acted on by one name in it at a time,
--- never through a link. A name with "/", or "." or "..", fails. Use it
--- where a check of a path and the act on it must meet the same file:
--- a link a process swaps in on the path after [`Fs.dir`] is met, not
--- followed. Close it with `close`, or hold it in a `<close>` variable.
local class Dir
  --- The path it was opened by.
  path: string
  --- Its descriptor; -1 once closed. Leave it to the methods.
  mut fd: integer

  --- The bytes of the file `name`, as [`Fs.read`] returns them; a name that is no file (a directory, a pipe, a
  --- device) fails. With `max_bytes`, it reads at most that many bytes.
  function read(self, name: string, max_bytes?: integer): (string) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    -- Opened not to wait, so a pipe swapped in at the name is refused, not waited on: only a file is read.
    local held <close>: Descriptor = { fd = -1 }
    local fd, why, errno = sys.openat(self.fd, name, sys.O_RDONLY | sys.O_NONBLOCK)
    if fd == nil then return nil, Failure.of_errno(errno, why, named) end
    held.fd = fd
    local st, st_why, st_errno = sys.fstat(fd)
    if st == nil or st.kind ~= "file" then
      if st == nil then return nil, Failure.of_errno(st_errno, st_why, named) end
      return nil, Failure.new("no file (" .. st.kind .. "): a Dir reads files", named)
    end
    local data, trouble = read_fd(fd, named, max_bytes)
    if data == nil then return nil, trouble end
    return data
  end

  --- Writes `data` to `name` through a temporary neighbor in this
  --- directory and a rename, as [`Fs.write`] does. Without `mode` the
  --- file is 0644 less the umask; with it, the file has exactly those
  --- bits (0 to 0xfff), set on the temporary file before the rename.
  function write(self, name: string, data: string, mode?: integer): (true) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    local temporary: string = ""
    local fd: integer? = nil
    local why, errno = "", 0
    for _ = 1, 100 do
      dir_writes = dir_writes + 1
      -- A name of its own length, so the longest name has one too.
      temporary = ".writing." .. tostring(sys.getpid()) .. "." .. tostring(dir_writes)
      local opened, open_why, open_errno = sys.openat(self.fd, temporary, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL,
        mode or 0x1a4)
      if opened ~= nil then
        fd = opened
        break
      end
      why, errno = open_why, open_errno
      if errno ~= sys.EEXIST then break end
    end
    if fd == nil then return nil, Failure.of_errno(errno, why, named) end
    local wrote, write_why, write_errno = true, "", 0
    if mode ~= nil then
      if mode < 0 or mode > 0xfff then
        local _, _ = sys.close(fd)
        local _, _ = sys.unlinkat(self.fd, temporary)
        error("fs: mode " .. tostring(mode) .. " is outside 0 to 0xfff", 2)
      end
      local set, set_why, set_errno = sys.fchmod(fd, mode)
      if not set then wrote, write_why, write_errno = false, set_why, set_errno end
    end
    if wrote then
      local put, put_why, put_errno = write_all(fd, data, "")
      if not put then wrote, write_why, write_errno = false, put_why, put_errno end
    end
    local closed, close_why, close_errno = sys.close(fd)
    local failed_why, failed_errno = "", 0
    if not wrote then
      failed_why, failed_errno = write_why, write_errno
    elseif not closed then
      failed_why, failed_errno = close_why, close_errno
    else
      local moved, move_why, move_errno = sys.renameat(self.fd, temporary, name)
      if moved then return true end
      failed_why, failed_errno = move_why, move_errno
    end
    local _, _ = sys.unlinkat(self.fd, temporary)
    return nil, Failure.of_errno(failed_errno, failed_why, named)
  end

  --- Removes the file or link `name` from this directory, a link as
  --- itself, never what it leads to; a directory is a failure. The
  --- name is looked up in the held directory, so a directory swapped
  --- for a link on the path since it was opened does not lead the
  --- removal elsewhere. A name that is not there is a failure, unlike
  --- [`Fs.remove`], which counts it as removed.
  function remove(self, name: string): (true) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    local gone, why, errno = sys.unlinkat(self.fd, name)
    if not gone then return nil, Failure.of_errno(errno, why, named) end
    return true
  end

  --- Removes the empty directory `name` from this directory; a link or
  --- a file at the name is a failure, never followed.
  function rmdir(self, name: string): (true) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    local gone, why, errno = sys.rmdirat(self.fd, name)
    if not gone then return nil, Failure.of_errno(errno, why, named) end
    return true
  end

  --- Makes `name` in this directory a symbolic link holding `target`,
  --- reached from this directory's descriptor.
  function symlink(self, target: string, name: string): (true) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    local made, why, errno = sys.symlinkat(target, self.fd, name)
    if not made then return nil, Failure.of_errno(errno, why, named) end
    return true
  end

  --- Sets the permission bits of the regular file `name` (0 to 0xfff,
  --- setuid and sticky included), as [`Fs.chmod`] does, on the file
  --- reached from this directory: a link at the name, or any file that is
  --- not a regular file, fails. The file is not opened to read, so a file
  --- with no permission at all is changed too.
  function chmod(self, name: string, mode: integer): (true) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    if mode < 0 or mode > 0xfff then
      error("fs: mode " .. tostring(mode) .. " is outside 0 to 0xfff", 2)
    end
    local set, why, errno = sys.chmodat(self.fd, name, mode)
    if set then return true end
    if errno == sys.EISDIR or errno == sys.EINVAL then
      local st, _, _ = sys.fstatat(self.fd, name)
      if st ~= nil then
        return nil, Failure.new("no file (" .. st.kind .. "): a Dir changes the mode of files", named)
      end
    end
    return nil, Failure.of_errno(errno, why, named)
  end

  --- What is at `name`, a link as itself, as [`Fs.status`] returns it.
  function status(self, name: string): (Status) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    local st, why, errno = sys.fstatat(self.fd, name)
    if st ~= nil then return { exists = true, is_dir = st.kind == "dir", stat = st } end
    if errno == sys.ENOENT then return { exists = false, is_dir = false } end
    return nil, Failure.of_errno(errno, why, named)
  end

  --- Makes the directory `name`; `mode` defaults to 0755, less the umask.
  function mkdir(self, name: string, mode?: integer): (true) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    local made, why, errno = sys.mkdirat(self.fd, name, mode or 0x1ed)
    if not made then return nil, Failure.of_errno(errno, why, named) end
    return true
  end

  --- What the symbolic link `name` leads to, as [`Fs.readlink`]; a name that is no link fails, EINVAL.
  function readlink(self, name: string): (string) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    local target, why, errno = sys.readlinkat(self.fd, name)
    if target == nil then return nil, Failure.of_errno(errno, why, named) end
    return target
  end

  --- The directory `name` in this one, opened from this one's descriptor: a link at the name fails, ELOOP.
  function dir(self, name: string): (Dir) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    local fd, why, errno = sys.open_dir_at(self.fd, name)
    if fd == nil then return nil, Failure.of_errno(errno, why, named) end
    local held: Dir = { path = named, fd = fd }
    return held
  end

  --- Closes its descriptor; safe to call more than once.
  function close(self)
    if self.fd < 0 then return end
    local fd = self.fd
    self.fd = -1
    local _, _ = sys.close(fd)
  end

  function __close(self)
    self:close()
  end
end

local record Fs
  --- What a path is and what it holds.
  Stat: sys.Stat

  --- What a path is, as a [`Stat`]'s `kind` and [`Fs.walk`]'s `skip`
  --- name it: [`sys.Kind`]'s members. Comparing a `Stat`'s `kind`, or a
  --- `skip`'s third parameter, with a name outside them (`"directory"`)
  --- is a compile error, the parameter left untyped or declared
  --- [`Fs.Kind`], since a function literal's untyped parameter is the
  --- type its callee declares.
  type Kind = sys.Kind

  --- How [`Fs.walk`] walks.
  record WalkOptions
    --- Take each link for what it leads to, as `find -L root -type f`
    --- lists them: a link to a file is listed as a file, under the
    --- link's own path, and a link to a directory is walked into. A
    --- link that leads nowhere (or to a device, a socket or a pipe) is
    --- not listed. A directory already being walked, reached again
    --- through a link (`loop -> .`), is not walked a second time, so a
    --- loop ends the walk of that branch rather than failing it. As with
    --- `find -L`, a file reached along several paths (a diamond of
    --- links) is listed once per path, and a link to a directory above
    --- the root is walked in full, but for the directories the walk is
    --- already inside. `skip` is asked before a link is followed, so it
    --- is told `"link"` and may refuse one. Each directory, and each
    --- link, is stat'd. Default false.
    follow?: boolean
    --- Asked of each entry (its relative path, its bare name, its
    --- [`Fs.Kind`]); true leaves it out, and a directory's whole tree.
    skip?: function(string, string, Fs.Kind): boolean
  end

  --- What [`Fs.status`] finds at a path: whether anything is there,
  --- whether it is a directory, and its [`Stat`] when it is there. A
  --- missing path is a Status, not a failure.
  type Status = Status

  --- What takes bytes a chunk at a time, as [`cosmic.stream`]
  --- describes it: [`Stream.Writer`] is this type, declared here because
  --- that module requires this one.
  interface Writer
    --- Takes one chunk; nil and a [`Failure`] when it cannot.
    write: function(Writer, Codec.Bytes): (true) | (nil, Failure)
    --- Commits what was written. Safe to call more than once.
    close: function(Writer): (true) | (nil, Failure)
    --- Discards what was written, where that means anything. Safe to
    --- call more than once.
    abort: function(Writer): (true) | (nil, Failure)
  end

  --- A file at a path being written, as [`Fs.create`] and
  --- [`Fs.output`] return it: a [`Writer`] that can also `sync`. Its
  --- bytes go to a temporary neighbor, which `close` renames onto the
  --- path and `abort` removes, leaving the path as it was. Where
  --- [`Fs.output`] writes the path in place there is no neighbor: both
  --- only close it, and what was written stays. `abort` always returns
  --- true. Every failure names the path, never the neighbor, and is
  --- sticky but [`set_mtime`]'s: every later `write`, `sync` and `close`
  --- returns it.
  interface Staged is Writer
    --- Flushes what was written to storage, so that the rename `close`
    --- makes cannot reach it before the data does. After the last
    --- `write`, it has `close` flush the name as well
    --- ([`Fs.sync_dir`]): once `close` returns true, a loss of power
    --- leaves the new file at the path. Where that flush fails, `close`
    --- fails with the new file in place, though a loss of power may undo it.
    sync: function(Staged): (true) | (nil, Failure)
    --- Sets the file's modification time, as [`Fs.set_mtime`] takes it,
    --- before `close` puts the file at its path. Call it after the last
    --- `write`, since a write sets the time to now. Its own failure is
    --- not sticky: the bytes are whole, and `close` still keeps them.
    --- Where [`Fs.output`] writes the path in place, the time of what is
    --- there changes at once.
    set_mtime: function(Staged, seconds: integer, ns?: integer): (true) | (nil, Failure)
  end

  --- A directory held by a descriptor, as [`Fs.dir`] opens it.
  type Dir = Dir

  --- What [`Fs.cache_dir`], [`Fs.program_cache_dir`] and
  --- [`Fs.data_dir`] read.
  record CacheOptions
    --- The variables to read (`XDG_CACHE_HOME` or `XDG_DATA_HOME`, and
    --- `HOME`), by name; the process's own when nil.
    environment?: {string:string}
    --- Whether to make and check the directory; true when nil. With
    --- false, only the name is returned.
    make?: boolean
  end

  type Scratch = Scratch

  --- A file [`Fs.open_read`] or [`Fs.open_write`] opened.
  type File = File

  --- Bytes read by position, from a string or a file, as
  --- [`Fs.positional`] and [`Fs.positional_string`] make them. A file is
  --- read a window at a time, so it is never held whole.
  record Positional
    --- How many bytes there are.
    size: integer
    --- Up to `count` bytes from the 0-based `offset`, fewer at the end and
    --- "" past it; or nil and a [`Failure`] when the read fails.
    read_at: function(offset: integer, count: integer): (string) | (nil, Failure)
    --- The bytes from `i` to `j`, as `string.sub` takes them. A read that
    --- fails gives "", and `failed` gives the first such failure, so a
    --- caller that reads many times checks once.
    sub: function(i: integer, j: integer): string
    --- The first failure of a read, or nil.
    failed: function(): Failure?
    --- Ends the reads: each read after it fails, since the descriptor
    --- may name another file by then. It does not close the descriptor.
    close: function()
  end

  --- Standard input, descriptor 0.
  stdin: File
  --- Standard output, descriptor 1.
  stdout: File
  --- Standard error, descriptor 2.
  stderr: File
end

--- The most bytes a file's [`Fs.Positional`] holds at once, but for one
--- read longer than it.
local POSITIONAL_WINDOW <const> = 1 << 20

--- The bytes of `s`, by position.
---
---     local bytes = Fs.positional_string("hello")
---     print(bytes.sub(2, 3), bytes.read_at(4, 10)) -- el  o
---
--- Returns reads of them.
function Fs.positional_string(s: string): Fs.Positional
  local closed = false
  local failure: Failure? = nil
  local function shut(): Failure
    local why = Failure.new("the positional reader is closed")
    if failure == nil then failure = why end
    return why
  end
  return {
    size = #s,
    read_at = function(offset: integer, count: integer): (string) | (nil, Failure)
      if closed then return nil, shut() end
      if offset < 0 then
        local why = Failure.new("a read before the start")
        if failure == nil then failure = why end
        return nil, why
      end
      if count > #s - offset then count = #s - offset end
      if count <= 0 then return "" end
      return s:sub(offset + 1, offset + count)
    end,
    sub = function(i: integer, j: integer): string
      if closed then
        shut()
        return ""
      end
      return s:sub(i, j)
    end,
    failed = function(): Failure? return failure end,
    close = function() closed = true end,
  }
end

--- The first `size` bytes of the file `fd`, by position; `what` names it in
--- a failure. The descriptor stays its caller's to close, after the reads.
--- `sub` keeps a window of the file: a read that goes on from the last one
--- reads a window ahead, and one elsewhere reads what it asks for alone, so
--- reads that jump about cost no more than they take. `read_at` reads what
--- it asks for alone.
---
---     local file = assert(Fs.open_read(path))
---     local bytes = Fs.positional(file.fd, assert(Fs.stat(path)).size, path)
---     local magic = bytes.sub(1, 4)
---     if bytes.failed() ~= nil then return nil, bytes.failed() end
function Fs.positional(fd: integer, size: integer, what: string): Fs.Positional
  local window = ""
  local start = 1
  -- Where the last read ended.
  local last = 0
  local closed = false
  local failure: Failure? = nil
  local function fail(why: Failure)
    if failure == nil then failure = why end
  end
  local function read_at(offset: integer, count: integer): (string) | (nil, Failure)
    if closed then
      local why = Failure.new("the positional reader is closed", what)
      fail(why)
      return nil, why
    end
    if offset < 0 then
      local why = Failure.new("a read before the start", what)
      fail(why)
      return nil, why
    end
    if count > size - offset then count = size - offset end
    if count <= 0 then return "" end
    local got, trouble = Fs.take_at(fd, count, offset, what)
    if got == nil then
      fail(trouble)
      return nil, trouble
    end
    return got
  end
  local function sub(i: integer, j: integer): string
    if j > size then j = size end
    if i < 1 then i = 1 end
    if j < i then return "" end
    if i >= start and j < start + #window then
      last = j
      return window:sub(i - start + 1, j - start + 1)
    end
    local n = j - i + 1
    local onward = i == last + 1 or (i >= start and i < start + #window)
    last = j
    local want = if onward then math.max(n, math.min(POSITIONAL_WINDOW, size - i + 1)) else n end
    local got = read_at(i - 1, want)
    if got == nil then return "" end
    window, start = got, i
    -- A read of just the bytes asked for is that read, not a copy.
    if #got == n then return got end
    return window:sub(1, n)
  end
  return {
    size = size,
    read_at = read_at,
    sub = sub,
    failed = function(): Failure? return failure end,
    close = function()
      closed = true
      window = ""
    end,
  }
end

--- Reads the whole of a file as bytes, loading it in one call. Use this for
--- the common io.open/io.read or io.lines case when streaming and Lua file
--- handles are unnecessary. It returns the bytes alone, or nil and a
--- [`Failure`] that names `path` and the errno that says why
--- (`why.errno == sys.ENOENT` for a file that is not there).
---
--- With `max_bytes`, it reads at most that many bytes: a file that grows
--- while it is read (a log another process appends to) gives the bytes
--- up to `max_bytes`, not a read that never reaches its end.
function Fs.read(path: string, max_bytes?: integer): (string) | (nil, Failure)
  local held <close>: Descriptor = { fd = -1 }
  local fd, why, errno = sys.open(path, sys.O_RDONLY)
  if fd == nil then
    return nil, Failure.of_errno(errno, why, path)
  end
  held.fd = fd
  local data, trouble = read_fd(fd, path, max_bytes)
  if data == nil then return nil, trouble end
  return data
end

-- How an object of this module is made: see the note on objects in
-- cosmic/stream.tl.

--- Remembers `why` and `errno` as the file's Failure, naming the caller's path: a
--- failure is sticky, and never names the temporary file, which the
--- caller never chose and which is gone when it reads the message.
local function failing(self: StagedFile, why: string, errno: integer): Failure
  local failure = Failure.of_errno(errno, why, self.path)
  self.failure = failure
  return failure
end

--- Removes the temporary file, where there is one.
local function discard(self: StagedFile)
  local temporary = self.temporary
  if temporary ~= nil then local _, _ = sys.unlink(temporary) end
end

--- Raises, at the caller of the function that calls this, for nanoseconds
--- that are no part of a second.
local function check_nanoseconds(ns: integer?)
  if ns ~= nil and (ns < 0 or ns >= 1000000000) then
    error("fs: nanoseconds are outside [0, 1e9)", 3)
  end
end

--- The bytes, and the pieces, a [`StagedFile`] holds back at the most.
local HELD_BYTES <const>, HELD_PIECES <const> = 65536, 1024

--- Writes what `self` holds back.
local function write_held(self: StagedFile): (true) | (nil, Failure)
  if self.held_bytes == 0 then return true end
  local data = table.concat(self.held)
  self.held, self.held_bytes = {}, 0
  local ok, why, errno = write_all(self.fd, data, "")
  if not ok then return nil, failing(self, why, errno) end
  return true
end

--- What [`Fs.create`] and [`Fs.output`] return: its methods live on the
--- record's own table, so creating a file costs a table, not four closures.
local class StagedFile is Fs.Staged
  path: string
  fd: integer
  -- The temporary neighbor `fd` writes, renamed onto `path` by `close`;
  -- nil where `fd` writes `path` in place.
  temporary?: string
  -- nil until a call fails.
  mut failure?: Failure
  mut closed: boolean
  -- Small writes to the temporary file, held back to be written together, and how many bytes they are. No one can
  -- read that file, so only its writer could tell; where `fd` writes `path` in place none are held.
  mut held: mut {string}
  mut held_bytes: integer
  -- Whether `sync` was called since the last write: `close` then keeps the name too.
  mut synced: boolean

  function write(self, data: string): (true) | (nil, Failure)
    if self.closed then return nil, Failure.new("the file is closed", self.path) end
    local failed = self.failure
    if failed ~= nil then return nil, failed end
    self.synced = false
    if data == "" then return true end
    if self.temporary ~= nil and #data < HELD_BYTES then
      local held, bytes = self.held, self.held_bytes + #data
      held[#held + 1] = data
      self.held_bytes = bytes
      if bytes < HELD_BYTES and #held < HELD_PIECES then return true end
      return write_held(self)
    end
    if self.held_bytes > 0 then
      local written, trouble = write_held(self)
      if written == nil then return nil, trouble end
    end
    local ok, why, errno = write_all(self.fd, data, "")
    if not ok then return nil, failing(self, why, errno) end
    return true
  end

  function sync(self): (true) | (nil, Failure)
    if self.closed then return nil, Failure.new("the file is closed", self.path) end
    local failed = self.failure
    if failed ~= nil then return nil, failed end
    local written, trouble = write_held(self)
    if written == nil then return nil, trouble end
    local ok, why, errno = flush(self.fd)
    if not ok then return nil, failing(self, why, errno) end
    self.synced = true
    return true
  end

  function set_mtime(self, seconds: integer, ns?: integer): (true) | (nil, Failure)
    check_nanoseconds(ns)
    if self.closed then return nil, Failure.new("the file is closed", self.path) end
    local failed = self.failure
    if failed ~= nil then return nil, failed end
    local written, trouble = write_held(self)
    if written == nil then return nil, trouble end
    local set, _, errno = sys.futimens(self.fd, nil, nil, seconds, ns)
    if not set then return nil, Failure.system(errno, self.path) end
    return true
  end

  function abort(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    local _, _ = sys.close(self.fd)
    discard(self)
    return true
  end

  function close(self): (true) | (nil, Failure)
    local failed = self.failure
    if self.closed then
      if failed ~= nil then return nil, failed end
      return true
    end
    -- Before it counts as closed: a write out of memory raises, and leaves `abort` the file to clean up.
    if failed == nil then
      local written, trouble = write_held(self)
      if written == nil then failed = trouble end
    end
    self.closed = true
    local closed, close_why, close_errno = sys.close(self.fd)
    if failed == nil and not closed then failed = failing(self, close_why, close_errno) end
    local temporary = self.temporary
    if failed == nil and temporary ~= nil then
      local moved, why, errno = sys.rename(temporary, self.path)
      if not moved then failed = failing(self, why, errno) end
    end
    if failed ~= nil then
      discard(self)
      return nil, failed
    end
    if self.synced and temporary ~= nil then
      local kept, unkept = Fs.sync_dir(Fs.dirname(self.path))
      if not kept then
        self.failure = unkept
        return nil, unkept
      end
    end
    return true
  end
end

--- Whether a file of `kind` takes bytes where it is, so that a rename
--- onto it would put a regular file in its place: a device or a FIFO.
local function in_place_kind(kind: sys.Kind): boolean
  return kind == "char" or kind == "block" or kind == "fifo"
end

--- Whether `path` names one of the process's own descriptors through a
--- link the system keeps (`/dev/stdout`, `/dev/stderr`, `/dev/fd/1`,
--- `/proc/self/fd/1`): a name no one plants, which [`Fs.output`] follows.
local function descriptor_name(path: string): boolean
  return path == "/dev/stdout" or path == "/dev/stderr" or path:match("^/dev/fd/%d+$") ~= nil or
    path:match("^/proc/self/fd/%d+$") ~= nil
end

--- What a refusal calls a file of `kind`, as [`sys.lstat`] names it.
local KIND_WORDS <const>: {string:string} = {
  char = "character device", block = "block device", fifo = "FIFO", socket = "socket",
}

--- Why [`Fs.create`] refuses `path`: it names a device, a FIFO or a
--- socket, or a link to one, which the rename onto it would replace with
--- a regular file (the root's `/dev/null`, say). Nil for a regular file,
--- a directory, a link to either, or nothing, which take the rename (a
--- directory fails it).
local function replaces_special(path: string): Failure?
  local st, _ = sys.lstat(path)
  if st == nil or st.kind == "file" or st.kind == "dir" then return nil end
  if st.kind == "link" and descriptor_name(path) then
    return Failure.new("one of the process's own descriptors, which writing a file here would " ..
        "replace with a regular file", path)
  end
  if st.kind == "link" then
    local target, _ = sys.stat(path)
    if target == nil or target.kind == "file" or target.kind == "dir" then return nil end
    local words = KIND_WORDS[target.kind] or target.kind
    return Failure.new("a link to a " .. words .. ", which writing a file here would replace " ..
        "with a regular file; name the " .. words .. " itself", path)
  end
  local words = KIND_WORDS[st.kind]
  if words == nil then return nil end
  return Failure.new("a " .. words .. ", which writing a file here would replace with a regular file", path)
end

--- Why [`Fs.create`] refuses to write a file at `path`: a device, a FIFO or a socket there, a link to one, or one
--- of the process's own descriptors, which its rename would replace with a regular file; nil where it would not
--- refuse for that. A caller that writes elsewhere and moves the file to `path` later asks it first.
function Fs.create_refusal(path: string): Failure?
  return replaces_special(path)
end

--- The file [`Fs.create`] starts, as its own class, so [`Fs.write`] reads
--- its failure as a value.
local function staged_file(path: string, mode?: integer): (StagedFile) | (nil, Failure)
  local refused = replaces_special(path)
  if refused ~= nil then return nil, refused end
  local temporary, why, errno = sys.open_temporary(path, mode or 0x1a4)
  if temporary == nil then return nil, Failure.of_errno(errno, why, path) end
  local staged: StagedFile = {
    path = path, fd = temporary.fd, temporary = temporary.path, failure = nil, closed = false, synced = false,
    held = {}, held_bytes = 0,
  }
  return staged
end

--- Starts writing a file at `path`: bytes go to a new temporary neighbor,
--- created exclusively (so two writers never share one and a planted
--- symlink is never followed), which `close` renames onto `path`, so a
--- reader of `path` sees the old contents or the new, never a mix. A
--- failure before the rename, or `abort`, leaves `path` as it was and removes the
--- temporary file. Small writes are held back and written together, so
--- a later `write`, `sync` or `close` may be the one that reports a
--- full disk. The file is always a new one, so it gets `mode`
--- (default 0644, less the umask) and never keeps an existing file's
--- mode. Nothing is synced unless `sync` is called: without it a loss of
--- power can leave the old contents, the new, or a cut, zeroed or empty file. Call it
--- before `close` for a file that must not be lost. It returns nil and a Failure naming `path`
--- when the temporary file cannot be made, or when `path` names a
--- device, a FIFO or a socket, a link to one, or one of the process's own
--- descriptors (`/dev/stdout`), which the rename would replace with a
--- regular file: [`Fs.output`] writes those in place, for an output a
--- person names. [`Stream.create`] is this, as a [`cosmic.stream`]
--- Writer.
function Fs.create(path: string, mode?: integer): (Fs.Staged) | (nil, Failure)
  local staged, why = staged_file(path, mode)
  if staged == nil then return nil, why end
  return staged
end

--- Writes `data` to `path` through a temporary file and a rename, in
--- place of io.open/io.write: [`Fs.create`], one write and the close. A
--- reader sees the old contents or the new, never a mix, and a
--- failure before the rename leaves the old file. The file is always a
--- new one, so it gets `mode` (default 0644, less the umask) and never
--- keeps an existing file's mode. Nothing is synced, so a loss of power
--- can leave the old contents, the new, or a cut, zeroed or empty file: for one that
--- must not be lost, use [`Fs.save`]. A device, FIFO or socket at `path` is refused,
--- as [`Fs.create`] says. Returns true, or nil and a [`Failure`] that
--- names `path` and the errno.
function Fs.write(path: string, data: string, mode?: integer): (true) | (nil, Failure)
  local file, trouble = staged_file(path, mode)
  if file == nil then return nil, trouble end
  -- Past `file:write`, which would hold a small one back for the close.
  local wrote, why, errno = write_all(file.fd, data, "")
  if not wrote then
    local _, _ = file:abort()
    return nil, Failure.of_errno(errno, why, path)
  end
  return file:close()
end

--- Writes `data` to `path` as [`Fs.write`] does, and flushes the bytes and the name to storage: once it returns true,
--- a loss of power leaves `data` at `path`, and before that it leaves the old contents. For state that must not be
--- lost, such as a key or a program's own records; it costs a wait for the disk, which [`Fs.write`] does not.
--- A failure leaves the old contents, or, where only the flush of the name failed, `data`, which may yet be undone.
--- The directory itself must be there to stay: one just made needs a [`Fs.sync_dir`] of its parent.
--- On macOS a sync ends at the drive, which may lose what is still in its own cache.
---
---     assert(Fs.save(dir .. "/state.json", text, 0x180))
function Fs.save(path: string, data: string, mode?: integer): (true) | (nil, Failure)
  local file, trouble = staged_file(path, mode)
  if file == nil then return nil, trouble end
  local ok, why = file:write(data)
  if ok ~= nil then ok, why = file:sync() end
  if ok == nil then
    local _, _ = file:abort()
    return nil, why!
  end
  return file:close()
end

--- Writes all of `data` to `fd` and flushes it to storage.
local function write_synced(fd: integer, data: string): (true) | (false, string, integer)
  local wrote, why, errno = write_all(fd, data, "")
  if not wrote then return false, why, errno end
  return flush(fd)
end

--- Flushes the names in the directory `path` to storage: a file made, moved or removed there stays so through a loss
--- of power, which a sync of the file alone does not promise. A directory this process may not read, and a file system
--- that flushes no directory, are passed over: there is no more to ask of them.
function Fs.sync_dir(path: string): (true) | (nil, Failure)
  local fd, why, errno = sys.open(path .. "/.", sys.O_RDONLY)
  if fd == nil then
    if errno == sys.EACCES or errno == sys.EPERM then return true end
    return nil, Failure.of_errno(errno, why, path)
  end
  local synced, sync_why, sync_errno = flush(fd)
  local _, _ = sys.close(fd)
  if not synced then return nil, Failure.of_errno(sync_errno, sync_why, path) end
  return true
end

--- Keeps the name of `path`, a file just made, and removes the file where it cannot: a failure leaves no file.
local function keep_new(path: string): (true) | (nil, Failure)
  local ok, why = Fs.sync_dir(Fs.dirname(path))
  if ok ~= nil then return true end
  local _, _ = sys.unlink(path)
  return nil, why
end

--- Makes `path` with an exclusive create and writes `data` to it, for a file
--- system with neither a move that never replaces nor a hard link; the name is removed if the write fails.
local function exclusive_write(path: string, data: string, mode?: integer): (true) | (nil, Failure)
  local fd, why, errno = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, mode or 420)
  if fd == nil then return nil, Failure.of_errno(errno, why, path) end
  local wrote, write_why, write_errno = write_synced(fd, data)
  local closed, close_why, close_errno = sys.close(fd)
  if not wrote then
    local _, _ = sys.unlink(path)
    return nil, Failure.of_errno(write_errno, write_why, path)
  end
  if not closed then
    local _, _ = sys.unlink(path)
    return nil, Failure.of_errno(close_errno, close_why, path)
  end
  return keep_new(path)
end

--- Writes `data` to a new file at `path` through a temporary neighbor and a
--- move that never replaces, so a crash or a loss of power mid-write leaves no cut file at `path` and a name
--- there already, a link included, is never replaced or written through:
--- the failure is EEXIST (`why.errno == sys.EEXIST`) and the temporary file
--- is gone. The file gets `mode` (default 0644, less the umask). The bytes and
--- the name are synced, since the first write of `path` is the last: a file a loss of power left empty would
--- stay so. Where a file system has no such move and takes no hard link in its
--- place (EPERM, EOPNOTSUPP, EXDEV), the file is made in place with an exclusive create instead, and
--- removed again if its write fails. Returns true, or nil and a
--- [`Failure`] that names `path` and the errno.
function Fs.write_new(path: string, data: string, mode?: integer): (true) | (nil, Failure)
  local file, trouble = staged_file(path, mode)
  if file == nil then return nil, trouble end
  local temporary = file.temporary!
  local wrote, write_why, write_errno = write_synced(file.fd, data)
  local closed, close_why, close_errno = sys.close(file.fd)
  file.closed = true
  local why, errno = "", 0
  if not wrote then
    why, errno = write_why, write_errno
  elseif not closed then
    why, errno = close_why, close_errno
  else
    local moved, move_why, move_errno = sys.rename_new(temporary, path)
    if moved then return keep_new(path) end
    why, errno = move_why, move_errno
    if errno == sys.EPERM or errno == sys.EOPNOTSUPP or errno == sys.EXDEV then
      local _, _ = sys.unlink(temporary)
      return exclusive_write(path, data, mode)
    end
  end
  local _, _ = sys.unlink(temporary)
  return nil, Failure.of_errno(errno, why, path)
end

--- Whether [`Fs.output`] writes `path` in place: a device or a FIFO
--- itself (never a link to one, which may be planted), or one of the
--- process's own descriptors by its system name (`/dev/stdout`,
--- `/dev/stderr`, `/dev/fd/<n>`, `/proc/self/fd/<n>`). False where
--- nothing is there or anything else is; nil and a [`Failure`] where
--- `path` cannot be looked at.
function Fs.in_place(path: string): (boolean) | (nil, Failure)
  local st, why, errno = sys.lstat(path)
  if st == nil then
    if errno == sys.ENOENT then return false end
    return nil, Failure.of_errno(errno, why, path)
  end
  return in_place_kind(st.kind) or (st.kind == "link" and descriptor_name(path))
end

--- The permission bits of the file at `path`, or of the one a link there
--- names, for a new file written over it: a private file (0600) stays
--- private. The bits above them (setuid, setgid, sticky) are not kept. 0600
--- where a link's file cannot be looked at; nil where nothing is there, or
--- no regular file. Give it to [`Fs.create`], which takes the umask off it.
--- The bits alone are kept: the new file has the writer's owner and group,
--- so group bits open it to that group, not to the old file's.
function Fs.output_mode(path: string): integer?
  local there, _, errno = sys.stat(path)
  if there == nil then return if errno == sys.ENOENT then nil else 0x180 end end
  return if there.kind == "file" then there.mode & 0x1ff else nil end
end

--- Starts writing an output a person named, such as a verb's `-o`: as
--- [`Fs.create`] does, but a device, a FIFO or one of the process's own
--- descriptors ([`Fs.in_place`]) is written in place, as a shell's `>`
--- writes it, so `-o /dev/null` discards and `-o /dev/stdout` prints.
--- There is then no temporary file: `mode` is not used, nothing written
--- can be taken back, and `abort` only closes the descriptor. A FIFO's
--- open waits for a reader. A descriptor that is a regular file is
--- appended to, so a shell's `>>` holds. Without `mode`, a file written
--- over another gets [`Fs.output_mode`]'s, less the umask, so a private output stays
--- private when it is written again; a `mode` given is the file's whatever
--- was there. Nil and a [`Failure`] naming `path` when it cannot be opened.
function Fs.output(path: string, mode?: integer): (Fs.Staged) | (nil, Failure)
  local in_place, trouble = Fs.in_place(path)
  if in_place == nil then return nil, trouble end
  if not in_place then return Fs.create(path, mode or Fs.output_mode(path)) end
  local named = descriptor_name(path)
  -- A device itself is opened without following a link swapped in
  -- since the look; a descriptor's name is the system's link, followed.
  local flags = sys.O_WRONLY | sys.O_NOCTTY
  if not named then flags = flags | sys.O_NOFOLLOW end
  local fd, why, errno = sys.open(path, flags)
  if fd == nil then return nil, Failure.of_errno(errno, why, path) end
  local st, stat_why, stat_errno = sys.fstat(fd)
  local fits = st ~= nil and (in_place_kind(st.kind) or (named and st.kind == "file"))
  if st == nil or not fits then
    local _, _ = sys.close(fd)
    if st == nil then return nil, Failure.of_errno(stat_errno, stat_why, path) end
    return nil, Failure.new("a " .. (KIND_WORDS[st.kind] or st.kind) .. ", not a device or a FIFO", path)
  end
  if st.kind == "file" then
    -- Reopened through its name, the descriptor's offset and append mode
    -- are lost: appending keeps what a `>>` redirection kept.
    local _, _ = sys.close(fd)
    local reopened, reopen_why, reopen_errno = sys.open(path, sys.O_WRONLY | sys.O_NOCTTY | sys.O_APPEND)
    if reopened == nil then return nil, Failure.of_errno(reopen_errno, reopen_why, path) end
    fd = reopened
  end
  local file: StagedFile = {
    path = path, fd = fd, temporary = nil, failure = nil, closed = false, synced = false, held = {}, held_bytes = 0,
  }
  return file
end

--- Writes `data` to an output a person named ([`Fs.output`]): in place
--- for a device, a FIFO or one of the process's own descriptors, through
--- a temporary file and a rename for anything else, which without `mode`
--- keeps the permissions of a file it replaces, less the umask.
function Fs.write_output(path: string, data: string, mode?: integer): (true) | (nil, Failure)
  local file, trouble = Fs.output(path, mode)
  if file == nil then return nil, trouble end
  local wrote, write_failure = file:write(data)
  if not wrote then
    local _, _ = file:abort()
    return nil, write_failure
  end
  return file:close()
end

local class AppendFile
  mut fd: integer

  function __close(self)
    if self.fd < 0 then return end
    local fd = self.fd
    self.fd = -1
    local _, _ = sys.close(fd)
  end
end

--- Appends `data` in place, creating `path` if missing, with `mode`
--- (default 0644, less the umask). An existing file keeps its inode and
--- mode, and a symlink is followed. Empty data still creates a missing
--- file. Each write starts at the file's current end, but short writes
--- can interleave with another appender, and a failure can leave a
--- prefix appended. Nothing is synced; use [`Fs.write`] to replace a
--- file atomically instead. Returns true, or nil and a [`Failure`]
--- naming `path`; a write failure wins over a close failure.
function Fs.append(path: string, data: string, mode?: integer): (true) | (nil, Failure)
  local file <close>: AppendFile = { fd = -1 }
  local fd, open_why, open_errno = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_APPEND, mode or 0x1a4)
  if fd == nil then return nil, Failure.of_errno(open_errno, open_why, path) end
  file.fd = fd
  local ok, why, errno = write_all(fd, data, "")
  -- close can report failure after releasing the descriptor: never retry it.
  file.fd = -1
  local closed, close_why, close_errno = sys.close(fd)
  if not ok then return nil, Failure.of_errno(errno, why, path) end
  if not closed then return nil, Failure.of_errno(close_errno, close_why, path) end
  return true
end

--- Metadata for a path, or nil and a [`Failure`] that names `path`
--- and the errno that says why (`why.errno == sys.ENOENT` where nothing
--- is there). A link is followed: this describes what it leads to, and
--- [`Fs.lstat`] the link itself.
function Fs.stat(path: string): (sys.Stat) | (nil, Failure)
  local st, why, errno = sys.stat(path)
  if st == nil then return nil, Failure.of_errno(errno, why, path) end
  return st
end

--- Metadata for a path as [`Fs.stat`] gives it, but of a link itself
--- where `path` is one (`kind` is "link"), whether or not what it names
--- is there.
function Fs.lstat(path: string): (sys.Stat) | (nil, Failure)
  local st, why, errno = sys.lstat(path)
  if st == nil then return nil, Failure.of_errno(errno, why, path) end
  return st
end

--- What is at a path, looked at as [`Fs.stat`] looks: a [`Fs.Status`],
--- whose `exists` is false where nothing is there (the path or a parent
--- of it is missing, or a parent is not a directory). Any other failure
--- to look, such as a parent without search permission or a symlink
--- loop, is nil and a [`Failure`] naming the path, never a missing path.
function Fs.status(path: string): (Fs.Status) | (nil, Failure)
  local st, trouble, number = sys.stat(path)
  if st ~= nil then
    return { exists = true, is_dir = st.kind == "dir", stat = st }
  end
  if number == sys.ENOENT or number == sys.ENOTDIR then
    return { exists = false, is_dir = false }
  end
  return nil, Failure.of_errno(number, trouble, path)
end

--- `path` without its trailing slashes, scanned back from the end: a
--- pattern anchored at `$` would retry at every slash of a long run.
local function unslashed(path: string): string
  local to = #path
  while to > 0 and path:byte(to) == 47 do to = to - 1 end
  return path:sub(1, to)
end

--- Opens the directory `path` names as an [`Fs.Dir`], reached with no
--- link anywhere on its path, its last part included: a link met fails
--- with ELOOP, a part that is no directory with ENOTDIR. Each part is
--- opened from the one before it, so a link swapped in on the path
--- meanwhile is met, not followed.
---
---     local d <close> = assert(Fs.dir("/srv/data"))
---     assert(d:write("note.txt", "kept"))
---     print(assert(d:read("note.txt"))) -- kept
function Fs.dir(path: string): (Fs.Dir) | (nil, Failure)
  local fd, why, errno = sys.open_dir(path)
  if fd == nil then return nil, Failure.of_errno(errno, why, path) end
  local held: Dir = { path = unslashed(path), fd = fd }
  return held
end

--- Creates a directory and every missing directory above it, as
--- `mkdir -p` does. Each directory it makes gets `mode` (less the
--- umask, as `mkdir(2)` gives it) as it is made, so a private one is
--- never open to others for a moment. Where nil it is 0755 less the umask;
--- `mkdir -p` starts from 0777.
--- A directory that is already there keeps its mode.
function Fs.mkdirs(path: string, mode?: integer): (true) | (nil, Failure)
  path = unslashed(path)
  if path == "" then
    return true
  end
  local st, why, errno = sys.stat(path)
  if st ~= nil and st.kind == "dir" then
    return true
  end
  if st == nil and errno ~= sys.ENOENT and errno ~= sys.ENOTDIR then
    return nil, Failure.of_errno(errno, why, path)
  end
  local parent = path:match("^(.*)/[^/]+$")
  if parent ~= nil and parent ~= "" then
    local ok, trouble = Fs.mkdirs(parent, mode)
    if not ok then
      return nil, trouble
    end
  end
  -- 0o755 is the mode sys.mkdir takes where none is given.
  local made, _, number = sys.mkdir(path, mode or 493)
  if made then
    return true
  end
  if number == sys.EEXIST then
    local raced, _, race_errno = sys.stat(path)
    if raced == nil and race_errno ~= sys.ENOENT and race_errno ~= sys.ENOTDIR then
      return nil, Failure.system(race_errno, path)
    end
    if raced == nil then
      -- A link to nothing: say that something is there.
      return nil, Failure.system(number, path)
    end
    if raced.kind == "dir" then
      return true
    end
  end
  return nil, Failure.system(number, path)
end

--- The system temp directory: `TMPDIR` when it is an absolute path, and
--- `/tmp` when it is unset, empty or not absolute, as the sandbox's own
--- start takes it.
function Fs.temp_dir(): string
  local given = Env.read("TMPDIR")
  if given == nil or given:sub(1, 1) ~= "/" then return "/tmp" end
  return given
end

--- A fresh, empty temporary directory under the system temp directory
--- ([`Fs.temp_dir`]), named with `prefix` and a random suffix: `mktemp -d`.
function Fs.mkdtemp(prefix: string): (string) | (nil, Failure)
  local base = Fs.temp_dir()
  local template = base .. "/" .. prefix .. "XXXXXX"
  local path, _, errno = sys.mkdtemp(template)
  if path == nil then return nil, Failure.system(errno, template) end
  return path
end

--- A directory of this user's own at `path`, made 0700 when missing:
--- one that exists owned by another user, or writable by its group or
--- by others, is refused, since whatever such a directory holds could
--- have been put there by someone else. Its parent must exist. A
--- store of secrets (keys, tokens) checks its directory with it.
---
---     assert(Fs.private_dir(assert(Fs.mkdtemp("keys"))))
function Fs.private_dir(path: string): (true) | (nil, Failure)
  local made, why, number = sys.mkdir(path, 0x1c0)
  if not made and number ~= sys.EEXIST then
    return nil, Failure.of_errno(number, why, path)
  end
  local st, trouble, errno = sys.stat(path)
  if st == nil then
    return nil, Failure.of_errno(errno, trouble, path)
  end
  if st.kind ~= "dir" then
    return nil, Failure.new("not a directory", path)
  end
  if st.uid ~= sys.getuid() then
    return nil, Failure.new("owned by another user", path)
  end
  if (st.mode & 0x12) ~= 0 then
    return nil, Failure.new("writable by its group or others", path)
  end
  return true
end

--- The XDG base directory `variable` names in `environment` (the
--- process's own where nil), or `home_default` under `HOME`. A value
--- that is not an absolute path is not one, as the XDG spec says, and
--- is passed over; with neither absolute this is nil and a Failure,
--- naming `what`.
local function xdg_base(environment: {string:string}?, variable: string, home_default: string,
                        what: string): (string) | (nil, Failure)
  local function get(name: string): string
    if environment ~= nil then
      return environment[name] or ""
    end
    return Env.get(name) or ""
  end
  local base = get(variable)
  if base:sub(1, 1) ~= "/" then
    local home = get("HOME")
    if home:sub(1, 1) ~= "/" then
      return nil, Failure.new("fs: no " .. what .. " directory: neither " .. variable .. " nor HOME is an absolute path")
    end
    base = home .. "/" .. home_default
  end
  return base
end

--- The last of `names`, each a path under `base` below the one before.
--- With `opts.make` false it is the name alone. Otherwise `base` is made
--- where missing, and refused where another user owns it (root aside).
--- Each of `names` is made 0700 where missing, and refused where another
--- user owns it or its group or others may write to it. A refusal,
--- or a failure to make one, is nil and a Failure naming the path.
local function own_dir(base: string, names: {string}, opts?: Fs.CacheOptions): (string) | (nil, Failure)
  local last = base .. "/" .. assert(names[#names])
  if opts ~= nil and opts.make == false then
    return last
  end
  local made, trouble = Fs.mkdirs(base)
  if not made then
    return nil, trouble
  end
  local st, strouble = Fs.stat(base)
  if st == nil then
    return nil, strouble
  end
  if st.uid ~= sys.getuid() and st.uid ~= 0 then
    return nil, Failure.new("owned by another user", base)
  end
  for _, name in ipairs(names) do
    local ok, ptrouble = Fs.private_dir(base .. "/" .. name)
    if not ok then
      return nil, ptrouble
    end
  end
  return last
end

--- A Failure for a `name` that is not one directory's name: empty,
--- `.`, `..`, or holding a slash.
local function refused_name(name: string): Failure?
  if name == "" or name == "." or name == ".." or name:find("/", 1, true) ~= nil then
    return Failure.new("fs: " .. string.format("%q", name) .. " is not the name of one directory")
  end
  return nil
end

--- `$XDG_CACHE_HOME/cosmic/<tool>`, or `$HOME/.cache/cosmic/<tool>`
--- when `XDG_CACHE_HOME` is unset, empty or not absolute, created when
--- missing. What a tool keeps there it trusts on later runs, so there
--- is no shared fallback: with neither variable naming an absolute
--- path this is nil and a Failure, as it is when the base directory is
--- owned by another user (root aside), or `cosmic` or `cosmic/<tool>`
--- under it is owned by another user or writable by its group or by
--- others. The two are made 0700 when missing. `opts.environment` is
--- the variables to read, by default the process's own. With
--- `opts.make` false only the name is returned, from the environment
--- alone: nothing is made, looked at or checked, so the directory may
--- not be there. A program's own cache, outside `cosmic/`, is
--- [`Fs.program_cache_dir`].
function Fs.cache_dir(tool: string, opts?: Fs.CacheOptions): (string) | (nil, Failure)
  local environment = if opts ~= nil then opts.environment else nil end
  local base, base_trouble = xdg_base(environment, "XDG_CACHE_HOME", ".cache", "cache")
  if base == nil then
    return nil, base_trouble
  end
  return own_dir(base, { "cosmic", "cosmic/" .. tool }, opts)
end

--- `$XDG_CACHE_HOME/<name>`, or `$HOME/.cache/<name>`, the cache of the
--- program named `name`, held to what [`Fs.cache_dir`] holds its
--- directories to: made 0700 when missing, and refused where it, or the
--- base (root aside), is another user's, or it is writable by its group
--- or by others.
--- `name` is one directory's name. `opts` are [`Fs.cache_dir`]'s.
function Fs.program_cache_dir(name: string, opts?: Fs.CacheOptions): (string) | (nil, Failure)
  local refused = refused_name(name)
  if refused ~= nil then return nil, refused end
  local environment = if opts ~= nil then opts.environment else nil end
  local base, base_trouble = xdg_base(environment, "XDG_CACHE_HOME", ".cache", "cache")
  if base == nil then
    return nil, base_trouble
  end
  return own_dir(base, { name }, opts)
end

--- `$XDG_DATA_HOME/<name>`, or `$HOME/.local/share/<name>` when
--- `XDG_DATA_HOME` is unset, empty or not absolute: where the program
--- named `name` keeps what it keeps (its databases, its credentials).
--- It is made 0700 when missing, and refused, as [`Fs.cache_dir`]
--- refuses its own, where it or the base (root aside) is another user's, or it is
--- writable by its group or by others: nil and a Failure, as with neither
--- variable naming an absolute path. `name` is one directory's name.
--- `opts` are [`Fs.cache_dir`]'s: with `opts.make` false the name
--- alone.
function Fs.data_dir(name: string, opts?: Fs.CacheOptions): (string) | (nil, Failure)
  local refused = refused_name(name)
  if refused ~= nil then return nil, refused end
  local environment = if opts ~= nil then opts.environment else nil end
  local base, base_trouble = xdg_base(environment, "XDG_DATA_HOME", ".local/share", "data")
  if base == nil then
    return nil, base_trouble
  end
  return own_dir(base, { name }, opts)
end

--- Removes a file or a link, never what the link names: `unlink`. A name
--- that is already gone is not a failure. A directory is refused, even an
--- empty one, which Lua's `os.remove` takes. [`Fs.remove_tree`] removes a
--- directory.
function Fs.remove(path: string): (true) | (nil, Failure)
  local gone, why, number = sys.unlink(path)
  if gone or number == sys.ENOENT or number == sys.ENOTDIR then
    return true
  end
  return nil, Failure.of_errno(number, why, path)
end

--- Removes a path and, when it is a directory, everything under it:
--- the `rm -rf` a scratch directory wants ([`Fs.scratch`] makes one).
--- A link is removed, never followed, so nothing outside `path` is
--- touched -- not even by a process that swaps an entry for a link
--- while this walks, which is
--- removed with the rest: the walk is by descriptor, from each directory
--- to its entries. A path that is already gone is not a failure. A
--- directory that cannot be opened, or that something keeps filling,
--- fails the call, with what was removed gone. So does anything more than
--- 1000 levels below `path`, with the errno `ENAMETOOLONG`.
function Fs.remove_tree(path: string): (true) | (nil, Failure)
  local removed, why, number = sys.remove_tree(path)
  if not removed then return nil, Failure.of_errno(number, why, path) end
  return true
end

--- The names in a directory, sorted, without `.` and `..`.
local function sorted_names(entries: {string:Fs.Kind}): {string}
  local names: mut {string} = {}
  for name in pairs(entries) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

--- The entries of a directory, sorted, without `.` and `..`: `ls -A`, or
--- `readdir`.
function Fs.list(path: string): ({string}) | (nil, Failure)
  local entries, why, errno = sys.readdir(path)
  if entries == nil then return nil, Failure.of_errno(errno, why, path) end
  return sorted_names(entries)
end

--- The directories a following walk is inside, innermost first, each
--- by its device and inode.
local record Above
  key: string
  up?: Above
end

--- A directory still to list, by its path relative to the root, and
--- the directories it is inside.
local record Pending
  relative: string
  above?: Above
end

--- [`Fs.walk`], following links where `follow` is true.
local function walk(root: string, follow: boolean,
                    skip?: function(string, string, Fs.Kind): boolean): (mut {string}) | (nil, Failure)
  local found: mut {string} = {}
  local pending: mut {Pending} = { { relative = "", above = nil } }
  while #pending > 0 do
    local next_one = assert(table.remove(pending), "pending is not empty inside the loop")
    local relative = next_one.relative
    local directory = if relative == "" then root else root .. "/" .. relative end
    local above = next_one.above
    local inside = true
    if follow then
      local st, stat_why, stat_errno = sys.stat(directory)
      if st == nil then
        return nil, Failure.of_errno(stat_errno, stat_why, directory)
      end
      local key = tostring(st.dev) .. ":" .. tostring(st.ino)
      local up = above
      while up ~= nil and inside do
        inside = up.key ~= key
        up = up.up
      end
      above = { key = key, up = above }
    end
    local entries: {string:Fs.Kind} = {}
    if inside then
      local listed, list_why, list_errno = sys.readdir(directory)
      if listed == nil then
        return nil, Failure.of_errno(list_errno, list_why, directory)
      end
      entries = listed
    end
    for _, name in ipairs(sorted_names(entries)) do
      local entry = if relative == "" then name else relative .. "/" .. name end
      local kind = assert(entries[name], "name is one of sorted_names(entries)")
      if skip == nil or not skip(entry, name, kind) then
        if kind == "link" and follow then
          local st, _ = sys.stat(directory .. "/" .. name)
          kind = if st ~= nil then st.kind else "other" end
        end
        if kind == "dir" then
          pending[#pending + 1] = { relative = entry, above = above }
        elseif kind == "file" then
          found[#found + 1] = entry
        end
      end
    end
  end
  table.sort(found)
  return found
end

--- Every file under a root, as `find root -type f` lists them but
--- relative to `root`: no leading `/` or `./` (`a.txt`, `css/main.css`),
--- so `root .. "/" .. path` names the file. Only a regular file is
--- listed (`-type f`). Unless `opts.follow` ([`Fs.WalkOptions`]), a
--- link is neither listed nor walked into, and nothing is stat'd; with
--- it, the walk lists what `find -L root -type f` lists. The
--- paths are sorted bytewise, whole. `opts.skip` is asked about each
--- entry's relative path, its bare name second, and what the listing
--- says it is third, a [`Fs.Kind`] as [`Fs.stat`]'s `kind` names it
--- (`"file"`, `"dir"`, `"link"`, `"socket"` and so on), and may refuse
--- a whole directory.
function Fs.walk(root: string, opts?: Fs.WalkOptions): (mut {string}) | (nil, Failure)
  if opts == nil then return walk(root, false, nil) end
  return walk(root, opts.follow == true, opts.skip)
end

--- A fresh, private directory under `parent`, which must exist; the call
--- also makes a `.scratch-gate` file in `parent`. The directory is removed, with its
--- contents, when the result's `<close>` variable ends its scope. A
--- process that dies first leaves it, and the next call under the same
--- `parent` removes it: a directory is swept only when its owner file
--- can be locked, which no live holder allows, so the directories of
--- other live processes, even in other namespaces or containers sharing
--- `parent`, are never touched. A name the sweep does not recognize, or
--- a directory with no owner file, is left alone. The directory holds
--- one file, `owner`, so work goes in a subdirectory of it. A relative
--- `parent` gives a relative path, which a change of directory before
--- the close would point elsewhere.
---
--- The gate is locked by every call from before its sweep until the new
--- directory's owner is locked, so no sweep sees a directory whose owner
--- is not yet held. It is released before this returns, and the work in
--- the directory runs outside it. Use one `parent` for one kind of
--- scratch directory: calls under it sweep each other's.
function Fs.scratch(parent: string): (Fs.Scratch) | (nil, Failure)
  local fd, gate_why, gate_errno = sys.open(parent .. "/.scratch-gate", sys.O_RDWR | sys.O_CREAT | sys.O_NOFOLLOW, 0x180)
  if fd == nil then return nil, Failure.of_errno(gate_errno, gate_why, parent) end
  local gate <close>: Descriptor = { fd = fd }
  local locked, lock_why, lock_errno = sys.flock(gate.fd, "exclusive", -1)
  if not locked then return nil, Failure.of_errno(lock_errno, lock_why, parent) end
  local names, list_why = Fs.list(parent)
  if names == nil then return nil, list_why end
  for _, name in ipairs(names) do
    -- A name not of this form is not this function's to sweep, and one
    -- with no owner file has nothing to prove its holder dead: each
    -- removal takes `owner` last ([`remove_owned`]), so none is left so.
    if name:match("^%.scratch%.[%w]+$") then
      local path = parent .. "/" .. name
      local owner, _ = sys.open(path .. "/owner", sys.O_RDWR | sys.O_NOFOLLOW)
      if owner ~= nil then
        local probe <close>: Descriptor = { fd = owner }
        local dead, _ = sys.flock(probe.fd, "exclusive", 0)
        if dead then remove_owned(path) end
      end
    end
  end
  local path, create_why, create_errno = sys.mkdtemp(parent .. "/.scratch.XXXXXX")
  if path == nil then return nil, Failure.of_errno(create_errno, create_why, parent) end
  local owner, owner_why, owner_errno = sys.open(path .. "/owner", sys.O_RDWR | sys.O_CREAT | sys.O_EXCL, 0x180)
  if owner == nil then
    local _, _ = Fs.remove_tree(path)
    return nil, Failure.of_errno(owner_errno, owner_why, path .. "/owner")
  end
  local holding: Fs.Scratch = { path = path, owner = owner }
  local held, hold_why, hold_errno = sys.flock(owner, "exclusive", 0)
  if not held then
    local _cleanup <close> = holding
    return nil, Failure.of_errno(hold_errno, hold_why, path .. "/owner")
  end
  return holding
end

--- A path with no link and no `..` left in it: `realpath`.
function Fs.absolute(path: string): (string) | (nil, Failure)
  local resolved, why, errno = sys.realpath(path)
  if resolved == nil then return nil, Failure.of_errno(errno, why, path) end
  return resolved
end

--- Moves a name, replacing the destination if it is there; this corresponds
--- to os.rename, or `mv -T` within one file system. A failure names both:
--- its path is `from`, and its message begins "rename to" and `to`.
function Fs.rename(from: string, to: string): (true) | (nil, Failure)
  local moved, why, number = sys.rename(from, to)
  if not moved then
    if number == 0 then return nil, Failure.of_words("rename to " .. to .. ": " .. why, from) end
    return nil, Failure.system(number, from, "rename to " .. to .. ": " .. sys.errno_message(number))
  end
  return true
end

--- Sets a path's permission bits, following a link to its target:
--- `chmod`. `mode` is the bits as an integer (0x1ed for 0755), setuid,
--- setgid and sticky included; one outside 0 to 0xfff raises, since
--- the kernel would silently drop the bits it does not hold.
--- `assert(Fs.stat(path)).mode & 0xfff` reads them back.
function Fs.chmod(path: string, mode: integer): (true) | (nil, Failure)
  if mode < 0 or mode > 0xfff then
    local shown = if mode > 0 and math.tointeger(mode) ~= nil then string.format("0x%x", mode) else tostring(mode) end
    error("fs: mode " .. shown .. " is outside 0 to 0xfff", 2)
  end
  local changed, _, number = sys.chmod(path, mode)
  if not changed then
    return nil, Failure.system(number, path)
  end
  return true
end

--- Opens a file for reading, as an [`Fs.File`]: `f:read(count)` reads it
--- in pieces. `local f <close> = assert(Fs.open_read(path))` closes it on
--- every way out of the block. Most callers want [`Fs.read`]. Lua's
--- `io.open` is not there.
function Fs.open_read(path: string): (Fs.File) | (nil, Failure)
  local fd, why, errno = sys.open(path, sys.O_RDONLY)
  if fd == nil then
    return nil, Failure.of_errno(errno, why, path)
  end
  return { fd = fd }
end

--- Opens a file for writing, creating it and emptying it, and returns it
--- as an [`Fs.File`] rather than an io.open file handle: `f:write(data)`
--- writes to it, and `f:close()` or a `<close>` variable closes it.
--- Fs.write is safer when the whole replacement is available.
--- `mode` is the permission bits of a file this call creates, as an
--- integer (0x1a4 for 0644, the default), less the process's umask; an
--- existing file keeps its own.
function Fs.open_write(path: string, mode?: integer): (Fs.File) | (nil, Failure)
  local flags = sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC
  local fd, why, errno = sys.open(path, flags, mode or 0x1a4)
  if fd == nil then
    return nil, Failure.of_errno(errno, why, path)
  end
  return { fd = fd }
end

--- The [`Fs.File`] of a descriptor this process already holds (one end
--- of a pipe, one a parent passed on), to read or write it with a File's
--- methods. The File owns the descriptor from here: `f:close()` or a
--- `<close>` variable closes it, and `f:release()` gives it back.
function Fs.from_fd(fd: integer): Fs.File
  return { fd = fd }
end

--- Reads `count` bytes of a descriptor from the 0-based `offset`, all of
--- them, without moving its offset; a file that ends first is a failure.
--- `what` names the file in a failure: its path.
---
---     local file = assert(Fs.open_read(path))
---     local magic = assert(Fs.take_at(file.fd, 4, 0, path))
---
--- `fd` is an open descriptor of the file.
function Fs.take_at(fd: integer, count: integer, offset: integer, what: string): (string) | (nil, Failure)
  local parts: mut {string} = {}
  local got = 0
  while got < count do
    local data, _, errno = sys.pread(fd, count - got, offset + got)
    if data == nil then return nil, Failure.system(errno, what) end
    if #data == 0 then return nil, Failure.new("the file ends early", what) end
    -- One read of all of it is that string, not a copy.
    if got == 0 and #data == count then return data end
    parts[#parts + 1] = data
    got = got + #data
  end
  return table.concat(parts)
end

--- Creates a symbolic link at `path` pointing at `target`, which is
--- stored verbatim and never resolved: `ln -s target path`.
function Fs.symlink(target: string, path: string): (true) | (nil, Failure)
  local made, _, number = sys.symlink(target, path)
  if not made then
    return nil, Failure.system(number, path)
  end
  return true
end

--- The target of a symbolic link.
function Fs.readlink(path: string): (string) | (nil, Failure)
  local target, _, errno = sys.readlink(path)
  if target == nil then return nil, Failure.system(errno, path) end
  return target
end

--- Sets a path's modification time to `seconds` since the epoch and
--- `ns` nanoseconds after them (default 0), the shape a `Stat` reports
--- it in (`st.mtime`, `st.mtime_ns`), leaving its access time as it
--- is, as `touch -h -m -d` does. Changes the link itself, not its
--- target. `ns` outside [0, 1e9) raises.
function Fs.set_mtime(path: string, seconds: integer, ns?: integer): (true) | (nil, Failure)
  check_nanoseconds(ns)
  local set, _, number = sys.utimensat(path, nil, nil, seconds, ns)
  if not set then
    return nil, Failure.system(number, path)
  end
  return true
end

--- Copies one regular file's bytes, in the kernel where it does that
--- (Linux, between most file systems), else a chunk at a time, so a large
--- file is never held in memory whole.
local function copy_bytes(from: string, to: string): (true) | (nil, Failure)
  -- A source swapped for a link, a named pipe or a terminal since its
  -- lstat is refused rather than followed, waited on for a writer, or
  -- taken as this process's terminal.
  local input, open_why, open_errno = sys.open(from,
    sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_NONBLOCK | sys.O_NOCTTY)
  if input == nil then return nil, Failure.of_errno(open_errno, open_why, from) end
  local st, _, stat_errno = sys.fstat(input)
  if st == nil or st.kind ~= "file" then
    local _, _ = sys.close(input)
    if st == nil then return nil, Failure.system(stat_errno, from) end
    return nil, Failure.new("no longer a regular file", from)
  end
  -- Exclusive: a name that appeared since the target was checked, a
  -- planted link included, is refused rather than written through.
  local output, _, create_errno = sys.open(to,
    sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, 0x180)
  if output == nil then
    local _, _ = sys.close(input)
    return nil, Failure.system(create_errno, to)
  end
  local failure: Failure? = nil
  -- Both descriptors move past what the kernel copied, so the loop after
  -- goes on from there. It has nothing left to copy where the kernel
  -- reached the end, copies what the kernel does not (another system or
  -- file system, a sandbox that refuses the call, a /proc file, which
  -- says it holds nothing), and meets a failing disk's or a full one's
  -- error itself.
  while true do
    local copied, _, _ = sys.copy_file_range(input, output, 1 << 30)
    if copied == nil or copied == 0 then break end
  end
  while true do
    local chunk, _, read_errno = sys.read(input, 1 << 20)
    if chunk == nil then
      failure = Failure.system(read_errno, from)
      break
    end
    if chunk == "" then break end
    local put, put_why, put_errno = write_all(output, chunk, "")
    if not put then
      failure = Failure.of_errno(put_errno, put_why, to)
      break
    end
  end
  -- A read-only source has nothing to lose in closing.
  local _, _ = sys.close(input)
  local closed, close_why, close_errno = sys.close(output)
  if failure ~= nil then return nil, failure end
  if not closed then return nil, Failure.of_errno(close_errno, close_why, to) end
  return true
end

--- Copies the tree at `from` to a new `to`, as `cp -Rp` does: each
--- regular file's bytes, each directory, and each symbolic link as a
--- link to the same target, never followed. A regular file that has
--- several names in the tree (hard links) is one file in the copy, linked
--- as it was; a symbolic link is copied apart for each name. Every
--- permission bit is kept, the umask not applied, except setuid and
--- setgid, which are dropped. The copy belongs to whoever makes it, but
--- that one made by root (effective user 0) gives each entry the owner
--- and group the source has, where the system lets it: root of a user
--- namespace, or without CAP_CHOWN, keeps the copy as its own. Each access and modification time is
--- kept to the nanosecond, as the source's own `lstat` read it before
--- the copy. `to` must not exist yet. It may lie inside `from`, at any
--- depth: each directory the copy makes is passed over where the walk
--- meets it in `from`, so the copy holds `from` as it was, without
--- itself. An entry that is no file, directory or symbolic link (a
--- device, a socket, a named pipe) stops the copy with its path, and a
--- copy that stops leaves what it made so far in place.
function Fs.copy_tree(from: string, to: string): (true) | (nil, Failure)
  local present, absent, number = sys.lstat(to)
  if present ~= nil then
    return nil, Failure.system(sys.EEXIST, to)
  elseif number ~= sys.ENOENT then
    return nil, Failure.of_errno(number, absent, to)
  end
  -- The first copy of each file with more than one name, by its source's
  -- device and inode, which a later name of it links to.
  local copied_as: mut {string: string} = {}
  -- Each directory the copy made, by device and inode: a `to` inside
  -- `from` is met again by the walk, and copying it would never end.
  local made_dirs: mut {string: boolean} = {}
  local as_root = sys.geteuid() == 0
  -- Gives `target` the owner of `st`, as root may; one refused EPERM or
  -- EINVAL (an id the namespace does not map) gives no later entry one.
  local function own(target: string, st: sys.Stat): (true) | (nil, Failure)
    if not as_root then return true end
    local owned, _, own_errno = sys.lchown(target, st.uid, st.gid)
    if owned then return true end
    if own_errno == sys.EPERM or own_errno == sys.EINVAL then
      as_root = false
      return true
    end
    return nil, Failure.system(own_errno, target)
  end
  local function copy(source: string, target: string): (true) | (nil, Failure)
    local st, stat_why, stat_errno = sys.lstat(source)
    if st == nil then return nil, Failure.of_errno(stat_errno, stat_why, source) end
    local permissions = st.mode & 0x3ff
    local identity = tostring(st.dev) .. ":" .. tostring(st.ino)
    if st.kind == "dir" and made_dirs[identity] == true then return true end
    local first = if st.kind == "file" and st.nlink > 1 then copied_as[identity] else nil end
    if first ~= nil then
      -- Its owner, mode and times are the first copy's already.
      local linked, _, link_errno = sys.link(first, target)
      if not linked then return nil, Failure.system(link_errno, target) end
      return true
    end
    if st.kind == "link" then
      local target_of, link_why = Fs.readlink(source)
      if target_of == nil then return nil, link_why end
      local linked, symlink_why = Fs.symlink(target_of, target)
      if not linked then return nil, symlink_why end
      local owned, own_why = own(target, st)
      if not owned then return nil, own_why end
    elseif st.kind == "file" then
      local copied, copy_why = copy_bytes(source, target)
      if not copied then return nil, copy_why end
      if st.nlink > 1 then copied_as[identity] = target end
      -- The owner before the mode: a change of owner may clear mode bits.
      local owned, own_why = own(target, st)
      if not owned then return nil, own_why end
      local changed, chmod_why = Fs.chmod(target, permissions)
      if not changed then return nil, chmod_why end
    elseif st.kind == "dir" then
      local entries, list_why, list_errno = sys.readdir(source)
      if entries == nil then return nil, Failure.of_errno(list_errno, list_why, source) end
      local made, _, mkdir_errno = sys.mkdir(target, 0x1c0)
      if not made then return nil, Failure.system(mkdir_errno, target) end
      local made_st, _, made_errno = sys.lstat(target)
      if made_st == nil then return nil, Failure.system(made_errno, target) end
      made_dirs[tostring(made_st.dev) .. ":" .. tostring(made_st.ino)] = true
      for _, name in ipairs(sorted_names(entries)) do
        local copied, why = copy(source .. "/" .. name, target .. "/" .. name)
        if not copied then return nil, why end
      end
      local owned, own_why = own(target, st)
      if not owned then return nil, own_why end
      -- The directory's own mode last, so a read-only one still took
      -- its entries.
      local changed, chmod_why = Fs.chmod(target, permissions)
      if not changed then return nil, chmod_why end
    else
      return nil, Failure.new("not a file, directory or symbolic link", source)
    end
    local timed, _, time_errno = sys.utimensat(target, st.atime, st.atime_ns,
      st.mtime, st.mtime_ns)
    if not timed then return nil, Failure.system(time_errno, target) end
    return true
  end
  return copy(from, to)
end

--- The last component of a path, as basename(1) names it: trailing
--- slashes are ignored, "/" is itself, and "" stays "". Lexical: nothing
--- is read from disk.
function Fs.basename(path: string): string
  if path == "" then return "" end
  local trimmed = unslashed(path)
  if trimmed == "" then return "/" end
  local at = #trimmed
  while at > 0 and trimmed:byte(at) ~= 47 do at = at - 1 end
  return trimmed:sub(at + 1)
end

--- The directory a path names its last component in, as dirname(1)
--- prints it: trailing slashes are ignored, a bare name is in ".", and
--- "/" and a component directly under it are in "/". Lexical: nothing
--- is read from disk, and "a/.." is in "a".
function Fs.dirname(path: string): string
  local trimmed = unslashed(path)
  if trimmed == "" then
    return if path == "" then "." else "/" end
  end
  local at = #trimmed
  while at > 0 and trimmed:byte(at) ~= 47 do at = at - 1 end
  if at == 0 then return "." end
  local directory = unslashed(trimmed:sub(1, at))
  if directory == "" then return "/" end
  return directory
end

--- Whether `path` is `directory` or lies under it, comparing the text
--- component by component: "a/bc" is not within "a/b". Trailing slashes
--- on either are ignored. Lexical, so both should be written the same
--- way (absolute, or relative to one place, with no "." or ".."); an
--- empty directory holds nothing.
function Fs.within(path: string, directory: string): boolean
  if directory == "" then return false end
  local base = unslashed(directory)
  if base == "" then return path:sub(1, 1) == "/" end
  return unslashed(path) == base or path:sub(1, #base + 1) == base .. "/"
end

--- `path` relative to `directory`, lexically: "." when they are the same,
--- the rest after the directory's "/" when `path` is within it, and nil
--- and a Failure, with errno 0, when it is not.
function Fs.relative(path: string, directory: string): (string) | (nil, Failure)
  if not Fs.within(path, directory) then
    return nil, Failure.new("not within " .. directory, path)
  end
  local base = unslashed(directory)
  local from = #base + 1
  while path:byte(from) == 47 do from = from + 1 end
  local rest = unslashed(path:sub(from))
  if rest == "" then return "." end
  return rest
end

Fs.stdin = Fs.from_fd(0)
Fs.stdout = Fs.from_fd(1)
Fs.stderr = Fs.from_fd(2)

return Fs
