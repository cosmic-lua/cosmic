--- Files and directories.
---
--- Every call goes through the syscall table, so each call behaves the same on Linux and macOS.
---
--- Fallible calls that produce a value ([`Fs.read`], [`Fs.stat`], [`Fs.status`], [`Fs.list`], [`Fs.walk`],
--- [`Fs.create`], [`Fs.dir`], [`Fs.cache_dir`] and the rest) return `(T) | (nil, Failure)`. On failure, the
--- [`Failure`] gives the path and errno (0 when no system call failed, as with `relative`, which reads nothing). A
--- refusal of [`Fs.cache_dir`], [`Fs.program_cache_dir`] or [`Fs.data_dir`] before any directory is known (no
--- absolute base or a bad name) gives no path. A predicate ([`Fs.in_place`]) has the same shape, with false as a
--- valid result. Effect-only calls ([`Fs.write`], [`Fs.write_output`], [`Fs.mkdirs`], [`Fs.remove`],
--- [`Fs.remove_tree`], [`Fs.rename`], [`Fs.chmod`], [`Fs.symlink`], [`Fs.set_mtime`], [`Fs.append`] and
--- [`Fs.copy_tree`]) return `(true) | (nil, Failure)`.
---
--- [`Fs.open_read`] and [`Fs.open_write`] return an [`Fs.File`]. Read and write it in pieces with `f:read(count)` and
--- `f:write(data)`, and close it with a `<close>` variable: `local f <close> = assert(Fs.open_read(path))`. `assert`
--- narrows the `T | nil` that an opener returns to `T`, because `<close>` refuses `T | nil`. The standard streams are
--- also Files: [`Fs.stdin`], [`Fs.stdout`] and [`Fs.stderr`]. A failure from a File method gives no path.
---
--- `basename`, `dirname`, `within` and `relative` work on a path's text alone and read nothing. The first three
--- cannot fail, so each returns a plain value. `relative` returns nil and a Failure with errno 0 when the path is not
--- within the directory.
---
--- The syscall table itself is [`cosmic.sys`]. Calls this module does not wrap, such as `getcwd` (the current
--- directory), `chdir`, `pread` and `umask`, live there. `cosmic docs cosmic.sys` lists all of them.

local Env = require("cosmic.env")
local type Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Mounts = require("internal.cosmic.mounts")
local sys = require("cosmic.sys")
local Waits = require("internal.cosmic.waits")

--- Removes the scratch directory `path` ([`Fs.scratch`]) with its `owner` file last: everything else first, then
--- `owner`, then the directory. If removal fails partway, `owner` remains so the next sweep can lock it, confirm its
--- holder is dead, and try again. Removing `owner` first would leave a directory that no sweep can prove dead.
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

--- Whether `errno` says that the file or its filesystem has no such call. macOS has ENOTSUP for that, a number of its own:
--- its fsync of a pipe without a name gives it, such as the output of a program that another reads.
local function is_unsupported(errno: integer): boolean
  return errno == sys.EOPNOTSUPP or sys.errno_name(errno) == "ENOTSUP"
end

--- Flushes `fd` to storage. When fsync returns EINVAL or that it is not supported (for a device, a FIFO, or a filesystem
--- without sync), this succeeds because there is nothing to flush.
local function flush(fd: integer): (true) | (false, string, integer)
  local ok, why, errno = sys.fsync(fd)
  if ok or errno == sys.EINVAL or is_unsupported(errno) then return true end
  return false, why, errno
end

--- Writes all of `data` to `fd`. A zero-byte write fails with "`blame`write made no progress" (`blame` is "fs: " when
--- no caller names the file). Returns the errno as the third value, or 0 when no system call failed.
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

--- An open file from [`Fs.open_read`], [`Fs.open_write`], a standard stream, or [`Fs.from_fd`]. Read, write and flush
--- it with `f:read(count)`, `f:write(data)` and `f:sync()`. Close it with `f:close()` or a `<close>` variable
--- (`local f <close> = assert(Fs.open_read(path))`), so it closes on every exit from the block.
---
--- Pass `f.fd` to a call that takes a descriptor (a child's `stdout`, [`Stream.from_fd`], [`Proc.tty`]), or pass
--- `f:release()` when that call takes ownership of closing it. After `f:release()`, closing the File does nothing.
--- Once a File is closed or released, any read, sync or non-empty write fails with EBADF.
local class File
  --- The descriptor, -1 once closed or released. Leave the closing to
  --- `close`, or take it with `release`.
  mut fd: integer

  --- Releases the descriptor to the caller and returns it, or -1 if already closed or released. After this, the
  --- caller owns closing it, and neither `close` nor `<close>` closes it.
  function release(self): integer
    local fd = self.fd
    self.fd = -1
    return fd
  end

  --- Reads up to `count` bytes and returns them, `false` at end of file (as a [`Stream.Reader`] does), or nil and a
  --- Failure on error. It returns the bytes from one system read, which may be fewer than `count` before end of file.
  --- When a non-blocking descriptor has no data yet, it waits; inside a [`Poll.run`] task, other tasks run while it
  --- waits. A blocking descriptor stalls the whole program. Raises if `count` is below 1.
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

  --- Closes the descriptor and returns true, or nil and a Failure if the close fails (such as a buffered write the
  --- system could not flush). A later close does nothing and returns true.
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
  --- What [`Fs.stat`] returns for the path, present only when the path exists.
  stat?: sys.Stat
end

-- cosmic.fs reads and copies with its own loops instead of cosmic.stream. It is a harness module (in
-- internal/build/harness_epoch.tl's `library`), so requiring cosmic.stream would pull cosmic.stream, cosmic.poll,
-- cosmic.clock and their dependencies into `library`, where any edit would move every test key. cosmic.stream also
-- requires cosmic.fs, so requiring it would create a cycle.

local chunk_size = 1 << 16

--- Reads the regular file or stream `fd` from its current position, up to `limit` bytes. `named` is the path reported
--- in a failure. The caller closes `fd`.
local function read_fd(fd: integer, named: string, limit?: integer): (string) | (nil, Failure)
  -- A regular file says how big it is, so its bytes come in one read
  -- into one string of that size, or the rest in one more where a read
  -- gave less, as of a file that a program serves; chunks follow only for
  -- whatever it holds past that, or for a file that does not say (a pipe, /proc).
  local st, _ = sys.fstat(fd)
  local size = if st ~= nil and st.kind == "file" then st.size else 0 end
  local left = limit or math.maxinteger
  local parts: mut {string} = {}
  while left > 0 do
    local chunk, why, errno = sys.read(fd, math.min(math.max(size, chunk_size), left))
    if chunk == nil then return nil, Failure.of_errno(errno, why, named) end
    if #chunk == 0 then break end
    parts[#parts + 1] = chunk
    left = left - #chunk
    size = size - #chunk
  end
  -- When one read gets the whole file, return that string without copying.
  if #parts == 1 then return parts[1] end
  return table.concat(parts)
end

--- A descriptor closed when its scope ends; -1 means no descriptor. Create it before opening the descriptor so it
--- still closes if a later step raises (for example, out of memory).
local class Descriptor
  mut fd: integer

  function __close(self)
    if self.fd >= 0 then local _, _ = sys.close(self.fd) end
  end
end

--- How many temporary files [`Fs.Dir`]'s `write` made, to name the next one.
local dir_writes = 0

--- A directory held by a descriptor, returned by [`Fs.dir`]. It is opened without following links on its path, and
--- its methods act on one name in the directory at a time, never through a link. A name containing "/", or the name
--- "." or "..", fails. Use it when a check and an action on a path must reach the same file: a link swapped in on the
--- path after [`Fs.dir`] is not followed. Close it with `close`, or hold it in a `<close>` variable.
local class Dir
  --- The path it was opened by.
  path: string
  --- Its descriptor; -1 once closed. Leave it to the methods.
  mut fd: integer

  --- Returns the bytes of the file `name`, like [`Fs.read`]. Fails if `name` is not a regular file (such as a
  --- directory, a pipe, or a device). With `max_bytes`, reads at most that many bytes.
  function read(self, name: string, max_bytes?: integer): (string) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    -- Open non-blocking so a pipe swapped in at `name` is refused instead of blocking; only regular files are read.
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
      -- Independent of `name`, so a maximum-length `name` still has room for a temporary file.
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

  --- Removes the file or link `name` from this directory. A link is removed itself without following it, and a
  --- directory fails. The lookup uses the held descriptor, so swapping a parent directory for a link after opening
  --- does not redirect the removal. A missing name fails, unlike [`Fs.remove`], which treats it as removed.
  function remove(self, name: string): (true) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    local gone, why, errno = sys.unlinkat(self.fd, name)
    if not gone then return nil, Failure.of_errno(errno, why, named) end
    return true
  end

  --- Removes the empty directory `name` from this directory. Fails if `name` is a file or a link, without following
  --- links.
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

  --- Sets the permission bits of the regular file `name` (0 to 0xfff, including setuid and sticky), like
  --- [`Fs.chmod`], reached from this directory. Fails if `name` is a link or not a regular file. The file is not
  --- opened for reading, so a file with no permissions can still be changed.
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

  --- Returns the status of `name` without following a link, like [`Fs.status`].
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

  --- Returns the target of the symbolic link `name`, like [`Fs.readlink`]. Fails with EINVAL if `name` is not a link.
  function readlink(self, name: string): (string) | (nil, Failure)
    local named = self.path .. "/" .. name
    if self.fd < 0 then return nil, Failure.new("the directory is closed", named) end
    local target, why, errno = sys.readlinkat(self.fd, name)
    if target == nil then return nil, Failure.of_errno(errno, why, named) end
    return target
  end

  --- Opens the directory `name` from this directory's descriptor. Fails with ELOOP if `name` is a link.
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

  --- The kind of a path, used by [`Stat`]'s `kind` field and [`Fs.walk`]'s `skip` callback: the members of
  --- [`sys.Kind`]. Comparing a `Stat`'s `kind` or a `skip` callback's third parameter against an unknown name (such
  --- as `"directory"`) is a compile error. This holds whether the parameter is typed [`Fs.Kind`] or left untyped,
  --- since an untyped parameter in a function literal inherits the type from its callee.
  type Kind = sys.Kind

  --- How [`Fs.walk`] walks.
  record WalkOptions
    --- Follows symbolic links, like `find -L root -type f`. A link to a file is listed as a file under the link's own
    --- path, and a link to a directory is walked into. A broken link, or a link to a device, socket, or pipe, is not
    --- listed. A directory already being walked, reached again through a link (`loop -> .`), is skipped so a loop
    --- ends that branch instead of failing. As with `find -L`, a file reached through several paths (a diamond of
    --- links) is listed once per path. A link to a directory above the root is walked in full, except for the
    --- directories the walk is already inside. `skip` runs before a link is followed, so it sees `"link"` and can
    --- reject it. Each directory and each link is stat'd. Default false.
    follow?: boolean
    --- Called for each entry with its relative path, its bare name, and its [`Fs.Kind`]. Returning true omits the
    --- entry and, for a directory, its whole subtree.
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
    --- Writes one chunk, or returns nil and a [`Failure`].
    write: function(Writer, Codec.Bytes): (true) | (nil, Failure)
    --- Commits what was written. Safe to call more than once.
    close: function(Writer): (true) | (nil, Failure)
    --- Discards what was written, where that means anything. Safe to
    --- call more than once.
    abort: function(Writer): (true) | (nil, Failure)
  end

  --- A file being written at a path, returned by [`Fs.create`] and [`Fs.output`]: a [`Writer`] that can also `sync`.
  --- Its bytes go to a temporary neighbor, which `close` renames onto the path and `abort` removes, leaving the path
  --- unchanged. When [`Fs.output`] writes in place there is no neighbor, so `close` and `abort` only close the file
  --- and what was written stays. `abort` always returns true. Every failure names the path, never the neighbor.
  --- Except for [`set_mtime`], every failure is sticky: later `write`, `sync`, and `close` calls return it.
  interface Staged is Writer
    --- Flushes written data to storage before `close` renames the file into place. When called after the last
    --- `write`, `close` also flushes the directory entry ([`Fs.sync_dir`]): once `close` returns true, a power loss
    --- still leaves the new file at the path. If the directory flush fails, `close` fails with the new file in place,
    --- though a power loss may undo it.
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
    --- Returns up to `count` bytes from the 0-based `offset` (fewer at the end, "" past it), or nil and a [`Failure`]
    --- when the read fails.
    read_at: function(offset: integer, count: integer): (string) | (nil, Failure)
    --- Returns the bytes from `i` to `j`, like `string.sub`. A failed read returns "", and `failed` returns the first
    --- such failure so a caller that reads many times can check once.
    sub: function(i: integer, j: integer): string
    --- Returns the first read failure, or nil.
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

--- Maximum bytes a file's [`Fs.Positional`] holds at once, except during a single larger read.
local POSITIONAL_WINDOW <const> = 1 << 20

--- Exposes the bytes of `s` by position.
---
---     local bytes = Fs.positional_string("hello")
---     print(bytes.sub(2, 3), bytes.read_at(4, 10)) -- el  o
---
--- Returns a positional reader over `s`.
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

--- Returns a positional reader over the first `size` bytes of `fd`. `what` names the file in failures. The caller
--- closes `fd` after the reads. `sub` keeps a window of the file. A read that continues from the last one reads a
--- window ahead. A read elsewhere reads only the requested bytes, so random reads cost no more than they take.
--- `read_at` always reads only the requested bytes.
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
    -- When the read returned only the requested bytes, return it without copying.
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

--- Reads the whole file as bytes in one call. Use this for the common io.open/io.read or io.lines case when streaming
--- and Lua file handles are unnecessary. Returns the bytes, or nil and a [`Failure`] naming `path` and its errno
--- (`why.errno == sys.ENOENT` when the file is missing).
---
--- With `max_bytes`, it reads at most that many bytes. For a growing file (such as a log another process appends to),
--- it returns the bytes up to `max_bytes` instead of reading forever.
function Fs.read(path: string, max_bytes?: integer): (string) | (nil, Failure)
  local mounted = Mounts.now
  if mounted ~= nil then
    local whole, whole_why, whole_errno = mounted.whole(path, max_bytes or math.maxinteger, true)
    if whole ~= nil then return whole end
    if whole_why ~= "" then return nil, Failure.of_errno(whole_errno, whole_why, path) end
  end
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

--- Records `why` and `errno` as the file's sticky Failure, naming the caller's path. The failure never names the
--- temporary file, because the caller did not choose it and it is gone when the caller reads the message.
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

--- Raises at the caller's caller when `ns` is not part of a second.
local function check_nanoseconds(ns: integer?)
  if ns ~= nil and (ns < 0 or ns >= 1000000000) then
    error("fs: nanoseconds are outside [0, 1e9)", 3)
  end
end

--- The maximum bytes and pieces a [`StagedFile`] holds back.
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
  -- Small writes to the temporary file, held back to be written together, and their total byte count. No one can read
  -- the temporary file, so only its writer could tell. When `fd` writes `path` in place, none are held.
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
    -- Before marking `self.closed`: an out-of-memory write raises and leaves the file for `abort` to clean up.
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

--- Whether `kind` is a device or a FIFO, which takes bytes in place because a rename would replace it with a regular
--- file.
local function in_place_kind(kind: sys.Kind): boolean
  return kind == "char" or kind == "block" or kind == "fifo"
end

--- Whether `path` names one of the process's own descriptors through a system link (`/dev/stdout`, `/dev/stderr`,
--- `/dev/fd/1`, `/proc/self/fd/1`). No one can plant these names, so [`Fs.output`] follows them.
local function descriptor_name(path: string): boolean
  return path == "/dev/stdout" or path == "/dev/stderr" or path:match("^/dev/fd/%d+$") ~= nil or
    path:match("^/proc/self/fd/%d+$") ~= nil
end

--- What a refusal calls a file of `kind`, as [`sys.lstat`] names it.
local KIND_WORDS <const>: {string:string} = {
  char = "character device", block = "block device", fifo = "FIFO", socket = "socket",
}

--- Returns a Failure when [`Fs.create`] refuses `path`: a device, FIFO, socket, or a link to one, which a rename
--- would replace with a regular file (such as root's `/dev/null`). Returns nil for a regular file, a directory, a
--- link to either, or nothing, which proceed to the rename (a directory fails the rename).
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

--- Returns a Failure if [`Fs.create`] would refuse to write a file at `path`, or nil otherwise. [`Fs.create`] refuses
--- a device, a FIFO, a socket, a link to one, or one of the process's own descriptors, because its rename would
--- replace them with a regular file. A caller that writes elsewhere and moves the file to `path` later can call this
--- first.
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

--- Starts writing a file at `path` through a new temporary neighbor. The temporary file is created exclusively, so
--- two writers never share one and a planted symlink is never followed. `close` renames it onto `path`, so a reader
--- of `path` sees the old contents or the new, never a mix. A failure before the rename, or `abort`, leaves `path` as
--- it was and removes the temporary file. Small writes are held back and written together, so a later `write`, `sync`
--- or `close` may report a full disk. The file is always new, so it gets `mode` (default 0644, less the umask) and
--- never keeps an existing file's mode. Nothing is synced unless you call `sync`. Without `sync`, a power loss can
--- leave the old contents, the new, or a cut, zeroed or empty file. Call `sync` before `close` for a file that must
--- not be lost. Returns nil and a Failure naming `path` if the temporary file cannot be made. It also fails if `path`
--- names a device, FIFO, socket, a link to one, or one of the process's own descriptors (`/dev/stdout`), which a
--- rename would replace with a regular file. [`Fs.output`] writes those in place for an output a person names.
--- [`Stream.create`] provides the same behavior as a [`cosmic.stream`] Writer.
function Fs.create(path: string, mode?: integer): (Fs.Staged) | (nil, Failure)
  local staged, why = staged_file(path, mode)
  if staged == nil then return nil, why end
  return staged
end

--- Does all of an [`Fs.write`], or of an [`Fs.save`] if `kept`, with one question to the program that serves the file. Returns
--- false if no program serves it, or if that question is not enough.
local function stored(path: string, data: string, mode: integer?, kept: boolean): (boolean) | (nil, Failure)
  local mounted = Mounts.now
  if mounted == nil then return false end
  local done, why, errno = mounted.store(path, data, mode or 0x1a4, kept)
  if done then return true end
  if why == "" then return false end
  return nil, Failure.of_errno(errno, why, path)
end

--- Writes `data` to `path` through a temporary file and a rename, in place of io.open/io.write: [`Fs.create`], one
--- write, and a close. A reader sees the old contents or the new, never a mix, and a failure before the rename leaves
--- the old file. The file is always new, so it gets `mode` (default 0644, less the umask) and never keeps an existing
--- file's mode. Nothing is synced, so a power loss can leave the old contents, the new, or a cut, zeroed or empty file.
--- For a file that must not be lost, use [`Fs.save`]. For a file that takes what is written as a command, such as a
--- `ctl` of the system, use [`Fs.append`]: it writes in place, where this would replace the file. A device, FIFO or
--- socket at `path` is refused, as [`Fs.create`] says. Returns true, or nil and a [`Failure`] that names `path` and the
--- errno.
function Fs.write(path: string, data: string, mode?: integer): (true) | (nil, Failure)
  local done, refused = stored(path, data, mode, false)
  if done == nil then return nil, refused end
  if done then return true end
  local file, trouble = staged_file(path, mode)
  if file == nil then return nil, trouble end
  -- Bypasses `file:write`, which would hold a small write back until `close`.
  local wrote, why, errno = write_all(file.fd, data, "")
  if not wrote then
    local _, _ = file:abort()
    return nil, Failure.of_errno(errno, why, path)
  end
  return file:close()
end

--- Writes `data` to `path` as [`Fs.write`] does, and flushes the bytes and the name to storage. Once it returns true,
--- a power loss leaves `data` at `path`. Before that, it leaves the old contents. Use it for state that must not be
--- lost, such as a key or a program's own records. It waits for the disk, which [`Fs.write`] does not. A failure
--- leaves the old contents, unless only the flush of the name failed, or of anything in a volume that another program
--- serves. In that case `path` has `data` (which may still be undone). The directory itself must already be durable; if
--- you just created it, call [`Fs.sync_dir`] on its parent. On macOS, a sync ends at the drive, which may lose what is
--- still in its own cache.
---
---     assert(Fs.save(dir .. "/state.json", text, 0x180))
function Fs.save(path: string, data: string, mode?: integer): (true) | (nil, Failure)
  local done, refused = stored(path, data, mode, true)
  if done == nil then return nil, refused end
  if done then return true end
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

--- Flushes the names in the directory `path` to storage. A file created, moved, or removed there then survives a
--- power loss, which syncing the file alone does not guarantee. Returns true if this process cannot read the
--- directory or if the file system does not flush directories, since nothing more can be done.
function Fs.sync_dir(path: string): (true) | (nil, Failure)
  local mounted = Mounts.now
  local parts = if mounted ~= nil then mounted.union(path) else nil end
  if parts ~= nil then
    -- The directories of a union, each by a name of its own.
    for _, part in ipairs(parts) do
      -- One that is gone has no names to keep.
      local there, _, _ = sys.stat(part)
      if there == nil then continue end
      local ok, part_why = Fs.sync_dir(part)
      if ok == nil then return nil, part_why end
    end
    return true
  end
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

--- Creates `path` exclusively and writes `data` to it, for file systems that support neither a non-replacing rename
--- nor a hard link. Removes `path` if the write fails.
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

--- Writes `data` to a new file at `path` through a temporary neighbor and a non-replacing rename. A crash or power
--- loss mid-write leaves no partial file at `path`. An existing entry at `path` (including a link) is never replaced
--- or written through. Instead, the call fails with EEXIST (`why.errno == sys.EEXIST`) and removes the temporary
--- file. The file gets `mode` (default 0644, less the umask). Both the bytes and the name are synced, because the
--- first write of `path` is the last and a file left empty by a power loss would stay empty. If the file system
--- supports neither a non-replacing rename nor a hard link (EPERM, EOPNOTSUPP or ENOTSUP, EXDEV), the file is created
--- exclusively in place and removed if the write fails. Returns true, or nil and a [`Failure`] that names `path` and
--- the errno.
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
    if errno == sys.EPERM or is_unsupported(errno) or errno == sys.EXDEV then
      local _, _ = sys.unlink(temporary)
      return exclusive_write(path, data, mode)
    end
  end
  local _, _ = sys.unlink(temporary)
  return nil, Failure.of_errno(errno, why, path)
end

--- Returns true if [`Fs.output`] writes `path` in place: a device or FIFO itself (never a link to one, which may be
--- planted), or one of the process's own descriptors by its system name (`/dev/stdout`, `/dev/stderr`, `/dev/fd/<n>`,
--- `/proc/self/fd/<n>`). Returns false if `path` does not exist or is anything else. Returns nil and a [`Failure`] if
--- `path` cannot be inspected.
function Fs.in_place(path: string): (boolean) | (nil, Failure)
  local st, why, errno = sys.lstat(path)
  if st == nil then
    if errno == sys.ENOENT then return false end
    return nil, Failure.of_errno(errno, why, path)
  end
  return in_place_kind(st.kind) or (st.kind == "link" and descriptor_name(path))
end

--- Returns the permission bits of the regular file at `path` (following a link) so a new file written over it keeps
--- them, such as a private file (0600). Special bits (setuid, setgid, sticky) are cleared. Returns 0600 if a link's
--- target cannot be inspected, or nil if `path` does not exist or is not a regular file. Pass the result to
--- [`Fs.create`], which applies the umask. Only the permission bits are kept: the new file gets the writer's owner
--- and group, so group bits apply to the writer's group, not the old file's.
function Fs.output_mode(path: string): integer?
  local there, _, errno = sys.stat(path)
  if there == nil then return if errno == sys.ENOENT then nil else 0x180 end end
  return if there.kind == "file" then there.mode & 0x1ff else nil end
end

--- Starts writing an output a person named, such as a verb's `-o`. Regular files use [`Fs.create`]. A device, a FIFO,
--- or one of the process's own descriptors ([`Fs.in_place`]) is written in place, as a shell's `>` writes it, so
--- `-o /dev/null` discards and `-o /dev/stdout` prints. In-place writes use no temporary file: `mode` is ignored,
--- written bytes cannot be taken back, and `abort` only closes the descriptor. Opening a FIFO waits for a reader. A
--- descriptor backed by a regular file is opened in append mode, so a shell's `>>` holds. Without `mode`, overwriting
--- a file uses [`Fs.output_mode`] less the umask, so a private output stays private. When `mode` is given, it is used
--- regardless of what was there. Returns nil and a [`Failure`] naming `path` when it cannot be opened.
function Fs.output(path: string, mode?: integer): (Fs.Staged) | (nil, Failure)
  local in_place, trouble = Fs.in_place(path)
  if in_place == nil then return nil, trouble end
  if not in_place then return Fs.create(path, mode or Fs.output_mode(path)) end
  local named = descriptor_name(path)
  -- Open a device without following a link swapped in since the check. A descriptor's name is a system link and must
  -- be followed.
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

--- Writes `data` to `path` using [`Fs.output`]. Devices, FIFOs and the process's own descriptors are written in
--- place. Any other path is written through a temporary file and a rename. Without `mode`, a replacement keeps the
--- permissions of the file it replaces, less the umask.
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
--- file, so check a path that must exist. To send a command to a `ctl`
--- of a service or of the system, use this: `Fs.append(dir .. "/ctl",
--- "stop\n")`. Each write starts at the file's current end, but short
--- writes can interleave with another appender, and a failure can leave
--- a prefix appended. Nothing is synced; use [`Fs.write`] to replace a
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

--- Returns metadata for `path`, or nil and a [`Failure`] naming `path` and the errno (`why.errno == sys.ENOENT` if
--- nothing is there). Follows links to their target; use [`Fs.lstat`] to inspect the link itself.
function Fs.stat(path: string): (sys.Stat) | (nil, Failure)
  local st, why, errno = sys.stat(path)
  if st == nil then return nil, Failure.of_errno(errno, why, path) end
  return st
end

--- Returns metadata for `path` like [`Fs.stat`], but describes the link itself when `path` is a link (`kind` is
--- "link"), whether or not its target exists.
function Fs.lstat(path: string): (sys.Stat) | (nil, Failure)
  local st, why, errno = sys.lstat(path)
  if st == nil then return nil, Failure.of_errno(errno, why, path) end
  return st
end

--- Returns an [`Fs.Status`] for `path`, following links like [`Fs.stat`]. If `path` or a parent is missing, or a
--- parent is not a directory, `exists` is false. Any other error, such as a parent without search permission or a
--- symlink loop, returns nil and a [`Failure`] naming `path` instead of reporting it missing.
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

--- Opens the directory at `path` as an [`Fs.Dir`] without following any link along the path, including the final
--- component. A link fails with ELOOP, and a non-directory component fails with ENOTDIR. Each component is opened
--- from the one before it, so a link swapped in concurrently is rejected, not followed.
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

--- Creates `path` and every missing parent directory, like `mkdir -p`. Each new directory gets `mode` (less the
--- umask, as in `mkdir(2)`) at creation, so a private directory is never briefly open to others. When `mode` is nil,
--- it defaults to 0755 less the umask (`mkdir -p` starts from 0777). An existing directory keeps its mode.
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

--- Returns the system temp directory: `TMPDIR` when it is an absolute path, or `/tmp` when it is unset, empty or not
--- absolute, matching the sandbox's own startup.
function Fs.temp_dir(): string
  local given = Env.read("TMPDIR")
  if given == nil or given:sub(1, 1) ~= "/" then return "/tmp" end
  return given
end

--- Creates and returns a fresh, empty temporary directory under the system temp directory ([`Fs.temp_dir`]), named
--- with `prefix` and a random suffix, like `mktemp -d`.
function Fs.mkdtemp(prefix: string): (string) | (nil, Failure)
  local base = Fs.temp_dir()
  local template = base .. "/" .. prefix .. "XXXXXX"
  local path, _, errno = sys.mkdtemp(template)
  if path == nil then return nil, Failure.system(errno, template) end
  return path
end

--- Ensures `path` is a private directory owned by the current user, creating it with mode 0700 if missing. Its parent
--- must exist. An existing directory owned by another user, or writable by its group or others, is refused because
--- someone else could have placed files in it. Use this to check directories that store secrets such as keys or
--- tokens.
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

--- Returns the XDG base directory from `variable` in `environment` (or the process environment if nil), falling back
--- to `home_default` under `HOME`. Relative paths are ignored per the XDG spec. If neither is absolute, returns nil
--- and a Failure naming `what`.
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

--- Returns the path to the last entry in `names` under `base`, where each entry is nested below the one before it. If
--- `opts.make` is false, returns the path without creating or checking anything. Otherwise, creates `base` if missing
--- and refuses it if another user owns it (except root). Creates each directory in `names` with mode 0700 if missing,
--- and refuses it if owned by another user or writable by its group or others. Returns nil and a Failure naming the
--- path on any refusal or creation error.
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

--- Returns `$XDG_CACHE_HOME/cosmic/<tool>`, or `$HOME/.cache/cosmic/<tool>` when `XDG_CACHE_HOME` is unset, empty or
--- not absolute, creating it if missing. Because a tool trusts what it stores there on later runs, there is no shared
--- fallback. Returns nil and a Failure if neither variable is an absolute path, if the base directory is owned by
--- another user (except root), or if `cosmic` or `cosmic/<tool>` is owned by another user or writable by its group or
--- others. Both subdirectories are created with mode 0700 when missing. `opts.environment` overrides the process
--- environment. When `opts.make` is false, returns only the path from the environment without creating or checking
--- anything, so the directory may not exist. For a program's own cache outside `cosmic/`, use
--- [`Fs.program_cache_dir`].
function Fs.cache_dir(tool: string, opts?: Fs.CacheOptions): (string) | (nil, Failure)
  local environment = if opts ~= nil then opts.environment else nil end
  local base, base_trouble = xdg_base(environment, "XDG_CACHE_HOME", ".cache", "cache")
  if base == nil then
    return nil, base_trouble
  end
  return own_dir(base, { "cosmic", "cosmic/" .. tool }, opts)
end

--- Returns `$XDG_CACHE_HOME/<name>`, or `$HOME/.cache/<name>`, for the program `name`. Follows the same rules as
--- [`Fs.cache_dir`]: creates the directory with mode 0700 if missing, and refuses it if the directory or base (except
--- root) is owned by another user, or if the directory is writable by its group or others. `name` must be a single
--- directory name. `opts` matches [`Fs.cache_dir`].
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

--- Returns `$XDG_DATA_HOME/<name>`, or `$HOME/.local/share/<name>` when `XDG_DATA_HOME` is unset, empty or not
--- absolute, for a program's persistent data such as databases and credentials. Creates the directory with mode 0700
--- when missing. Follows the same checks as [`Fs.cache_dir`]: returns nil and a Failure if neither variable is
--- absolute, if the directory or base (except root) is owned by another user, or if the directory is writable by its
--- group or others. `name` must be a single directory name. `opts` matches [`Fs.cache_dir`]; when `opts.make` is
--- false, returns only the path.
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

--- Returns `$XDG_STATE_HOME/<name>`, or `$HOME/.local/state/<name>` when `XDG_STATE_HOME` is unset, empty or not
--- absolute, for what a program keeps from one run to the next, such as logs, histories and the sockets it listens at.
--- Creates and checks the directory as [`Fs.data_dir`] does, with the same `name`, `opts` and failures.
function Fs.state_dir(name: string, opts?: Fs.CacheOptions): (string) | (nil, Failure)
  local refused = refused_name(name)
  if refused ~= nil then return nil, refused end
  local environment = if opts ~= nil then opts.environment else nil end
  local base, base_trouble = xdg_base(environment, "XDG_STATE_HOME", ".local/state", "state")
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

--- Removes `path` and, if it is a directory, everything under it, like `rm -rf` (used for scratch directories from
--- [`Fs.scratch`]). Links are removed and never followed, so nothing outside `path` is touched. Because the walk
--- opens each entry relative to its parent descriptor, a link swapped in concurrently is also removed rather than
--- followed. A missing path is not a failure. Fails if a directory cannot be opened, if entries keep being added to
--- it, or if the tree is more than 1000 levels below `path` (with `ENAMETOOLONG`); anything already removed stays
--- gone.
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

--- Returns the sorted entry names of `path`, without `.` and `..`, like `ls -A` or `readdir`.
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

--- Returns every file under `root`, as `find root -type f` lists them, with paths relative to `root`. Paths have no
--- leading `/` or `./` (`a.txt`, `css/main.css`), so `root .. "/" .. path` names the file. Only regular files
--- (`-type f`) are listed. Unless `opts.follow` ([`Fs.WalkOptions`]) is set, the walk neither lists nor enters links
--- and stats nothing. With `opts.follow`, the walk lists what `find -L root -type f` lists. The paths are sorted
--- bytewise, whole. `opts.skip` receives each entry's relative path, its bare name, and its [`Fs.Kind`] from the
--- directory listing. The kind matches [`Fs.stat`]'s `kind` (`"file"`, `"dir"`, `"link"`, `"socket"` and so on).
--- `opts.skip` may refuse a whole directory.
function Fs.walk(root: string, opts?: Fs.WalkOptions): (mut {string}) | (nil, Failure)
  if opts == nil then return walk(root, false, nil) end
  return walk(root, opts.follow == true, opts.skip)
end

--- Creates a fresh, private directory under `parent`, which must exist, and a `.scratch-gate` file in `parent`. The
--- directory and its contents are removed when the returned `<close>` variable leaves scope. If a process dies before
--- closing it, the next call under `parent` removes it. A directory is swept only when its `owner` file can be
--- locked, which no live holder allows, so live processes (even in other namespaces or containers sharing `parent`)
--- are never touched. Unrecognized names and directories without an `owner` file are left alone. Because the
--- directory contains `owner`, put work in a subdirectory of it. A relative `parent` produces a relative path, which
--- a directory change before close would redirect.
---
--- Every call locks the gate from before its sweep until the new directory's `owner` file is locked, so no sweep sees
--- an unheld directory. The gate is released before this function returns, so work in the directory runs without
--- holding it. Use one `parent` per kind of scratch directory, because calls under the same `parent` sweep each
--- other's directories.
function Fs.scratch(parent: string): (Fs.Scratch) | (nil, Failure)
  local fd, gate_why, gate_errno = sys.open(parent .. "/.scratch-gate", sys.O_RDWR | sys.O_CREAT | sys.O_NOFOLLOW, 0x180)
  if fd == nil then return nil, Failure.of_errno(gate_errno, gate_why, parent) end
  local gate <close>: Descriptor = { fd = fd }
  local locked, lock_why, lock_errno = sys.flock(gate.fd, "exclusive", -1)
  if not locked then return nil, Failure.of_errno(lock_errno, lock_why, parent) end
  local names, list_why = Fs.list(parent)
  if names == nil then return nil, list_why end
  for _, name in ipairs(names) do
    -- Names that do not match this form do not belong to this function. A directory without an `owner` file cannot
    -- prove its holder is dead. [`remove_owned`] removes `owner` last, so no scratch directory is left without one.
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

--- Resolves `path` with `realpath`, returning a path with no symbolic links and no `..` components.
function Fs.absolute(path: string): (string) | (nil, Failure)
  local resolved, why, errno = sys.realpath(path)
  if resolved == nil then return nil, Failure.of_errno(errno, why, path) end
  return resolved
end

--- Moves `from` to `to`, replacing `to` if it exists, like os.rename or `mv -T` within one file system. A failure
--- sets its path to `from` and starts its message with "rename to" and `to`.
function Fs.rename(from: string, to: string): (true) | (nil, Failure)
  local moved, why, number = sys.rename(from, to)
  if not moved then
    if number == 0 then return nil, Failure.of_words("rename to " .. to .. ": " .. why, from) end
    return nil, Failure.system(number, from, "rename to " .. to .. ": " .. sys.errno_message(number))
  end
  return true
end

--- Sets `path`'s permission bits with `chmod`, following a symbolic link to its target. `mode` is an integer (0x1ed
--- for 0755) that includes setuid, setgid and sticky bits. A `mode` outside 0 to 0xfff raises, because the kernel
--- would silently drop bits it does not hold. `assert(Fs.stat(path)).mode & 0xfff` reads them back.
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

--- Opens `path` for writing, creating and emptying it, and returns an [`Fs.File`] rather than an io.open file handle.
--- Use `f:write(data)` to write, and `f:close()` or a `<close>` variable to close it. Fs.write is safer when the
--- whole replacement is available. `mode` sets the permission bits of a newly created file as an integer (0x1a4 for
--- 0644, the default), less the process's umask. An existing file keeps its own permissions.
function Fs.open_write(path: string, mode?: integer): (Fs.File) | (nil, Failure)
  local flags = sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC
  local fd, why, errno = sys.open(path, flags, mode or 0x1a4)
  if fd == nil then
    return nil, Failure.of_errno(errno, why, path)
  end
  return { fd = fd }
end

--- Wraps a descriptor this process already holds (such as one end of a pipe or one a parent passed on) in an
--- [`Fs.File`]. The File owns the descriptor from here: `f:close()` or a `<close>` variable closes it, and
--- `f:release()` gives it back.
function Fs.from_fd(fd: integer): Fs.File
  return { fd = fd }
end

--- Reads `count` bytes from `fd` starting at 0-based `offset`, without moving the descriptor's offset. Fails if the
--- file ends early. `what` names the file in a failure: its path.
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
    -- Avoids copying when one read returns all `count` bytes.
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

--- Returns the target of a symbolic link.
function Fs.readlink(path: string): (string) | (nil, Failure)
  local target, _, errno = sys.readlink(path)
  if target == nil then return nil, Failure.system(errno, path) end
  return target
end

--- Sets `path`'s modification time to `seconds` since the epoch plus `ns` nanoseconds (default 0), matching `Stat`
--- (`st.mtime`, `st.mtime_ns`). Leaves the access time unchanged, like `touch -h -m -d`. Changes a symbolic link
--- itself, not its target. Raises if `ns` is outside [0, 1e9).
function Fs.set_mtime(path: string, seconds: integer, ns?: integer): (true) | (nil, Failure)
  check_nanoseconds(ns)
  local set, _, number = sys.utimensat(path, nil, nil, seconds, ns)
  if not set then
    return nil, Failure.system(number, path)
  end
  return true
end

--- Copies a regular file's bytes in the kernel where supported (Linux, between most file systems), or in chunks
--- otherwise. Large files are never held whole in memory.
local function copy_bytes(from: string, to: string): (true) | (nil, Failure)
  -- If `from` was swapped since its lstat, refuse it instead of following a link, blocking on a named pipe, or
  -- acquiring a terminal.
  local input, open_why, open_errno = sys.open(from,
    sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_NONBLOCK | sys.O_NOCTTY)
  if input == nil then return nil, Failure.of_errno(open_errno, open_why, from) end
  local st, _, stat_errno = sys.fstat(input)
  if st == nil or st.kind ~= "file" then
    local _, _ = sys.close(input)
    if st == nil then return nil, Failure.system(stat_errno, from) end
    return nil, Failure.new("not a regular file", from)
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
  -- Both descriptors advance past what the kernel copied, so the loop below continues from there. If the kernel
  -- reached the end, the loop copies nothing. Otherwise it copies what the kernel cannot (another system or file
  -- system, a sandbox that refuses the call, or a /proc file that reports empty) and catches errors from a failing or
  -- full disk.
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

--- Copies the tree at `from` to a new path `to`, like `cp -Rp`. Regular files, directories and symbolic links are
--- copied. Symbolic links keep their target and are never followed.
---
--- Hard-linked regular files within `from` stay linked as one file in `to`. Each symbolic link is copied separately.
--- Permission bits are kept without applying the umask, except setuid and setgid are dropped. Access and modification
--- times are kept to the nanosecond, as read by `lstat` before the copy.
---
--- The copy belongs to the current user. When run as root (effective user 0), each entry keeps its source owner and
--- group if the system allows it. Root in a user namespace or without CAP_CHOWN keeps the copy as its own.
---
--- `to` must not exist yet. `to` may lie inside `from` at any depth: the walk skips directories this call creates, so
--- `to` does not copy itself. Any entry other than a regular file, directory or symbolic link (a device, socket or
--- named pipe) fails the copy with its path. If the copy fails partway through, it leaves what it made so far in
--- place.
function Fs.copy_tree(from: string, to: string): (true) | (nil, Failure)
  local present, absent, number = sys.lstat(to)
  if present ~= nil then
    return nil, Failure.system(sys.EEXIST, to)
  elseif number ~= sys.ENOENT then
    return nil, Failure.of_errno(number, absent, to)
  end
  -- Maps source device and inode to the first copied path, so hard links can link to it.
  local copied_as: mut {string: string} = {}
  -- Each directory the copy made, by device and inode: a `to` inside
  -- `from` is met again by the walk, and copying it would never end.
  local made_dirs: mut {string: boolean} = {}
  local as_root = sys.geteuid() == 0
  -- Sets `target`'s owner from `st` when running as root. On EPERM or EINVAL (an unmapped id in a user namespace),
  -- stops trying to set owners for later entries.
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
      -- Sets the directory's mode last, so a read-only directory can still receive its entries.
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

--- Returns the last component of `path`, like basename(1). Trailing slashes are ignored, "/" returns "/", and ""
--- returns "". Lexical: nothing is read from disk.
function Fs.basename(path: string): string
  if path == "" then return "" end
  local trimmed = unslashed(path)
  if trimmed == "" then return "/" end
  local at = #trimmed
  while at > 0 and trimmed:byte(at) ~= 47 do at = at - 1 end
  return trimmed:sub(at + 1)
end

--- Returns the directory holding `path`'s last component, like dirname(1). Trailing slashes are ignored, a bare name
--- returns ".", and "/" or a component directly under it returns "/". Lexical: nothing is read from disk, so "a/.."
--- returns "a".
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

--- Returns whether `path` is `directory` or lies under it, comparing component by component ("a/bc" is not within
--- "a/b"). Trailing slashes on either are ignored. This check is lexical, so both must use the same form (absolute,
--- or relative to the same place, with no "." or ".."). An empty `directory` holds nothing.
function Fs.within(path: string, directory: string): boolean
  if directory == "" then return false end
  local base = unslashed(directory)
  if base == "" then return path:sub(1, 1) == "/" end
  return unslashed(path) == base or path:sub(1, #base + 1) == base .. "/"
end

--- Returns `path` relative to `directory`, lexically. Returns "." when they are the same, the remainder after
--- `directory`'s "/" when `path` is within it, or nil and a Failure (with errno 0) when it is not.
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
