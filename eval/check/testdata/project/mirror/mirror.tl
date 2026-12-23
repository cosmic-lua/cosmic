--- A directory or an archive, read alike, served over HTTP and copied from there.
local Archive = require("cosmic.archive")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Url = require("cosmic.url")

local enum Kind
  "file"
  "dir"
end

--- What a path of a source is.
local record Info
  kind: Kind
  --- A file's length in bytes; 0 for a directory.
  size: integer
end

--- What is served: each call returns nil and why for a path that names nothing of its kind.
local interface Source
  stat: function(Source, path: string): Info?, string
  --- The names of a directory's entries, sorted.
  list: function(Source, path: string): {string}?, string
  read: function(Source, path: string): string?, string
end

--- The parts of `path`, or nil where one is empty, `.` or `..`.
local function parts_of(path: string): {string}?
  local parts: mut {string} = {}
  if path == "" then return parts end
  for part in (path .. "/"):gmatch("([^/]*)/") do
    if part == "" or part == "." or part == ".." then return nil end
    parts[#parts + 1] = part
  end
  return parts
end

--- A directory on disk; what a symbolic link names is no part of it.
local class Folder is Source
  root: string

  function stat(self, path: string): Info?, string
    local parts = parts_of(path)
    if parts == nil then return nil, "no such path: " .. path end
    local at = self.root
    local found: Info = { kind = "dir", size = 0 }
    for _, part in ipairs(parts) do
      at = at .. "/" .. part
      local status, why = sys.lstat(at)
      if status == nil then return nil, why end
      if found.kind == "file" then return nil, "no such path: " .. path end
      if status.kind == "file" then
        found = { kind = "file", size = status.size }
      elseif status.kind ~= "dir" then
        return nil, "neither a file nor a directory: " .. path
      end
    end
    return found, ""
  end

  function list(self, path: string): {string}?, string
    local info, _ = self:stat(path)
    if info == nil or info.kind ~= "dir" then return nil, "no such directory: " .. path end
    local names, why = Fs.list(self.root .. "/" .. path)
    if names == nil then return nil, tostring(why) end
    local kept: mut {string} = {}
    for _, name in ipairs(names) do
      local there, _ = self:stat(if path == "" then name else path .. "/" .. name end)
      if there ~= nil then kept[#kept + 1] = name end
    end
    table.sort(kept)
    return kept, ""
  end

  function read(self, path: string): string?, string
    local info, _ = self:stat(path)
    if info == nil or info.kind ~= "file" then return nil, "no such file: " .. path end
    local data, why = Fs.read(self.root .. "/" .. path)
    if data == nil then return nil, tostring(why) end
    return data, ""
  end
end

--- An archive's files, held in memory.
local class Packed is Source
  files: mut {string: string}
  --- Each directory's entries, by its path.
  dirs: mut {string: mut {string: boolean}}

  --- Makes the directory of `parts` and those above it; its path.
  function mkdirs(self, parts: {string}): string
    local at = ""
    for _, part in ipairs(parts) do
      local above = self.dirs[at] or {}
      above[part] = true
      self.dirs[at] = above
      at = if at == "" then part else at .. "/" .. part end
    end
    self.dirs[at] = self.dirs[at] or {}
    return at
  end

  function stat(self, path: string): Info?, string
    local data = self.files[path]
    if data ~= nil then return { kind = "file", size = #data }, "" end
    if self.dirs[path] ~= nil then return { kind = "dir", size = 0 }, "" end
    return nil, "no such path: " .. path
  end

  function list(self, path: string): {string}?, string
    local entries = self.dirs[path]
    if entries == nil then return nil, "no such directory: " .. path end
    local names: mut {string} = {}
    for name in pairs(entries) do
      names[#names + 1] = name
    end
    table.sort(names)
    return names, ""
  end

  function read(self, path: string): string?, string
    local data = self.files[path]
    if data == nil then return nil, "no such file: " .. path end
    return data, ""
  end
end

local record mirror
  type Kind = Kind
  type Info = Info
  type Source = Source
end

--- The archive at `path`, read whole, or nil and why.
local function unpacked(path: string): Packed?, string
  local entries, trouble = Archive.open(path)
  if entries == nil then return nil, tostring(trouble) end
  local packed: Packed = { files = {}, dirs = { [""] = {} } }
  while true do
    local entry, why = entries:next()
    if entry == nil then return nil, tostring(why) end
    if entry == false then break end
    if entry.path:sub(1, 1) == "/" then
      return nil, path .. ": an entry has a rooted path: " .. entry.path
    end
    local parts: mut {string} = {}
    for part in entry.path:gmatch("[^/]+") do
      if part == ".." then return nil, path .. ": an entry leads outside: " .. entry.path end
      if part ~= "." then parts[#parts + 1] = part end
    end
    if entry.kind == "dir" then
      packed:mkdirs(parts)
    elseif entry.kind == "file" and #parts > 0 then
      local body, shut = entry:open()
      if body == nil then return nil, tostring(shut) end
      local data, unread = Stream.read_all(body)
      if data == nil then return nil, tostring(unread) end
      local name = table.remove(parts) or ""
      local dir = packed:mkdirs(parts)
      local held = packed.dirs[dir] or {}
      held[name] = true
      packed.files[if dir == "" then name else dir .. "/" .. name end] = data
    end
  end
  local _, _ = entries:close()
  return packed, ""
end

--- The source at `path`: a directory, or an archive by its name's end; nil and why for neither.
function mirror.open(path: string): mirror.Source?, string
  local status, why = Fs.stat(path)
  if status == nil then return nil, tostring(why) end
  if status.kind == "dir" then
    local folder: Folder = { root = path }
    return folder, ""
  end
  for _, ending in ipairs({ ".tar", ".tar.gz", ".tgz", ".zip" }) do
    if status.kind == "file" and path:sub(-#ending) == ending then return unpacked(path) end
  end
  return nil, path .. ": neither a directory nor an archive"
end

--- The JSON listing of the directory at `path` of `source`, or nil and why.
function mirror.listing(source: mirror.Source, path: string): string?, string
  local names, why = source:list(path)
  if names == nil then return nil, why end
  local entries: mut {Json.Value} = {}
  for _, name in ipairs(names) do
    local full = if path == "" then name else path .. "/" .. name end
    local info, missing = source:stat(full)
    if info == nil then return nil, missing end
    if info.kind == "dir" then
      entries[#entries + 1] = { name = name, type = "dir" }
    else
      local data, unread = source:read(full)
      if data == nil then return nil, unread end
      entries[#entries + 1] = { name = name, type = "file", size = #data, sha256 = Hash.hex_sha256(data) }
    end
  end
  local text, trouble = Json.encode(Json.array(entries))
  if text == nil then return nil, tostring(trouble) end
  return text, ""
end

--- The reply to `req` for the bytes of a file.
local function file_reply(req: Server.Request, data: string): Server.Reply
  local tag = '"' .. Hash.hex_sha256(data) .. '"'
  local wanted = req.headers["if-none-match"] or ""
  if wanted == "*" or wanted:find(tag, 1, true) ~= nil then
    return { status = 304, headers = { ETag = tag } }
  end
  local asked = req.headers["range"]
  if asked ~= nil then
    local range = Server.range(asked, #data)
    if range.kind == "unsatisfiable" then
      return { status = 416, headers = { ["Content-Range"] = "bytes */" .. tostring(#data) } }
    elseif range.kind == "span" then
      local first, last = assert(range.first), assert(range.last)
      return { status = 206, body = data:sub(first + 1, last + 1),
        headers = { ETag = tag, ["Content-Range"] = ("bytes %d-%d/%d"):format(first, last, #data) } }
    end
  elseif #data > 1024 and Server.encoding(req.headers["accept-encoding"], { "gzip" }) == "gzip" then
    return { status = 200, body = (assert(Compress.encode("gzip", data))),
      headers = { ETag = tag, ["Content-Encoding"] = "gzip" } }
  end
  return { status = 200, body = data, headers = { ETag = tag } }
end

--- What answers each request for a file or a directory of `source`.
function mirror.handler(source: mirror.Source): function(Server.Request): Server.Reply
  return function(req: Server.Request): Server.Reply
    if req.method ~= "GET" and req.method ~= "HEAD" then return { status = 405 } end
    local segments = Url.segments(req.path)
    if segments == nil then return { status = 404 } end
    local path = table.concat(segments, "/")
    local info, _ = source:stat(path)
    if info == nil then return { status = 404 } end
    if info.kind == "dir" then
      local text, why = mirror.listing(source, path)
      if text == nil then error(why) end
      return { status = 200, body = text, headers = { ["Content-Type"] = "application/json" } }
    end
    local data, why = source:read(path)
    if data == nil then error(why) end
    return file_reply(req, data)
  end
end

--- One entry of a listing, as a pull reads it.
local record Entry
  name: string
  kind: string
  sha256: string
end

--- The entries a listing's text holds, or nil and why; a name that leads elsewhere is refused.
local function entries_of(text: string): {Entry}?, string
  local list, why = Json.decode_array(text)
  if list == nil then return nil, "not a listing: " .. tostring(why) end
  local entries: mut {Entry} = {}
  for _, value in ipairs(list) do
    local entry = Json.object_of(value) or {}
    local name = Json.string_of(entry["name"]) or ""
    local parts = parts_of(name)
    if parts == nil or #parts ~= 1 then return nil, "a listing names " .. Json.quote(name) end
    entries[#entries + 1] = { name = name, kind = Json.string_of(entry["type"]) or "",
      sha256 = Json.string_of(entry["sha256"]) or "" }
  end
  return entries, ""
end

--- Mirrors the directory served at `url` into `dest`: `get` fetches a URL's body, `say` takes a line for each
--- file, whose path starts with `under`.
function mirror.pull(url: string, dest: string, get: function(string): (string?, string), say: function(string),
                     under: string): boolean, string
  local base = url:gsub("/+$", "")
  local text, unread = get(base .. "/")
  if text == nil then return false, unread end
  local entries, why = entries_of(text)
  if entries == nil then return false, base .. ": " .. why end
  local made, unmade = Fs.mkdirs(dest)
  if made == nil then return false, tostring(unmade) end
  for _, entry in ipairs(entries) do
    local from, to, path = base .. "/" .. Url.escape(entry.name), dest .. "/" .. entry.name, under .. entry.name
    if entry.kind == "dir" then
      local pulled, trouble = mirror.pull(from, to, get, say, path .. "/")
      if not pulled then return false, trouble end
    else
      local held = Fs.read(to)
      if held ~= nil and Hash.hex_sha256(held) == entry.sha256 then
        say("skipped " .. path)
      else
        local data, missing = get(from)
        if data == nil then return false, missing end
        if Hash.hex_sha256(data) ~= entry.sha256 then
          return false, path .. ": its bytes do not match the listing's sha256"
        end
        local wrote, refused = Fs.write(to, data)
        if wrote == nil then return false, tostring(refused) end
        say("fetched " .. path)
      end
    end
  end
  return true, ""
end

return mirror
