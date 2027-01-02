--- The bytes of git's commits and trees, for [`cosmic.git`].

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local GitNames = require("internal.cosmic.git_names")
local type GitTypes = require("internal.cosmic.git_types")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")

local record GitObjects
  --- The most bytes one object may expand to: a small zlib stream or
  --- delta can claim far more than it holds.
  MAX_OBJECT: integer
  KINDS: {integer:GitTypes.Kind}
  KIND_NAMES: {string:GitTypes.Kind}
end

GitObjects.MAX_OBJECT = 1 << 28
GitObjects.KINDS = { [1] = "commit", [2] = "tree", [3] = "blob", [4] = "tag" }
GitObjects.KIND_NAMES = { commit = "commit", tree = "tree", blob = "blob", tag = "tag" }

local function parse_person(line: string): GitTypes.Person?
  local name, email, time, tz = line:match("^(.-) <(.-)> (%-?%d+) ([%+%-]%d%d%d%d)$")
  if name == nil or email == nil or time == nil or tz == nil then return nil end
  return { name = name, email = email, time = math.tointeger(tonumber(time)) or 0, tz = tz }
end

function GitObjects.format_person(p: GitTypes.Person): string
  return p.name .. " <" .. p.email .. "> " .. tostring(p.time) .. " " .. p.tz
end

function GitObjects.parse_commit(oid: string, data: string): (GitTypes.Commit) | (nil, Failure)
  local header_end = data:find("\n\n", 1, true)
  local header = if header_end ~= nil then data:sub(1, header_end) else data .. "\n" end
  local message = if header_end ~= nil then data:sub(header_end + 2) else "" end
  local tree: string?
  local parents: mut {string} = {}
  local author, committer: GitTypes.Person?, GitTypes.Person?
  for line in header:gmatch("([^\n]*)\n") do
    local key, value = line:match("^(%S+) (.*)$")
    if key == nil or value == nil then
      -- a continuation line of a multi-line header (gpgsig, mergetag)
    elseif key == "tree" and tree == nil then
      tree = value
    elseif key == "parent" then
      parents[#parents + 1] = value
    elseif key == "author" and author == nil then
      author = parse_person(value)
    elseif key == "committer" and committer == nil then
      committer = parse_person(value)
    end
  end
  if tree == nil or not GitNames.is_oid(tree) or author == nil or committer == nil then
    return refuse("commit " .. oid .. " is malformed")
  end
  return {
    oid = oid, tree = tree, parents = parents,
    author = author, committer = committer, message = message,
  }
end

function GitObjects.parse_tree(oid: string, data: string): ({GitTypes.TreeEntry}) | (nil, Failure)
  local entries: mut {GitTypes.TreeEntry} = {}
  local at = 1
  while at <= #data do
    local space = data:find(" ", at, true)
    local nul = space and data:find("\0", space, true)
    if space == nil or nul == nil or nul + 20 > #data then
      return refuse("tree " .. oid .. " is malformed")
    end
    entries[#entries + 1] = {
      mode = data:sub(at, space - 1),
      name = data:sub(space + 1, nul - 1),
      oid = Codec.hex(data:sub(nul + 1, nul + 20)),
    }
    at = nul + 21
  end
  return entries
end

--- Returns whether `mode` is a tree mode. Old histories may write it with leading zeros.
function GitObjects.is_tree_mode(mode: string): boolean
  return mode == "40000" or mode:find("^0+40000$") ~= nil
end

--- Returns a tree entry's `mode` as the integer stored in an index entry.
function GitObjects.mode_number(mode: string): integer
  return math.tointeger(tonumber(mode, 8)) or 0
end

function GitObjects.mode_text(mode: integer): string
  return string.format("%o", mode)
end

--- Returns the sort key for a tree entry: subtrees sort as if `name` ended in `/`.
function GitObjects.tree_key(name: string, mode: integer): string
  return if mode == 0x4000 then name .. "/" else name end
end

return GitObjects
