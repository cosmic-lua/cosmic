--- @public
--- Replaces exact text in a file's body, as [`Edit.file`] and cosmic agent's edit tool do. Each old text must appear
--- once in the original body, and no two matches may overlap. Matching uses LF line ends, as a model writes them, and
--- a CRLF body keeps its CRLF line ends.
---
---     local body = assert(Edit.apply("one teh two\n", { { old = "teh", new = "the" } }, "notes.txt", "old"))

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")

local record Edit
  --- One replacement: `old`, which the body holds once, becomes `new`.
  record Replacement
    --- The text to replace.
    old: string
    --- What takes its place.
    new: string
  end
end

--- Returns `text` with LF line ends.
local function lf(text: string): string
  local out = text:gsub("\r\n", "\n")
  return out
end

--- Applies `edits` to `raw` and returns the updated text and the count of edits made. On failure, returns nil and a
--- failure that names `path`, the replacement field `field` (such as `oldText` for the tool), and each replacement's
--- index starting from `first`. `first` defaults to 0 (as in a JSON list) and is 1 for a snippet's list.
function Edit.apply(raw: string, edits: {Edit.Replacement}, path: string, field: string, first?: integer):
    (string, integer) | (nil, Failure)
  if #edits == 0 then return nil, Failure.new("edits must hold at least one replacement") end
  local crlf = raw:find("\r\n", 1, true) ~= nil
  local body = lf(raw)
  local order: mut {integer} = {}
  local starts: mut {integer: integer} = {}
  for i, e in ipairs(edits) do
    local name = string.format("edits[%d]", i - 1 + (first or 0))
    local old = lf(e.old)
    if old == "" then return nil, Failure.new(name .. "." .. field .. " must not be empty") end
    local at = body:find(old, 1, true)
    if at == nil then
      return nil, Failure.new("Could not find " .. name .. " in " .. path .. ". The " .. field ..
          " must match exactly, including all whitespace and newlines.")
    end
    if body:find(old, at + 1, true) ~= nil then
      return nil, Failure.new("Found more than one occurrence of " .. name .. " in " .. path .. ". Each " .. field ..
          " must be unique: give more context to make it so.")
    end
    starts[i] = at
    order[#order + 1] = i
  end
  table.sort(order, function(a: integer, b: integer): boolean
    return (starts[a] or 0) < (starts[b] or 0)
  end)
  local out: mut {string} = {}
  local from = 1
  for _, i in ipairs(order) do
    local e = assert(edits[i])
    local at = starts[i] or 0
    if at < from then
      return nil, Failure.new("Two edits overlap in " .. path .. ": merge them into one.")
    end
    out[#out + 1] = body:sub(from, at - 1)
    out[#out + 1] = lf(e.new)
    from = at + #lf(e.old)
  end
  out[#out + 1] = body:sub(from)
  local edited = table.concat(out)
  if crlf then edited = edited:gsub("\n", "\r\n") end
  return edited, #order
end

--- Applies `edits` to the file at `path` instead of rewriting it whole. Each `old` text must appear once in the
--- original file, no two matches may overlap, and a CRLF file keeps its CRLF line ends ([`Edit.apply`] gives the full
--- rules). If `path` is a link, the target file changes and the link stays. Returns the number of edits made, or nil
--- and a [`Failure`] that names the edit by its 1-based index in `edits` and how to fix it. On failure, the file does
--- not change.
---
---     local made = Edit.file("notes.md", { { old = "teh", new = "the" } })!
function Edit.file(path: string, edits: {Edit.Replacement}): (integer) | (nil, Failure)
  local file = path
  for _ = 1, 40 do
    local target, _ = Fs.readlink(file)
    if target == nil then break end
    file = if target:sub(1, 1) == "/" then target else Fs.dirname(file) .. "/" .. target end
  end
  local raw, why = Fs.read(file)
  if raw == nil then return nil, why end
  local edited, made = Edit.apply(raw, edits, path, "old", 1)
  if edited == nil then return nil, made end
  local ok, write_why = Fs.write(file, edited)
  if not ok then return nil, write_why end
  return made
end

return Edit
