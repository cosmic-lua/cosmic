--- Plain file descriptors for files and standard streams, for internal/ci/ modules. These modules run on both the
--- pinned release and the tree, which disagree on what [`Fs.stdout`] is (an integer on the pin, an [`Fs.File`] on the
--- tree) and on how to read, write and close a file.
-- TODO: use Fs.File and its methods, and drop this module, once
-- internal/ci/cosmic-driver.pin names a release whose Fs.File has write.
local Failure = require("cosmic.failure")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

local record Descriptor
  --- Standard output.
  stdout: integer
  --- Standard error.
  stderr: integer
end

Descriptor.stdout = 1
Descriptor.stderr = 2

--- Opens `path` for reading. Returns its descriptor, or nil and a Failure that names `path`.
function Descriptor.open_read(path: string): (integer) | (nil, Failure)
  local fd, why, errno = sys.open(path, sys.O_RDONLY)
  if fd == nil then return nil, Failure.of_errno(errno, why, path) end
  return fd
end

--- Opens `path` for writing, creating or truncating it. A newly created file uses `mode` (default 0x1a4, 0644, minus
--- the umask). Returns its descriptor, or nil and a Failure that names `path`.
function Descriptor.open_write(path: string, mode?: integer): (integer) | (nil, Failure)
  local fd, why, errno = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, mode or 0x1a4)
  if fd == nil then return nil, Failure.of_errno(errno, why, path) end
  return fd
end

--- Reads and returns up to `count` bytes from `fd`, or "" at the end of the file. Returns nil and a Failure if
--- reading fails.
function Descriptor.take(fd: integer, count: integer): (string) | (nil, Failure)
  local data, why, errno = sys.read(fd, count)
  if data == nil then return nil, Failure.of_errno(errno, why) end
  return data
end

--- Writes all of `data` to `fd`.
function Descriptor.put(fd: integer, data: string): (true) | (nil, Failure)
  return Stream.to_fd(fd):write(data)
end

--- Closes `fd`.
function Descriptor.close(fd: integer): (true) | (nil, Failure)
  local ok, why, errno = sys.close(fd)
  if not ok then return nil, Failure.of_errno(errno, why) end
  return true
end

return Descriptor
