--- The check of the tree that no function of the standard library takes a flag by its place: a call such as
--- `Git.open(".", true)` does not say what `true` means.

local _ = require("internal.build.reads.all")
local tree_common = require("internal.build.tree_checks.common")
local tree_signatures = require("internal.build.tree_checks.signatures")
local type build_schema = require("internal.build.schema")
local type Build = build_schema.Build

local record tree_flags
end

--- The functions that still take a flag by its place, by `<module> <symbol>`.
-- TODO: take `script` and `held` in an options record once internal/ci/cosmic-driver.pin names a release with one, since
-- internal/ci/build_paths.tl runs on that release.
local placed: {string} = { "cosmic.proc relaunch_command" }

--- The optional boolean parameters of the function of `signature`, by name; none where it is no function.
function tree_flags.positional(signature: string): {string}
  local out: mut {string} = {}
  local split = tree_common.signature_split(signature)
  if split == nil then return out end
  for _, param in ipairs(tree_common.parts(split.params, ",")) do
    local bare = (param:gsub("^mut ", ""))
    local name = bare:match("^([%w_]+)%?: boolean$")
    if name ~= nil then out[#out + 1] = name end
  end
  return out
end

--- Each public function of `db`, the agent's modules apart, that takes a flag by its place
--- ([`tree_flags.positional`]) and is not of `held` (by default the list above), as
--- `<file>:<line>: <module> <symbol> ...`, and each of `held` that no longer does.
function tree_flags.flags(db: Build, held?: {string}): {string}
  return tree_signatures.told(db, "%?: boolean%", held or placed, tree_flags.positional, function(name: string): string
    return " takes `" .. name .. "?: boolean` by its place, which a caller writes as a bare `true`: take it in an " ..
      "options record (`opts?: { " .. name .. "?: boolean }`), or add a function for the other case"
  end, " is listed in internal/build/tree_checks/flags.tl as taking a flag by its place, " ..
      "but no public function of that name does: take it out")
end

return tree_flags
