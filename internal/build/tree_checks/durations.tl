--- The check of the tree that a duration of the standard library names its unit: `timeout_ns`, not `timeout`, so
--- a caller need not read the doc to know what to pass.

local _ = require("internal.build.reads.all")
local tree_common = require("internal.build.tree_checks.common")
local tree_signatures = require("internal.build.tree_checks.signatures")
local type build_schema = require("internal.build.schema")
local type Build = build_schema.Build

local record tree_durations
end

--- The words that name a length of time: a name that is one, or ends in `_` and one, says no unit.
local WORDS: {string} = { "timeout", "interval", "ttl", "max_age", "wait", "grace", "leeway", "keepalive", "expires_in" }

--- The fields and parameters that still name no unit, by `<module> <symbol>`.
-- TODO: rename [`Test.Policy`]'s `timeout` to `timeout_seconds` once internal/ci/cosmic-driver.pin names a release with it,
-- since the pinned release checks internal/ci/'s tests, which set it.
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
  return tree_signatures.told(db, "%integer%", held or held_back, tree_durations.named, function(name: string): string
    return " names `" .. name .. "`, a length of time, with no unit: name it `" .. name ..
      "_ns`, or, where a protocol sets the unit, `" .. name .. "_seconds` or `" .. name .. "_ms`"
  end, " is listed in internal/build/tree_checks/durations.tl as naming no unit, but no " ..
      "public field or parameter of that name does: take it out")
end

return tree_durations
