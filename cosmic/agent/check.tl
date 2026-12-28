--- @public
--- Checks to use as an agent's `before` hook ([`Agent.Before`]). Each returns a reason to block a call, or nil to
--- allow it. These checks form the agent's policy layer over what a call intends to do. The sandbox (`sandbox`,
--- cosmic.agent.policy) enforces what running code can actually do.
---
--- Each check sees both the model's tool calls and a snippet's calls into the agent (`caller` "code", named history,
--- mcp.servers, mcp.tools or mcp.call). Include those snippet call names if snippets are allowed to make them.
---
---     agent.before = Check.all({
---       Check.only({ "run", "history" }),
---       Check.budget({ run = 20 }),
---     })

local type Agent = require("cosmic.agent")
local Sandbox = require("cosmic.sandbox")
local String = require("cosmic.string")

local record Check
end

--- Runs each check in `checks` in order and returns the first reason that blocks the call.
function Check.all(checks: {Agent.Before}): Agent.Before
  return function(call: Agent.Call): string?
    for _, c in ipairs(checks) do
      local reason = c(call)
      if reason ~= nil then return reason end
    end
    return nil
  end
end

--- Blocks any call whose name is not in `names`, covering both tools and snippet calls into the agent. For example,
--- `{ "run" }` blocks all snippet calls, while `{ "run", "history", "mcp.servers", "mcp.tools", "mcp.call" }` lets
--- snippets query and reach the MCP servers.
function Check.only(names: {string}): Agent.Before
  local named: mut {string: boolean} = {}
  for _, n in ipairs(names) do
    named[n] = true
  end
  return function(call: Agent.Call): string?
    if named[call.name] == true then return nil end
    return "the agent may not call " .. call.name
  end
end

--- Blocks calls to each name in `counts` once its limit is reached. Counts start when the check is created, so create
--- one per agent. Because every allowed call is counted, put this check last in [`Check.all`] so earlier checks run
--- first. Calls are counted by name regardless of caller, so tools and snippet calls (such as history) have separate
--- counts.
---
---     agent.before = Check.budget({ run = 20, write = 5 })
function Check.budget(counts: {string: integer}): Agent.Before
  local made: mut {string: integer} = {}
  return function(call: Agent.Call): string?
    local most = counts[call.name]
    if most == nil then return nil end
    local n = (made[call.name] or 0) + 1
    if n > most then
      return "the agent has called " .. call.name .. " " .. String.counted(most, "time") .. ", its budget"
    end
    made[call.name] = n
    return nil
  end
end

--- Blocks a call if it touches a path (one of the tool's `paths`) that `policy` does not permit
--- ([`Sandbox.permits`], relative to the call's directory). Each path is checked by its real path, and creating a
--- file requires `c` on its directory. Tools that report no paths pass. That includes run, whose snippets can still
--- reach whatever the sandbox allows; restrict those with the sandbox or [`Check.only`]. Snippet calls into the agent
--- have no paths.
---
---     agent.before = Check.paths({ grants = { { path = cwd, letters = "rwc" }, { path = "/usr", letters = "r" } } })
function Check.paths(policy: Sandbox.Policy): Agent.Before
  return function(call: Agent.Call): string?
    -- Matches what the tools do: check each subsequent action on a path against the real path returned by the
    -- previous check.
    local real_of: mut {string: string} = {}
    for _, t in ipairs(call.paths) do
      local real, why = Sandbox.permits(policy, real_of[t.path] or t.path, t.action, call.cwd)
      if real == nil then
        return "the agent may not " .. t.action .. " " .. t.path .. ": " .. tostring(why)
      end
      real_of[t.path] = real
    end
    return nil
  end
end

--- Blocks a call unless `yes` returns true, allowing a UI to prompt the user.
function Check.ask(yes: function(call: Agent.Call): boolean): Agent.Before
  return function(call: Agent.Call): string?
    if yes(call) then return nil end
    return "the user said no to " .. call.name
  end
end

return Check
