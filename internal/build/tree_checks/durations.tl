--- Checks that every duration in the standard library names its unit (`timeout_ns`, not `timeout`), so a caller does
--- not need to read the doc to know what to pass.

local _ = require("internal.build.reads.all")
local tree_common = require("internal.build.tree_checks.common")
local tree_signatures = require("internal.build.tree_checks.signatures")
local type build_schema = require("internal.build.schema")
local type Build = build_schema.Build

local record tree_durations
end

--- Words that name a length of time. A name that equals one of these words, or ends with `_` followed by one, has no
--- unit.
local WORDS: {string} = { "timeout", "interval", "ttl", "max_age", "wait", "grace", "leeway", "keepalive", "expires_in" }

--- The fields and parameters that still name no unit, by `<module> <symbol>`.
-- TODO: rename [`Test.Policy`]'s `timeout` to `timeout_seconds` once internal/ci/cosmic-driver.pin names a release with it,
-- since the pinned release checks internal/ci/'s tests, which set it.
local held_back: {string} = { "cosmic.test Needs.timeout" }

--- Returns true if `name` is a length of time that names no unit.
function tree_durations.unitless(name: string): boolean
  for _, word in ipairs(WORDS) do
    if name == word or name:sub(-#word - 1) == "_" .. word then return true end
  end
  return false
end

--- Returns the names of integer fields or parameters in `signature` (for a field or a function) for which
--- [`tree_durations.unitless`] returns true.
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

--- Returns findings as `<file>:<line>: <module> <symbol> ...` for each public field or parameter in `db` (except the
--- agent's modules) that names a length of time with no unit and is not in `held`. Also reports each entry in `held`
--- that matches no such field or parameter. `held` defaults to the list above.
function tree_durations.durations(db: Build, held?: {string}): {string}
  return tree_signatures.told(db, "%integer%", held or held_back, tree_durations.named, function(name: string): string
    return " names `" .. name .. "`, a length of time, with no unit: name it `" .. name ..
      "_ns`, or, where a protocol sets the unit, `" .. name .. "_seconds` or `" .. name .. "_ms`"
  end, " is listed in internal/build/tree_checks/durations.tl as naming no unit, but no " ..
      "public field or parameter of that name does: take it out")
end

return tree_durations
