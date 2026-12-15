--- The `fix` verb's registration: its command line and run are [`internal.build.fix`]'s `run`, which the agent and the
--- language server share the library of.

local fix = require("internal.build.fix")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- The `fix` verb as [`cmd/cosmic/verb_list.tl`] lists it.
verb.spec = {
  name = "fix",
  summarizes_failure = true,
  guide = "none: a tree-maintenance verb, described by `cosmic help fix`; the quickstart does not cover checking a tree",
  tests = { "internal.build.fix.fix_test" },
  run = function(argv: {string}): integer return fix.run(argv) end,
  bare = false,
  takes = "the files or directories to act on",
}

return verb
