--- The `fix` verb: what its command line asks of [`internal.build.fix`], which the agent and the language server share the
--- library of.

local fix = require("internal.build.fix")
local voice = require("internal.build.fix_voice")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- Runs the `cosmic fix` line read.
local function run(read: verb_spec.Read): integer
  voice.verb = "fix"
  local parsed = read.line
  for _, path in ipairs(parsed.words) do
    if path == "" then
      voice.complain("an empty file name")
      return 2
    end
  end
  return fix.run({ argv = read.argv, paths = parsed.words, changed = parsed.set["--changed"] == true,
    rename = parsed.values["--rename"] })
end

--- The `fix` verb as [`cmd/cosmic/verb_list.tl`] lists it.
verb.spec = {
  name = "fix",
  summarizes_failure = true,
  guide = "none: a tree-maintenance verb, described by `cosmic help fix`; the quickstart does not cover checking a tree",
  tests = { "internal.build.fix.fix_test" },
  parsed = run,
  bare = false,
}

return verb
