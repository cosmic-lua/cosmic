--- The check of the tree that a duration of the standard library names its unit: `timeout_ns`, not `timeout`, so
--- a caller need not read the doc to know what to pass.

local _ = require("internal.build.reads.all")
local symbols = require("internal.cosmic.symbols")
local tree_common = require("internal.build.tree_checks.common")
local type build_schema = require("internal.build.schema")
local type Build = build_schema.Build

local record tree_durations
end

--- The words that name a length of time: a name that is one, or ends in `_` and one, says no unit.
local WORDS: {string} = { "timeout", "interval", "ttl", "max_age", "wait", "grace", "leeway", "keepalive", "expires_in" }

--- The fields and parameters that still name no unit, by `<module> <symbol>`.
-- TODO: rename [`Test.Policy`]'s `timeout` to `timeout_seconds` once ci/cosmic-driver.pin names a release with it,
-- since the pinned release checks ci/'s tests, which set it.
local held_back: {string} = { "cosmic.test Needs.timeout" }

--- Whether `name` is a length of time that names no unit.
function tree_durations.unitless(name: string): boolean
  for _, word in ipairs(WORDS) do
    if name == word or name:sub(-#word - 1) == "_" .. word then return true end
  end
  return false
end

--- The integer fields or parameters of `signature` (a field's, or a function's) that [`tree_durations.unitless`]
--- takes.
function tree_durations.named(signature: string): {string}
  local out: mut {string} = {}
  local function look(one: string)
    local name = one:gsub("^mut ", ""):match("^([%w_]+)%??: integer%??$")
    if name ~= nil and tree_durations.unitless(name) then out[#out + 1] = name end
  end
  local split = tree_common.signature_split(signature)
  if split == nil then
    look(signature)
  else
    for _, param in ipairs(tree_common.parts(split.params, ",")) do
      look(param)
    end
  end
  return out
end

--- Each public field or parameter of `db`, the agent's modules apart, that names a length of time with no unit and
--- is not of `held` (by default the list above), as `<file>:<line>: <module> <symbol> ...`, and each of `held` that no
--- longer does.
function tree_durations.durations(db: Build, held?: {string}): {string}
  local rows, trouble = db:rows(
    "SELECT d.module, d.symbol, d.signature, d.file, d.line FROM docs d WHERE " .. symbols.shown_docs("d", true) ..
      " AND d.signature LIKE '%integer%' AND d.module <> 'cosmic.agent' AND d.module NOT GLOB 'cosmic.agent.*'" ..
      " ORDER BY d.file, d.line, d.id")
  if rows == nil then
    return { "reading the docs: " .. tostring(trouble) }
  end
  local left: mut {string: boolean} = {}
  for _, name in ipairs(held or held_back) do
    left[name] = true
  end
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    local symbol = row:text(1) .. " " .. row:text(2)
    for _, name in ipairs(tree_durations.named(row:text(3))) do
      if left[symbol] == true then
        seen[symbol] = true
      else
        out[#out + 1] = row:text(4) .. ":" .. tostring(row:integer(5)) .. ": " .. symbol .. " names `" .. name ..
          "`, a length of time, with no unit: name it `" .. name .. "_ns`, or, where a protocol sets the unit, `" ..
          name .. "_seconds` or `" .. name .. "_ms`"
      end
    end
  end
  for _, symbol in ipairs(held or held_back) do
    if seen[symbol] ~= true then
      out[#out + 1] = symbol .. " is listed in internal/build/tree_checks/durations.tl as naming no unit, but no " ..
        "public field or parameter of that name does: take it out"
    end
  end
  return out
end

return tree_durations
