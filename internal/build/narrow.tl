--- Command-line path filters that narrow a verb's work to the files under them, as specified in doc/design.md. Each
--- path is interpreted relative to the root, the same way the tree's own paths are written.

local Fs = require("cosmic.fs")

local record narrow
end

--- Returns `path` lexically cleaned, with "." and empty components dropped and each ".." removing the preceding
--- component. A ".." with nothing before it stays, but no ".." climbs above "/". The result is absolute if `path` is.
--- No link is followed, so `path` does not need to exist.
function narrow.lexical(path: string): string
  local parts: mut {string} = {}
  for part in path:gmatch("[^/]+") do
    if part == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then
        parts[#parts] = nil
      elseif path:sub(1, 1) ~= "/" then
        parts[#parts + 1] = part
      end
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  local joined = table.concat(parts, "/")
  if path:sub(1, 1) == "/" then
    return "/" .. joined
  end
  return if joined == "" then "." else joined end
end

--- Returns each entry in `words` as a path relative to `root`: "." for `root` itself, the subpath within `root` for a
--- path inside it, and the path as written (with "." and ".." resolved lexically) for a path outside `root` or not
--- present.
function narrow.paths(root: string, words: {string}): {string}
  local out: mut {string} = {}
  for _, word in ipairs(words) do
    local path = narrow.lexical(word)
    local absolute, _ = Fs.absolute(word)
    if absolute ~= nil then
      local rest, _ = Fs.relative(absolute, root)
      path = rest or absolute
    end
    out[#out + 1] = path
  end
  return out
end

--- Returns true if `file` (relative to the root) matches or is under any entry in `paths`. Returns true for every
--- file when `paths` is empty.
function narrow.holds(paths: {string}, file: string): boolean
  if #paths == 0 then
    return true
  end
  for _, path in ipairs(paths) do
    if path == "." or Fs.within(file, path) then
      return true
    end
  end
  return false
end

return narrow
