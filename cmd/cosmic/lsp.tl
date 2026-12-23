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
  -- TODO: a `cosmic lsp` that listens (`--listen`, `--socket`) goes on checking
  -- with the tool it started with, though the tree outdates it while it runs,
  -- and one that started while another run held the locks
  -- ([`reboot.unchecked`]) serves the stubs last staged, or none, until it is
  -- restarted. Only a session over standard input and output holds its tool to
  -- the tree at each stage ([`reboot.recheck`]), handing itself to the rebuilt
  -- tool that replaces the process ([`internal.build.lsp.handoff`]); a listener's
  -- process serves many editors, and replacing it would end every connection
  -- but the one that asked. It waits on a hand-over of every connection's
  -- session, which a listener with the sockets inherited (`SO_REUSEPORT` or a
  -- descriptor handed on `exec`) would make, or on a check that rebuilds the
  -- tool without replacing the process ([`reboot.stale_exit`] re-enters the
  -- command line).
  fresh = true,
  reads = true,
  recheck_on_refusal = nil,
  summarizes_failure = nil,
  takes = "where to listen",
  exits = "`lsp` speaks the Language Server Protocol on its standard output and " ..
    "exits 0 after `shutdown`, at `exit` or the stream's end, 1 at an `exit` or an end " ..
    "with no `shutdown` before it or a stream that breaks; listening, it exits 0 when " ..
    "SIGHUP, SIGINT or SIGTERM stops it and 1 when it cannot listen, as at a socket file already there; " ..
    "2 for a command line it refuses.",
  passthrough = "it serves until its editor exits, which a case of the verb list cannot be",
  guide = "none: an editor starts it, not a person",
  tests = { "internal.build.lsp.check_test", "internal.build.lsp.dependents_test", "internal.build.lsp.handoff_test", "internal.build.lsp.handoff_tool_test", "internal.build.lsp.lines_test", "internal.build.lsp.protocol_test", "internal.build.lsp.session_test",
    "internal.build.lsp.source_test", "internal.build.lsp.tool_test" },
}

return verb
