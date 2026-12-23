--- Archives of a directory's files: made, listed and unpacked.
local Archive = require("cosmic.archive")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Stream = require("cosmic.stream")

--- One file of an archive.
local record File
  path: string
  data: string
end

local record pack
  type File = File
end

--- Writes every file under `dir` into a new archive at `path`, its format its name's.
function pack.create(path: string, dir: string): boolean, string
  local known = false
  for _, ending in ipairs({ ".tar", ".tar.gz", ".tgz", ".zip" }) do
    known = known or path:sub(-#ending) == ending
  end
  if not known then
    return false, path .. ": the name ends in none of .tar, .tar.gz, .tgz and .zip"
  end
  local names, trouble = Fs.walk(dir)
  if names == nil then return false, tostring(trouble) end
  local writer, refused = Archive.create(path)
  if writer == nil then return false, tostring(refused) end
  for _, name in ipairs(names) do
    local data, unread = Fs.read(dir .. "/" .. name)
    if data == nil then
      local _, _ = writer:abort()
      return false, tostring(unread)
    end
    local added, why = writer:add_file(name, data)
    if added == nil then
      local _, _ = writer:abort()
      return false, tostring(why)
    end
  end
  local closed, why = writer:close()
  if closed == nil then return false, tostring(why) end
  return true, ""
end

--- The files of the archive at `path`, sorted by path, or nil and why.
function pack.files(path: string): {File}?, string
  local reader, trouble = Archive.open(path)
  if reader == nil then return nil, tostring(trouble) end
  local found: mut {File} = {}
  while true do
    local entry, why = reader:next()
    if entry == nil then return nil, tostring(why) end
    if entry == false then break end
    if entry.kind == "file" then
      local body, shut = entry:open()
      if body == nil then return nil, tostring(shut) end
      local data, unread = Stream.read_all(body)
      if data == nil then return nil, tostring(unread) end
      found[#found + 1] = { path = entry.path, data = data }
    end
  end
  local _, _ = reader:close()
  table.sort(found, function(a: File, b: File): boolean return a.path < b.path end)
  return found, ""
end

--- A line for each file of `files`: its size, or its SHA-256 with `sums`, a tab and its path.
function pack.lines(files: {File}, sums: boolean): {string}
  local out: mut {string} = {}
  for _, file in ipairs(files) do
    out[#out + 1] = (if sums then Hash.hex_sha256(file.data) else tostring(#file.data) end) .. "\t" .. file.path
  end
  return out
end

--- Unpacks the archive at `path` into `dest`; an entry that would land outside it is refused by name.
function pack.extract(path: string, dest: string): boolean, string
  local wrote, why = Archive.extract(path, dest)
  if wrote == nil then return false, tostring(why) end
  return true, ""
end

return pack
