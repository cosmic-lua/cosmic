--- The subcommands of `cosmic agent` that print what is kept or configured and run no turn: `sessions`, `show`, `prompt`
--- and `policy`.

local AgentGithub = require("cosmic.agent.github")
local Child = require("cosmic.child")
local Verb = require("cmd.cosmic.help.agent")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local String = require("cosmic.string")
local Poll = require("cosmic.poll")
local Policy = require("cosmic.agent.policy")
local Proc = require("cosmic.proc")
local Prompt = require("cosmic.agent.prompt")
local Sandbox = require("cosmic.sandbox")
local Sessions = require("cosmic.agent.sessions")
local Show = require("cosmic.agent.show")
local Time = require("cosmic.time")
local TerminalText = require("cosmic.terminal_text")
local Tools = require("cosmic.agent.tools")
local bare = require("internal.build.bare")
local AgentRun = require("cmd.cosmic.agent_run")
local AgentSession = require("cmd.cosmic.agent_session")
local type Run = AgentRun.Run

local record AgentShow
end

function AgentShow.sessions(r: Run, got: Flags.Parsed): integer
  if #got.words > 0 then
    r.complain("sessions: takes no words; " .. Flags.usage(Verb, "cosmic agent", { "sessions" }))
    return bare.refused
  end
  local db, why = AgentRun.store(r)
  if db == nil then
    r.complain("sessions: " .. tostring(why))
    return bare.undone
  end
  local list, list_why = Sessions.list(db, AgentRun.cwd(r), 20)
  local _, _ = db:close()
  if list == nil then
    r.complain("sessions: " .. tostring(list_why))
    return bare.undone
  end
  if got.set["--json"] == true then
    for _, e in ipairs(list) do
      local line, line_why = Json.encode({ id = e.id, started = e.started, model = String.as_utf8(e.model),
        messages = e.messages, context = e.context, cost = e.cost, first = String.as_utf8(e.first) })
      if line == nil then
        r.complain("sessions: session " .. tostring(e.id) .. ": " .. tostring(line_why))
        return bare.undone
      end
      local out, out_why = r.io.out(line .. "\n")
      if not bare.delivered(r.complain, out, out_why) then return bare.undone end
    end
    return bare.ok
  end
  if #list == 0 then
    r.io.err("sessions: none in " .. AgentRun.cwd(r))
    return bare.ok
  end
  local lines: mut {string} = { string.format("%-8s  %-19s  %-17s  %4s  %7s  %7s  %s\n", "id", "started", "model", "msgs",
    "context", "cost", "first prompt") }
  for _, e in ipairs(list) do
    lines[#lines + 1] = string.format("%-8s  %-19s  %-17s  %4d  %7s  %7s  %s\n", e.id, e.started, e.model, e.messages,
      AgentRun.tokens(e.context), string.format("$%.3f", e.cost), Show.brief(e.first))
  end
  return bare.written(r.complain, r.io.out(table.concat(lines)))
end

--- Writes `text` and a trailing newline to standard output, and returns the command's exit code.
local function printed(r: Run, text: string): integer
  return bare.written(r.complain, r.io.out(text .. "\n"))
end

--- How often `show --follow` looks for more.
local FOLLOWS <const> = Clock.ms(200)

--- Runs `cosmic agent show`: prints the newest kept session in this directory, or the one `--session` names, as
--- Markdown or JSON lines.
function AgentShow.show(r: Run, got: Flags.Parsed): integer
  if #got.words > 0 then
    r.complain("show: takes no words; " .. Flags.usage(Verb, "cosmic agent", { "show" }))
    return bare.refused
  end
  local id: string? = nil
  local given = got.values["--session"]
  if given ~= nil then
    if not Sessions.is_id(given) then
      r.complain("show: --session takes a session's id")
      return bare.refused
    end
    id = given
  end
  local db, why = AgentRun.store(r)
  if db == nil then
    r.complain("show: " .. tostring(why))
    return bare.undone
  end
  if id == nil then
    local latest, latest_why = Sessions.latest(db, AgentRun.cwd(r))
    if latest == nil or latest == false then
      local _, _ = db:close()
      r.complain("show: " .. (if latest == nil then tostring(latest_why) else "no session in " .. AgentRun.cwd(r) end))
      return if latest == nil then bare.undone else bare.failed end
    end
    id = latest
  end
  -- Reports when the session is missing or gone.
  local function lost(began: (integer | false)?, began_why: Failure?): integer
    local _, _ = db:close()
    r.complain("show: " .. (if began == nil then tostring(began_why) else "no session " .. id end))
    return bare.undone
  end
  local began, began_why = Sessions.began(db, id)
  if began == nil or began == false then return lost(began, began_why) end
  local delivered = true
  local function put(text: string)
    if not delivered then return end
    local out, out_why = r.io.out(text)
    delivered = bare.delivered(r.complain, out, out_why)
  end
  local zone, _ = Time.local_zone()
  local records = Show.records()
  local write = Show.transcript(put, { most_lines = if got.set["--full"] == true then nil else 40 end, zone = zone })
  local json, follows = got.set["--json"] == true, got.set["--follow"] == true
  -- Identifies the current database file. A deleted database stays open here and receives no new writes.
  local function file(): string
    local path, _ = AgentRun.store_path(r)
    if path == nil then return "" end
    local at, _ = Fs.stat(path)
    return if at == nil then "" else tostring(at.dev) .. ":" .. tostring(at.ino) end
  end
  local opened = file()
  local after = 0
  while delivered do
    local kept, why_not = Sessions.since(db, id, after)
    -- The id of a session that was deleted may be another's by now.
    local still, still_why = Sessions.began(db, id)
    if kept == nil or still ~= began then
      return lost(if kept == nil then nil else still end, why_not or still_why)
    end
    for _, one in ipairs(kept) do
      after = one.seq
      if json then
        put(assert(Json.encode(Show.message(one.message, one.at, one.model))) .. "\n")
      else
        for _, happened in ipairs(records.read(one.message, one.at, one.model)) do
          write(happened)
        end
      end
    end
    if not follows then
      if not json then
        for _, waiting in ipairs(records.waiting()) do
          write(waiting)
        end
      end
      break
    end
    -- `gone` is true when the pipe's reader has gone, which ends the wait.
    local gone, _ = Poll.wait(Fs.stdout.fd, 0, FOLLOWS)
    if gone == true then break end
    if file() ~= opened then return lost(false, nil) end
  end
  local _, _ = db:close()
  return if delivered then bare.ok else bare.undone end
end

function AgentShow.prompt(r: Run, got: Flags.Parsed): integer
  if #got.words > 0 then
    r.complain("prompt: takes no words; " .. Flags.usage(Verb, "cosmic agent", { "prompt" }))
    return bare.refused
  end
  local here = AgentRun.cwd(r)
  local loads, loads_why = AgentRun.modules_of(got)
  if loads == nil and loads_why ~= "" then
    r.complain("prompt: " .. loads_why)
    return bare.refused
  end
  local forge, forge_why = AgentGithub.from(r.io.env)
  if forge == nil then
    r.complain("prompt: " .. tostring(forge_why))
    return bare.undone
  end
  local servers, servers_why = AgentRun.mcp_servers(r, got)
  if servers == nil then
    r.complain("prompt: " .. servers_why)
    return bare.undone
  end
  local tools, tools_why = AgentSession.tools_of(got)
  if tools == nil then
    r.complain("prompt: " .. tools_why)
    return bare.undone
  end
  local commands = got.set["--commands"] == true
  -- The system prompt, then the working directory and the MCP servers that follow it, then the tools.
  local parts: mut {string} = { Prompt.build(here, Prompt.contexts(here, r.complain), { commands = commands,
    loads = loads, github = if forge ~= false then forge.prefix else nil end }), Prompt.where(here, servers) }
  for _, t in ipairs(tools) do
    parts[#parts + 1] = "<tool name=\"" .. t.name .. "\">\n" .. Tools.described(t, commands) .. "\n</tool>"
  end
  return printed(r, table.concat(parts, "\n\n"))
end

--- Removes the commands' kept home, made writable first where a tool
--- left it read-only (go's module cache).
local function clear_home(r: Run): integer
  local home = AgentRun.sandbox_home(r)
  if home == nil then return bare.ok end
  local there, _ = Fs.status(home)
  if there == nil or not there.exists then return bare.ok end
  local chmod, _ = Proc.find("chmod")
  local _, _ = Child.run({ chmod or "/bin/chmod", "-R", "u+w", home }, { stdout = "null", stderr = "null",
    timeout_ns = Clock.seconds(60) })
  local removed, why = Fs.remove_tree(home)
  if not removed then
    r.complain("policy: " .. home .. ": " .. tostring(why))
    return bare.undone
  end
  return printed(r, "removed " .. home)
end

function AgentShow.policy(r: Run, got: Flags.Parsed): integer
  if got.words[1] == "clear-home" and #got.words == 1 then return clear_home(r) end
  if #got.words > 0 then
    r.complain("policy: takes no words but clear-home; " .. Flags.usage(Verb, "cosmic agent", { "policy" }))
    return bare.refused
  end
  local p, why = AgentRun.policy_of(r, got, AgentRun.cwd(r))
  if p == nil then
    r.complain("policy: " .. tostring(why))
    return bare.refused
  end
  if p == false then
    return printed(r, "--sandbox off: no sandbox; the tools have your user's rights")
  end
  local merged, merged_why = Sandbox.union(p)
  if merged == nil then
    r.complain("policy: " .. tostring(merged_why))
    return bare.undone
  end
  -- The grants below apply to Host.bash. Without --commands, the worker runs no programs regardless of x grants.
  local programs = if got.set["--commands"] == true then "Host.bash runs programs allowed by the grants below (x)"
    else "none without --commands: the sandbox allows only cosmic to run, regardless of x grants below" end
  local lines: mut {string} = { "programs: " .. programs }
  for _, line in ipairs(Policy.describe(merged, AgentRun.sandbox_home(r))) do
    lines[#lines + 1] = line
  end
  for _, line in ipairs(AgentRun.left_out(r, got)) do
    -- A command may have chosen the name in this line.
    lines[#lines + 1] = TerminalText.escape(line, { strict_utf8 = true })
  end
  return printed(r, table.concat(lines, "\n"))
end

return AgentShow
