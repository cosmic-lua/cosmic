--- Files and standard streams as plain descriptors, for internal/ci/'s modules:
--- they run on the pinned release as well as on the tree, and the two
--- disagree on what [`Fs.stdout`] is (an integer on the pin, an
--- [`Fs.File`] on the tree) and on what reads, writes and closes one.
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

--- `path` opened for reading: its descriptor, or nil and a Failure that
--- names the path.
function Descriptor.open_read(path: string): (integer) | (nil, Failure)
  local fd, why, errno = sys.open(path, sys.O_RDONLY)
  if fd == nil then return nil, Failure.of_errno(errno, why, path) end
  return fd
end

--- `path` opened for writing, made and emptied, `mode` (0x1a4, 0644, by
--- default, less the umask) for a file it makes: its descriptor, or nil
--- and a Failure that names the path.
function Descriptor.open_write(path: string, mode?: integer): (integer) | (nil, Failure)
  local fd, why, errno = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, mode or 0x1a4)
  if fd == nil then return nil, Failure.of_errno(errno, why, path) end
  return fd
end

--- Up to `count` bytes of `fd`, "" at the end of the file.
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
