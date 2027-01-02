--- Internal: the locks that SQLite takes of a database, at the same bytes of a file of the system as SQLite itself, for a program
--- elsewhere that has the database open. They keep out the programs here, and those keep it out.

local sys = require("cosmic.sys")

--- The first of the bytes that SQLite locks in a database. The next one is for RESERVED, and 510 more are for who reads.
local PENDING_BYTE <const>, RESERVED_BYTE <const>, SHARED_BYTES <const>, SHARED_COUNT <const> = 0x40000000, 0x40000001, 0x40000002, 510

--- SQLite's levels of a database's lock.
local SHARED <const>, RESERVED <const>, PENDING <const>, EXCLUSIVE <const> = 1, 2, 3, 4

--- The locks that one open file has.
local class Locks
  --- The file that has them.
  fd: integer
  --- Whether that file is one for the locks alone, which `close` closes.
  apart: boolean
  --- SQLite's level here.
  mut level: integer

  --- Goes to SQLite's lock level `level`. Returns 0, or the errno of the lock that it did not get.
  function go_to(self, level: integer): integer
    local function takes(how: string, start: integer, length: integer): integer
      local got, _, errno = sys.lock_bytes(self.fd, how, start, length)
      return if got then 0 else errno end
    end
    local errno = 0
    if level == 0 then
      errno = takes("unlock", PENDING_BYTE, 2 + SHARED_COUNT)
      if errno == 0 then self.level = 0 end
    elseif level == SHARED and self.level == 0 then
      -- Who waits to write has the byte PENDING, so that no reader more comes in.
      errno = takes("shared", PENDING_BYTE, 1)
      if errno == 0 then
        errno = takes("shared", SHARED_BYTES, SHARED_COUNT)
        local _ = takes("unlock", PENDING_BYTE, 1)
      end
      if errno == 0 then self.level = SHARED end
    elseif level == SHARED and self.level > SHARED then
      errno = takes("shared", SHARED_BYTES, SHARED_COUNT)
      if errno == 0 then errno = takes("unlock", PENDING_BYTE, 2) end
      if errno == 0 then self.level = SHARED end
    elseif level == RESERVED and self.level < RESERVED then
      errno = takes("exclusive", RESERVED_BYTE, 1)
      if errno == 0 then self.level = RESERVED end
    elseif level == EXCLUSIVE then
      if self.level < PENDING then
        errno = takes("exclusive", PENDING_BYTE, 1)
        if errno == 0 then self.level = PENDING end
      end
      if errno == 0 then errno = takes("exclusive", SHARED_BYTES, SHARED_COUNT) end
      if errno == 0 then self.level = EXCLUSIVE end
    end
    return errno
  end

  --- Goes to SQLite's lock level `level` here, and then by `ask` among the locks that the server of the database has. Returns false
  --- if another has a lock in the way.
  function go_with(self, level: integer, ask: function(level: integer): (boolean) | (nil, string, integer)): (boolean) | (nil, string, integer)
    local before = self.level
    if level < before then
      -- The lock here goes too if the server is gone, which ends the one there.
      local _, _, _ = ask(level)
      local errno = self:go_to(level)
      if errno ~= 0 then return nil, sys.errno_message(errno), errno end
      return true
    end
    local errno = self:go_to(level)
    local got, why, got_errno: boolean?, string?, integer? = errno == 0, nil, nil
    if errno ~= 0 and errno ~= sys.EAGAIN then
      got, why, got_errno = nil, sys.errno_message(errno), errno
    end
    if got == true then got, why, got_errno = ask(level) end
    if got ~= true and before < RESERVED then
      -- SQLite takes itself to be where it was, and lets go of nothing more. Who had RESERVED asks again, or lets go of all.
      if errno == 0 then local _, _, _ = ask(before) end
      local _ = self:go_to(before)
    end
    if got == nil then return nil, why!, got_errno! end
    return got
  end

  --- Returns true if somebody has SQLite's level RESERVED or a higher one, false if nobody has, or nil, the reason and its errno if the system does not say.
  function reserved(self): (boolean) | (nil, string, integer)
    if self.level >= RESERVED then return true end
    local free, why, errno = sys.lock_bytes(self.fd, "test", RESERVED_BYTE, 1)
    if free then return false end
    if errno == sys.EAGAIN then return true end
    return nil, why, errno
  end

  --- Lets go of all.
  function close(self)
    if self.level > 0 then local _ = self:go_to(0) end
    if self.apart then local _, _ = sys.close(self.fd) end
  end
end

local record database_locks
  type Locks = Locks
end

--- Returns the locks at the database that is open as `fd`.
function database_locks.of(fd: integer): Locks
  return { fd = fd, apart = false, level = 0 }
end

--- Returns the locks at the file `path` of the system, which stands for a database and is made if it is not there. Returns nil, the
--- reason and its errno if the file cannot be opened.
function database_locks.at(path: string): (Locks) | (nil, string, integer)
  local fd, why, errno = sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x180)
  if fd == nil then return nil, why, errno end
  return { fd = fd, apart = true, level = 0 }
end

return database_locks
