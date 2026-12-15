--- Why a tool is stale against the tree: the modules of the tree the
--- running binary does not carry as the tree has them, as the line that
--- says the tool is rebuilding names them.

local Hash = require("cosmic.hash")
local Store = require("cosmic.store")
local plural = require("internal.build.plural")
local work = require("internal.build.work")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): all.
local _ = require("internal.build.reads.all")

local record stale_reason
  --- What [`stale_reason.moved`] found.
  record Moved
    --- The modules that moved, the edited ones first, then the new.
    names: {string}
    --- How many modules of the tree it compared, the Teal compiler the tree vendors aside.
    compared: integer
  end
end

--- The modules of the tree in `handle`, open and staged, that the running
--- binary does not carry as the tree has them: those it carries with
--- other source first (an edit), then those it lacks (a new module), each
--- part in path order, and how many of the tree's it compared. Only what a tool is made of counts
--- ([`identity.is_tool`], the `tool` table): a module under `ci/`, which
--- no tool carries, is no reason for one to be stale. An empty list
--- where none moved. Nil and "" where the tree cannot be read; nil and
--- the reason where the binary holds a module without its source
--- ([`Store.withheld`]), which is neither moved nor not.
function stale_reason.moved(handle: work.Handle): stale_reason.Moved?, string
  local rows, _ = handle.db:rows(
    "SELECT path, source_hash, origin = 'tree' FROM inputs WHERE (origin = 'tree' " ..
      "AND kind IN ('module', 'main') AND file IN (SELECT path FROM tool)) " ..
      "OR origin = 'vendor' ORDER BY path")
  if rows == nil then
    return nil, ""
  end
  local edited: mut {string} = {}
  local lacked: mut {string} = {}
  local compared = 0
  for _, row in ipairs(rows) do
    if row:integer(3) == 1 then compared = compared + 1 end
    local source, _ = Store.source(row:text(1))
    if source == nil then
      -- A module held without its source has not moved: say what is wrong rather than that it did.
      local withheld, withheld_trouble = Store.withheld(row:text(1))
      if withheld == nil then return nil, tostring(withheld_trouble) end
      if withheld is string then return nil, withheld end
      lacked[#lacked + 1] = row:text(1)
    elseif Hash.hex_sha256(source) ~= row:text(2) then
      edited[#edited + 1] = row:text(1)
    end
  end
  for _, name in ipairs(lacked) do
    edited[#edited + 1] = name
  end
  return { names = edited, compared = compared }, ""
end

--- What follows "the tool is stale; rebuilding it from the tree": how
--- many modules [`stale_reason.moved`] finds and the first three, as
--- " (2 modules moved: build.a, build.b)". "" where none is found (what
--- moved was not a module) or the tree cannot be read. Where the binary
--- holds a module without its source ([`Store.withheld`]), the reason
--- instead.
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
