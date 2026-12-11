--- Files opened as plain descriptors, for ci/'s modules: they run on the
--- pinned release as well as on the tree, and the two disagree on what
--- [`Fs.open_read`] returns (an integer on the pin, a file record on the
--- tree). A descriptor opened here is closed with [`Fs.close`].
-- TODO: open through Fs.open_read and Fs.open_write, and drop this
-- module, once ci/cosmic-driver.pin names a release whose Fs.open_read
-- returns an Fs.File.
local Failure = require("cosmic.failure")
local sys = require("cosmic.sys")

local record Descriptor
end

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

return Descriptor
