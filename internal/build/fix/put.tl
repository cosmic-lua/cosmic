--- Provides the single path `cosmic fix` uses to write back a file it read, regardless of what changed.
local Fs = require("cosmic.fs")

local record Put
end

--- Writes `text` to `file`, preserving its file mode, if `file` still holds `was`. Returns "" on success, or an error
--- message if `file` was not written. Refuses links and files whose contents changed since they were read.
function Put.over(file: string, was: string, text: string): string
  -- A write replaces the path with a file of its own, which would turn a link into a copy and leave its target as it is.
  local target, _ = Fs.readlink(file)
  if target ~= nil then return "not written: " .. file .. " is a link; fix its target" end
  -- Do not overwrite another editor's save since the file was read.
  local now, _ = Fs.read(file)
  if now ~= was then return "not written: " .. file .. " changed since it was read" end
  -- Preserve the file's mode so an executable script stays executable. [`Fs.write`] applies the umask to the mode, so
  -- chmod restores the original mode.
  local stat, _ = Fs.stat(file)
  local mode = if stat ~= nil then stat.mode & 0xfff else nil end
  local written, trouble = Fs.write(file, text, mode)
  if written and mode ~= nil then
    written, trouble = Fs.chmod(file, mode)
  end
  return if written then "" else tostring(trouble) end
end

return Put
