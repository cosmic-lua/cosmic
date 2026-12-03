--- The `test` verb's registration: its command line and run are [`build.test`]'s `run`, the harness that the
--- store, coverage and the doctests share.

local test = require("build.test")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- The `test` verb as [`cmd/cosmic/verb_list.tl`] lists it.
verb.spec = {
  name = "test",
  guide = "none: the verb is for the tree's own checks and is described by `cosmic help test`; the quickstart is about reading data and writing programs, not running a tree's suite",
  tests = { "build.test_test", "build.test_selection_test" },
  run = function(argv: {string}): integer return test.run(argv) end,
  bare = false,
  takes = "exact module names, source paths and directories",
}

return verb
