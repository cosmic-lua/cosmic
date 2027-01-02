--- The names [`cosmic.git`] reads and writes: object names, ref names and paths, and which of them git refuses.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local RelativeName = require("internal.cosmic.relative_name")

local record GitNames
  ZERO_OID: string
end

GitNames.ZERO_OID = string.rep("0", 40)

--- The raw (20-byte) form of a hex oid already checked by [`GitNames.is_oid`].
function GitNames.raw_of(oid: string): string
  return Codec.unhex(oid)!
end

--- Returns true if `name` is a ref name git accepts; see [`Git.valid_ref`].
function GitNames.valid_ref(name: string): boolean
  if name == "HEAD" then return true end
  if name:find("^refs/") == nil or name:sub(-1) == "/" or name:sub(-1) == "." then return false end
  if name:find("..", 1, true) ~= nil or name:find("@{", 1, true) ~= nil or name:find("//", 1, true) ~= nil then
    return false
  end
  if name:find("[%z\1-\31\127 ~%^:%?%*%[\\]") ~= nil then return false end
  for part in name:gmatch("[^/]+") do
    if part:sub(1, 1) == "." or part:sub(-5) == ".lock" then return false end
  end
  return true
end

function GitNames.is_oid(s: string): boolean
  return #s == 40 and s:find("^[0-9a-f]+$") ~= nil
end

--- Returns the hex name of an object, hashed with collision detection as git does. Returns nil and a Failure if the
--- object holds a block from a known SHA-1 collision attack, which could share its name with another object.
function GitNames.oid_of(kind: string, data: string): (string) | (nil, Failure)
  local digest, trouble = Hash.sha1dc(kind .. " " .. tostring(#data) .. "\0", data)
  if digest == nil then return nil, Failure.within(trouble, "git: a " .. kind .. " object") end
  return Codec.hex(digest)
end

--- Whether the last part of `path` is `.gitmodules` in any spelling a case-folding, HFS+, or NTFS file system treats
--- as `.gitmodules`. This includes NTFS short names ("gitmod~1" to "gitmod~4") and the hashed "gi7eba~N" form from
--- git's is_ntfs_dotgitmodules.
function GitNames.is_gitmodules(path: string): boolean
  local name = RelativeName.folded((path:gsub("^.*/", "")))
  if name == ".gitmodules" or name:find("^gitmod~[1-4]$") ~= nil then return true end
  if #name > 8 then return false end
  local stem, number = name:match("^([^~]+)~([1-9]%d*)$")
  if stem == nil or number == nil or #stem > 6 then return false end
  return ("gi7eba"):sub(1, #stem) == stem
end

--- Returns why git refuses `path` as an index path (verify_path), or nil if valid. It refuses empty parts, `.`, `..`,
--- NUL, `.git` in any spelling a case-folding, HFS+, or NTFS file system treats as `.git`, or a backslash (which
--- Windows and tools that map it read as a directory separator).
function GitNames.path_trouble(path: string): string?
  if path == "" then return "an empty path names no file" end
  if path:find("%z") ~= nil then return "path holds a NUL" end
  if path:find("\\", 1, true) ~= nil then return "path holds a backslash" end
  if path:sub(1, 1) == "/" or path:sub(-1) == "/" or path:find("//", 1, true) ~= nil then
    return "path holds an empty part"
  end
  -- Only a part starting with ".", "g", "G", or a code point HFS+ ignores (all past ASCII) can be ".", "..", or fold
  -- to ".git" or "git~1". Skip the loop when no part starts that way.
  if path:find("^[%.gG\128-\255]") == nil and path:find("/[%.gG\128-\255]") == nil then
    return nil
  end
  for part in path:gmatch("[^/]+") do
    local c = part:byte(1)!
    if c == 46 or c == 103 or c == 71 or c >= 128 then
      if part == "." or part == ".." or RelativeName.is_git(part) then
        return "path holds a \"" .. part .. "\" part"
      end
    end
  end
  return nil
end

--- The letter git writes after a backslash for a byte, where it has one.
local QUOTED_BYTES <const>: {integer:string} = {
  [0x07] = "a", [0x08] = "b", [0x09] = "t", [0x0A] = "n", [0x0B] = "v", [0x0C] = "f", [0x0D] = "r", [0x22] = '"',
  [0x5C] = "\\",
}

--- Returns `name` formatted as git writes it in a diff. If `name` holds a control byte, a quote, a backslash, or
--- (when `high` is true, for core.quotePath) a byte past ASCII, it is wrapped in double quotes with those bytes
--- escaped as in C.
function GitNames.quoted(name: string, high: boolean): string
  local unusual = if high then '[%c"\\\x80-\xFF]' else '[%c"\\]' end
  if name:find(unusual) == nil then return name end
  return '"' .. name:gsub(unusual, function(c: string): string
    local byte = c:byte()!
    return "\\" .. (QUOTED_BYTES[byte] or string.format("%03o", byte))
  end) .. '"'
end

return GitNames
