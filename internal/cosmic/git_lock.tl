--- Git's locks on its own files, for [`cosmic.git`]: `<path>.lock`, which one writer at a time may hold.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")
--- The modes git uses for a writable file and for a directory or executable, before umask (so under 002 a group
--- shares them).
local FILE_MODE <const> = 0x1b6

--- A lock on a file as git takes one: `<path>.lock`, which no other writer may then create, and which becomes the file
--- once it is committed. Held in a `<close>` local, it is dropped however the block ends.
local class Lock
  --- The file it locks.
  path: string
  --- The lock's own file, there while `held`.
  file: string
  mut held: boolean

  --- Writes `data` in place of what the lock holds.
  function write(self, data: string): (true) | (nil, Failure)
    return Fs.write(self.file, data, FILE_MODE)
  end

  --- Replaces the locked file with the lock file on storage. A power loss leaves either the old file or the new one,
  --- never an empty file (which for a ref or the index leaves a repository that does not open). The new file is made
  --- durable unless `may_go` is true; if only that step fails, the new file is still in place.
  function commit(self, may_go?: boolean): (true) | (nil, Failure)
    local opened, trouble = Fs.open_read(self.file)
    if opened == nil then
      self:drop()
      return nil, trouble
    end
    local synced, strouble = opened:sync()
    local _, _ = opened:close()
    if not synced then
      self:drop()
      return nil, Failure.within(strouble, self.file)
    end
    local moved, mtrouble = Fs.rename(self.file, self.path)
    if not moved then
      self:drop()
      return nil, mtrouble
    end
    self.held = false
    if may_go == true then return true end
    return Fs.sync_dir(Fs.dirname(self.path))
  end

  --- Leaves the file it locks as it is.
  function drop(self)
    if not self.held then return end
    self.held = false
    local _, _ = Fs.remove(self.file)
  end

  function __close(self)
    self:drop()
  end
end

local record GitLock
  type Lock = Lock
end

--- Takes the lock on `path`, holding `data`.
function GitLock.take(path: string, data: string): (GitLock.Lock) | (nil, Failure)
  local file = path .. ".lock"
  local fd, _, errno = sys.open(file, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, FILE_MODE)
  if fd == nil then
    if errno == sys.EEXIST then
      return refuse("another git process holds the lock; remove it if none runs", file)
    end
    return nil, Failure.system(errno, file)
  end
  local lock: GitLock.Lock = { path = path, file = file, held = true }
  local out = Fs.from_fd(fd)
  local ok, trouble = out:write(data)
  local closed, ctrouble = out:close()
  if ok and closed then return lock end
  lock:drop()
  return nil, if not ok then trouble else ctrouble! end
end

return GitLock
