--- The `lsp` verb's registration: the server is [`internal.build.lsp`], whose `run` reads the command line.

local lsp = require("internal.build.lsp")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- The `lsp` verb as [`cmd/cosmic/verb_list.tl`] lists it.
verb.spec = {
  name = "lsp",
  run = lsp.run,
  bare = true,
  fresh = true,
  reads = true,
  recheck_on_refusal = nil,
  summarizes_failure = nil,
  exits = "`lsp` speaks the Language Server Protocol on its standard output and " ..
    "exits 0 after `shutdown`, at `exit` or the stream's end, 1 at an `exit` or an end " ..
    "with no `shutdown` before it or a stream that breaks; listening, it exits 0 when " ..
    "SIGHUP, SIGINT or SIGTERM stops it and 5 when it cannot listen, as at a socket file already there; " ..
    "2 for a command line it refuses.",
  passthrough = "it serves until its editor exits, which a case of the verb list cannot be",
  guide = "none: an editor starts it, not a person",
  tests = { "internal.build.lsp.check_test", "internal.build.lsp.dependents_test", "internal.build.lsp.handoff_test", "internal.build.lsp.handoff_tool_test", "internal.build.lsp.lines_test", "internal.build.lsp.protocol_test", "internal.build.lsp.session_test",
    "internal.build.lsp.source_test", "internal.build.lsp.tool_test" },
}

return verb
