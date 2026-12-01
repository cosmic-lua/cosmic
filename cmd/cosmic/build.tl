--- The `build` verb's registration: its command line and run are [`build.embed`]'s `run`, which boot, the
--- store and the tests share the library of.

local embed = require("build.embed")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- The `build` verb as [`cmd/cosmic/verb_list.tl`] lists it.
verb.spec = {
  name = "build",
  guide = "none: builds a program for shipping, which doc/guides/internal/portable-runtime.md covers; the quickstart does not",
  tests = { "build.embed_test", "cmd.cosmic.embed_tool_test", "cmd.cosmic.embed_portable_tool_test" },
  run = function(argv: {string}): integer return embed.run(argv) end,
  bare = false,
  takes = "the files or directories to act on",
}

return verb
