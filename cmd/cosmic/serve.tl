--- `cosmic serve` runs a service of the standard library until a signal comes: each one is started in the same way, by the
--- name of its socket. Errors and news go to standard error as `cosmic: serve: NAME: ...`. Its `spec`
--- (cmd/cosmic/verb_spec.tl) is `bare`.
---
--- Exit codes:
---
--- - 0: a signal ended it.
--- - 2: refused command line.
--- - 5: it cannot listen, such as when the service runs already, or what it serves cannot be read.

local type Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Service = require("cosmic.service")
local Verb = require("cmd.cosmic.help.serve")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic serve` verb.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
end

--- What serves each service, until a signal comes. `agent` is not here: the command line of `cosmic agent` runs it.
local SERVES <const>: {string: function(): (true) | (nil, Failure)} = {
  claude = function(): (true) | (nil, Failure)
    return require("cosmic.agent.claude_code.srv").run()
  end,
  cmd = function(): (true) | (nil, Failure)
    return Service.run("cmd", require("cosmic.child.srv").open)
  end,
  unix = function(): (true) | (nil, Failure)
    return Service.run("unix", require("cosmic.net.unix.srv").open)
  end,
}

--- Runs the command in `read`, and returns the exit code.
local function run_read(read: verb_spec.Read): integer
  local name = assert(read.path[1], "Flags.dispatch refuses a line that names no subcommand")
  local complain = bare.complainer("serve: " .. name, bare.err)
  if #read.line.words > 0 then
    complain("takes no words; " .. Flags.usage(Verb, "cosmic serve", { name }))
    return bare.refused
  end
  local hostname = read.line.values["--hostname"]
  if hostname ~= nil and not require("cmd.cosmic.tailnet_run").can_name(hostname) then
    complain("--hostname takes one DNS label: letters, digits and inner hyphens")
    return bare.refused
  end
  if name == "agent" then return require("cmd.cosmic.agent").serve(read) end
  -- The programs that it starts still get the keys in the environment. Other processes cannot read them from this one.
  require("cosmic.agent.auth").hide_secrets()
  local served, why = require("cmd.cosmic.serve_offer").run(name, { hostname = hostname, port = read.line.integers["--port"] }, assert(SERVES[name]), complain)
  if served == nil then
    complain(why.message)
    return bare.undone
  end
  return bare.ok
end

--- The `serve` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no tree, so it is never stale-checked.
verb.spec = {
  name = "serve", bare = true,
  parsed = run_read,
  exits = "`serve` prints nothing to standard output. It exits 0 when a signal ends it, 2 when it refuses its command line, and 5 when " ..
    "it cannot listen, such as when the service runs already.",
  passthrough = "it runs until a signal and prints no verdict (cmd/cosmic/serve_tool_test.tl)",
  guide = "more quick tools",
  tests = { "cmd.cosmic.serve_offer_test", "cmd.cosmic.serve_tool_test", "cmd.cosmic.serve_agent_tool_test" },
}

return verb
