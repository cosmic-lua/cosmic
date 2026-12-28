--- Reports why a tool is stale against the tree. It lists the tree modules that the running binary lacks or carries
--- with different source, for the line that says the tool is rebuilding.

local Hash = require("cosmic.hash")
local Store = require("cosmic.store")
local Template = require("cosmic.template")
local analysis_schema = require("lang.analysis_schema")
local derivation = require("internal.build.derivation")
local plural = require("lang.plural")
local work = require("internal.build.work")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): all.
local _ = require("internal.build.reads.all")

local record stale_reason
  --- Result of [`stale_reason.moved`].
  record Moved
    --- The modules that moved, edited modules first, then new modules.
    names: {string}
    --- The number of tree modules compared, excluding the vendored Teal compiler.
    compared: integer
  end
end

--- One module of the tree: its name, and the hash of its source.
local record Carried
  name: string
  hash: string
end

--- Returns the compiled module for each tool template in `handle`'s tree, compiled with this binary's template
--- compiler. Templates are compiled here because a staged, unbuilt tree has no row, or an older row, for an edited
--- template. An edit to that compiler also moves a template, because the binary carries what an older compiler
--- produced. A refused template has no source this binary could carry, so its hash is "".
local function templates(handle: work.Handle): {Carried}?
  local rows, _ = handle.db:rows("SELECT path, CAST(data AS TEXT) FROM files " ..
      "WHERE path GLOB '*.tmpl' " .. analysis_schema.outside_apart("path") ..
      " AND path IN (SELECT path FROM tool) ORDER BY path")
  if rows == nil then return nil end
  local out: mut {Carried} = {}
  for _, row in ipairs(rows) do
    local file = row:text(1)
    local source, _ = Template.compile(row:text(2), file, { dialects = nil })
    out[#out + 1] = { name = derivation.template_module(file),
      hash = if source ~= nil then Hash.hex_sha256(source) else "" end }
  end
  return out
end

--- Returns the modules in `handle`'s open, staged tree that the running binary lacks or carries with different
--- source, plus the count of tree modules compared. Modules carried with different source (edited) come first, then
--- modules the binary lacks (new), each group in path order. Only modules that a tool is made of count
--- ([`identity.is_tool`], the `tool` table), including template modules. A module under `internal/ci/`, which no tool
--- carries, does not make a tool stale. Returns an empty list if no module moved. Returns nil and "" if the tree
--- cannot be read. Returns nil and the reason if the binary holds a module without its source ([`Store.withheld`]),
--- which is neither moved nor unchanged.
function stale_reason.moved(handle: work.Handle): stale_reason.Moved?, string
  local rows, _ = handle.db:rows(
    "SELECT path, source_hash, origin = 'tree' FROM inputs WHERE (origin = 'tree' " ..
      "AND kind IN ('module', 'main') AND file IN (SELECT path FROM tool)) " ..
      "OR origin = 'vendor' ORDER BY path")
  local made = templates(handle)
  if rows == nil or made == nil then
    return nil, ""
  end
  local compared = 0
  local modules: mut {Carried} = {}
  for _, row in ipairs(rows) do
    modules[#modules + 1] = { name = row:text(1), hash = row:text(2) }
    if row:integer(3) == 1 then compared = compared + 1 end
  end
  for _, one in ipairs(made) do
    modules[#modules + 1] = one
  end
  compared = compared + #made
  table.sort(modules, function(a: Carried, b: Carried): boolean return a.name < b.name end)
  local edited: mut {string} = {}
  local lacked: mut {string} = {}
  for _, one in ipairs(modules) do
    local source, _ = Store.source(one.name)
    if source == nil then
      -- A module held without its source has not moved. Report what is wrong instead of listing it as moved.
      local withheld, withheld_trouble = Store.withheld(one.name)
      if withheld == nil then return nil, tostring(withheld_trouble) end
      if withheld is string then return nil, withheld end
      lacked[#lacked + 1] = one.name
    elseif Hash.hex_sha256(source) ~= one.hash then
      edited[#edited + 1] = one.name
    end
  end
  for _, name in ipairs(lacked) do
    edited[#edited + 1] = name
  end
  return { names = edited, compared = compared }, ""
end

--- Returns the suffix for "the tool is stale; rebuilding it from the tree". It gives the count of modules
--- [`stale_reason.moved`] finds and the first three names, such as " (2 modules moved: build.a, build.b)". Returns ""
--- if no module moved (what moved was not a module) or if the tree cannot be read. Returns the reason instead if the
--- binary holds a module without its source ([`Store.withheld`]).
function stale_reason.of(handle: work.Handle): string
  local found, trouble = stale_reason.moved(handle)
  if found == nil then
    if trouble == "" then return "" end
    return " (" .. trouble .. ")"
  end
  local moved = found.names
  local count = #moved
  if count == 0 then
    return ""
  end
  local shown = table.concat(moved, ", ", 1, math.min(count, 3))
  local more = ""
  if count > 3 then more = " and " .. tostring(count - 3) .. " more" end
  return " (" .. plural.count(count, "module") .. " moved: " .. shown .. more .. ")"
end

return stale_reason
