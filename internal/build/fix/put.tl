--- The one way `cosmic fix` writes a Teal file it read: laid out ([`internal.build.fix`]), or with the checker's rewrites in it
--- ([`internal.build.fix.rewrites`]).
local Fs = require("cosmic.fs")

local record Put
end

--- Writes `text` over the file `file`, which held `was` when it was read, with the mode it has. Why it is not written, or
--- "" where it is: a link is not, nor a file that holds another text now.
function Put.over(file: string, was: string, text: string): string
  -- A write replaces the path with a file of its own, which would turn a link into a copy and leave its target as it is.
  local target, _ = Fs.readlink(file)
  if target ~= nil then return "not written: " .. file .. " is a link; fix its target" end
  -- Another editor's save since the file was read is not overwritten.
  local now, _ = Fs.read(file)
  if now ~= was then return "not written: " .. file .. " changed since it was read" end
  -- The file keeps its mode: a script that is executable stays so. [`Fs.write`] gives the mode less the umask, so it is
  -- set again to what the file had.
  local stat, _ = Fs.stat(file)
  local mode = if stat ~= nil then stat.mode & 0xfff else nil end
  local written, trouble = Fs.write(file, text, mode)
  if written and mode ~= nil then
    written, trouble = Fs.chmod(file, mode)
  end
  return if written then "" else tostring(trouble) end
end

return Put
