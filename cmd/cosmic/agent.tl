--- `cosmic agent` is a small coding agent modeled after pi. It talks to Claude through the Messages API with one
--- tool, run, which checks and runs snippets in the cosmic environment. Snippets run in a sandbox; they read, write
--- and edit files, run programs allowed by --commands, and query kept state. The agent starts `cosmic agent worker`
--- ([`cmd.cosmic.agent_worker`]) to run snippets. [`cosmic.agent`] runs the loop.
---
--- This module reads the command line and starts the subcommand. Its parts are the terminal
--- ([`cmd.cosmic.agent_terminal`]), the options and places of a run ([`cmd.cosmic.agent_run`]), the session
--- ([`cmd.cosmic.agent_session`]), the subcommands that run turns ([`cmd.cosmic.agent_talk`]), print
--- ([`cmd.cosmic.agent_show`]) or choose the model ([`cmd.cosmic.agent_choose`]), the session's own sandbox
--- ([`cmd.cosmic.agent_hold`]), and the mark of its processes on macOS ([`cmd.cosmic.agent_mark`]).
---
--- `cosmic agent ask [prompt...]` runs one prompt to completion, using the given words or all of standard input.
--- `chat` reads one prompt per line in a single conversation until `/exit` or end of standard input. `resume`
--- finishes an unfinished turn.
---
--- ask and chat start a new session by default. `--continue` resumes the newest session in the working
--- directory, `--session` resumes a chosen session, and `--fork` starts from a copy of a session. `sessions` lists
--- the newest sessions in the working directory. `prompt` prints what the model receives before a prompt: the system
--- prompt, the working directory and MCP servers (after the cache mark), and the run tool's description. `policy`
--- shows the sandbox the tools run under, and `policy clear-home` empties the commands' kept home.
---
--- A snippet in the run tool can call MCP servers through the agent ([`cosmic.agent.host`]). Servers come from the
--- config named by `--mcp`, or from `~/.config/cosmic/mcp.json` (`$XDG_CONFIG_HOME/cosmic/mcp.json`) if present
--- ([`cosmic.agent.mcp`] defines its format). Each server runs sandboxed unless its config disables sandboxing,
--- starts on its first call, and stops when the session ends. Tools cannot reach that config directory, so no tool
--- can choose what a later session starts.
---
--- On Linux, ask, chat and resume run the session itself in a sandbox. The agent restarts itself inside a session
--- sandbox (`cosmic docs cosmic.agent.policy`'s Policy.session). It is granted what its tools and MCP servers are
--- granted, its sessions and cache, the instructions files, configs, credentials and attached files it reads, and the
--- hosts of the model APIs it uses, of GitHub when a GitHub credential is set, and of MCP servers reached at a URL. A
--- terminal reaches the session through a dedicated pty (as `cosmic sandbox` relays one), signals are forwarded, and
--- file-backed standard streams are copied through. With --sandbox off, the session and its tools run unsandboxed with
--- your user's rights. The session itself, but not its tools, also runs unsandboxed, with a notice on standard error,
--- if an MCP server is configured unsandboxed or reached over a socket. A host without user namespaces refuses the
--- session.
---
--- The turn's answer goes to standard output. Tool calls and intermediate model output go to standard error.
--- `ask --json` prints events instead, one JSON object per line, each emitted after its state is saved (except
--- deltas):
---
---     {"type":"session","id":"k3x9a7bq"}      the session
---     {"type":"message","message":{...},"at":"...","model":"..."}
---                                          a message joined the
---                                          conversation, as the API
---                                          takes it: a prompt, a reply,
---                                          or tool results; when it came,
---                                          and the model of a reply
---     {"type":"clear","at":"..."}          the agent began anew: it
---                                          reads nothing from before
---                                          (only `show --json` says it)
---     {"type":"delta","text":"...","index":0}   a piece of the model's
---                                          words as they arrive, before
---                                          the message that holds them;
---                                          index is its content block.
---                                          A failed stream ends the turn
---                                          after its pieces: drop them
---     {"type":"tool","name":"run","input":{...}}   a tool call starts
---     {"type":"result","name":"run","is_error":false}   it ended
---     {"type":"request","request":{...}}   a request ended: its model,
---                                          status, ms, tokens and cost;
---                                          "summary":true summed up the
---                                          conversation: not a turn
---     {"type":"end","ok":true}             the turn ended; when ok is
---                                          false, "error" says why
---
--- Like `cosmic json`, it prints no summary: standard output holds only the model's output or events. Exit codes: 0
--- on success, 1 when an ask or resume turn is stopped or exhausts its budget, 2 on invalid arguments, and 5 when a
--- turn fails, a session cannot start (no credential or no such session), or output is lost. chat continues past a
--- failed turn and reports the reason on standard error. Errors go to standard error as
--- `cosmic: agent: ...`. Its `spec` (cmd/cosmic/verb_spec.tl) is `bare`.

local Agent = require("cosmic.agent")
local type AgentServe = require("cmd.cosmic.agent_serve")
local AgentGithub = require("cosmic.agent.github")
local Auth = require("cosmic.agent.auth")
local Factotum = require("cosmic.factotum.srv")
local Keys = require("cosmic.agent.keys")
local Verb = require("cmd.cosmic.help.agent")
local Choice = require("cosmic.agent.choice")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Git = require("cosmic.git")
local Json = require("cosmic.json")
local String = require("cosmic.string")
local Poll = require("cosmic.poll")
local Policy = require("cosmic.agent.policy")
local Sandbox = require("cosmic.sandbox")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")
local AgentTerminal = require("cmd.cosmic.agent_terminal")
local AgentRun = require("cmd.cosmic.agent_run")
local AgentSession = require("cmd.cosmic.agent_session")
local AgentTalk = require("cmd.cosmic.agent_talk")
local AgentShow = require("cmd.cosmic.agent_show")
local AgentHold = require("cmd.cosmic.agent_hold")
local AgentMark = require("cmd.cosmic.agent_mark")
local AgentChoose = require("cmd.cosmic.agent_choose")
local type Hold = AgentTerminal.Hold
local type Io = AgentTerminal.Io
local type Again = AgentRun.Again
local type Run = AgentRun.Run
local type Stop = AgentSession.Stop

--- The `cosmic agent` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec

  --- Signal hold for one turn.
  type Hold = Hold

  --- Where `run` reads and writes; replaced in tests.
  type Io = Io
end

--- Runs `cosmic agent worker`, the process that executes `run` tool snippets ([`cmd.cosmic.agent_worker`]). Required
--- only here because it loads the checker.
local function worker(r: Run, got: Flags.Parsed): integer
  local modules, why = AgentRun.modules_of(got)
  if modules == nil and why ~= "" then
    r.complain("worker: " .. why)
    return bare.refused
  end
  return require("cmd.cosmic.agent_worker").main(modules)
end

--- The subcommands that run a session, which run held ([`AgentHold.held`]).
local SESSIONS <const>: {string: boolean} = { ask = true, chat = true, resume = true }

--- `cosmic agent outgoing`: reads the repository in the working directory for a push the agent makes, inside the
--- commands' sandbox ([`Tools.reads`]). Reads the request as JSON on standard input, and writes a JSON line followed
--- by the pack if one is requested.
local function outgoing(r: Run, _: Flags.Parsed): integer
  local function failed(why: Failure): integer
    r.complain(tostring(why))
    return bare.undone
  end
  local parts: mut {string} = {}
  while true do
    local part, read_why = Fs.stdin:read(64 * 1024)
    if part == nil then return failed(read_why) end
    if part == false then break end
    parts[#parts + 1] = part
  end
  local asked, json_why = Json.decode_object(table.concat(parts))
  if asked == nil then return failed(json_why) end
  local haves: mut {string} = {}
  local listed, _ = Json.to_array(asked["haves"])
  for _, oid in ipairs(listed or {}) do
    if oid is string then haves[#haves + 1] = oid end
  end
  local repo, open_why = Git.open(AgentRun.cwd(r), { plain = true })
  if repo == nil then return failed(open_why) end
  local found, why = AgentGithub.read(repo, { head = Json.string_of(asked["head"]), old = Json.string_of(asked["old"]),
    haves = haves, tells = asked["tells"] == true, packs = asked["packs"] == true })
  if found == nil then return failed(why) end
  local answer, encode_why = Json.encode({ head = found.head, default = found.default or Json.null, given = found.given or Json.null,
    unread = found.unread or Json.null })
  if answer == nil then return failed(encode_why) end
  return bare.written(r.complain, r.io.out(answer .. "\n" .. (found.pack or "")))
end

--- Locks the session `id` for a conversation that is served, and returns what unlocks it.
local function hold_conversation(r: Run, id: string): (function()) | (nil, Failure)
  local fd, unheld = AgentSession.hold_session(r, id)
  if fd == nil then
    if unheld ~= "" then return nil, Failure.new(unheld) end
    return nil, Failure.new("session " .. id .. " is in use by another run")
  end
  return function() local _, _ = sys.close(fd) end
end

--- Returns what `cosmic serve agent` serves, with the sandbox that `got` names for the tools of each conversation.
local function conversations(r: Run, got: Flags.Parsed): (AgentServe.Conversations) | (nil, Stop)
  local here = AgentRun.cwd(r)
  local config, unfit = AgentRun.config_of(r, got, here)
  if config == nil then return nil, { why = unfit, code = bare.refused } end
  local db, why = AgentRun.store(r)
  if db == nil then return nil, { why = tostring(why), code = bare.undone } end
  return {
    db = db, cwd = here,
    api = function(_: string, name: string, named: string): (Agent.Options) | (nil, Failure)
      local dir, unknown = Fs.absolute(named)
      if dir == nil then return nil, unknown end
      local on, unsigned = Choice.backend(r.io.env, { provider = Choice.provider(name), model = name })
      if on == nil then return nil, unsigned end
      -- The grants are those of the command line, wherever the conversation works.
      local there: Policy.Config = { ...config, kept_out = AgentRun.kept_out(r, dir), person = AgentRun.committer(dir) }
      local planted = AgentRun.planted_file(r, got, dir, there)
      if planted ~= "" then return nil, Failure.new(planted) end
      local held_to, unmade = AgentRun.tools_policy(dir, there)
      if held_to == nil then return nil, unmade end
      return { provider = on.provider, model = on.model, sign = on.sign, base_url = on.base_url, cwd = dir,
        sandbox = if held_to == false then nil else { held_to } end, commands = got.set["--commands"] == true, build = AgentRun.build() }
    end,
    hold = function(id: string): (function()) | (nil, Failure) return hold_conversation(r, id) end,
  }
end

--- Serves the conversations of `cosmic agent` as files ([`cmd.cosmic.agent_serve`]), for `cosmic serve agent`.
local function serve(r: Run, got: Flags.Parsed): integer
  local given, stop = conversations(r, got)
  if given == nil then
    r.complain(stop.why)
    return stop.code
  end
  local served, why = require("cmd.cosmic.serve_offer").run("agent", { hostname = got.values["--hostname"], port = got.integers["--port"] }, function(): (true) | (nil, Failure)
    return require("cmd.cosmic.agent_serve").conversations(given)
  end, r.complain)
  local _, _ = given.db:close()
  if served == nil then
    r.complain(why.message)
    return bare.undone
  end
  return bare.ok
end

local SUBCOMMANDS <const>: {string: function(Run, Flags.Parsed): integer} = {
  ask = AgentTalk.ask, chat = AgentTalk.chat, resume = AgentTalk.resume, serve = serve, sessions = AgentShow.sessions, show = AgentShow.show, prompt = AgentShow.prompt, policy = AgentShow.policy,
  worker = worker, outgoing = outgoing, model = AgentChoose.model,
}

--- Returns `io` with `env` supplying the keys that `cosmic keys` keeps for any provider without a credential in
--- `io.env`. They are not added to the process environment, so child processes do not inherit them, even under
--- `--sandbox off`.
local function with_kept(io: Io, complain: function(line: string)): Io
  if io.env("COSMIC_AGENT_HELD") == "1" then
    -- A run that is already held received the keys through [`Auth.take`].
    local handed: mut {string: string} = {}
    for provider in (io.env(AgentRun.KEPT) or ""):gmatch("%a+") do
      local name = Keys.VARIABLES[provider] or ""
      local value = Env.get(name)
      if value ~= nil then
        handed[name] = value
        assert(Env.set(name, nil))
      end
    end
    return { ...io, env = function(name: string): string? return handed[name] or io.env(name) end }
  end
  local path = Factotum.path(io.env)
  if path == nil then return io end
  local unset, why = Keys.unset(path, io.env)
  if unset == nil then
    complain("the kept keys: " .. tostring(why))
    return io
  end
  local names: mut {string} = {}
  for _, provider in ipairs(Keys.PROVIDERS) do
    if unset[Keys.VARIABLES[provider] or ""] ~= nil then names[#names + 1] = provider end
  end
  if unset["GITHUB_TOKEN"] == nil then
    return { ...io, env = function(name: string): string?
      if name == AgentRun.KEPT then return table.concat(names, " ") end
      return unset[name] or io.env(name)
    end }
  end
  names[#names + 1] = Keys.GITHUB
  -- Fetched from GitHub only when a run needs it, because the token may have expired.
  local asked = false
  local token: string? = nil
  local function github(): string?
    if asked then return token end
    asked = true
    local got, refused = Keys.github(path)
    if got == nil or got == false then
      complain((if got == nil then tostring(refused) else "the sign-in to GitHub has ended" end) .. "; this run goes on without GitHub (cosmic keys delete github, then cosmic keys add github signs in again)")
    end
    token = if got == nil or got == false then nil else got end
    return token
  end
  return { ...io, env = function(name: string): string?
    if name == AgentRun.KEPT then return table.concat(names, " ") end
    if name == "GITHUB_TOKEN" then return github() end
    return unset[name] or io.env(name)
  end }
end

--- Returns `io` with `env` returning the model saved by `cosmic agent model` for [`AgentRun.CHOSEN`], or nil if none is saved.
local function with_chosen(io: Io, complain: function(line: string)): Io
  local choice: string? = nil
  if io.env("COSMIC_AGENT_HELD") == "1" then
    -- The starter read it, and its file is out of reach here.
    choice = io.env(AgentRun.CHOSEN)
  else
    local path = Choice.path(io.env)
    if path == nil then return io end
    local read, why = Choice.read(path)
    if read == nil then
      complain("the chosen model: " .. tostring(why) .. "; run cosmic agent model --clear to clear it")
    elseif read is string then
      choice = read
    end
  end
  if choice == "" then choice = nil end
  return { ...io, env = function(name: string): string?
    if name == AgentRun.CHOSEN then return choice end
    return io.env(name)
  end }
end

--- Runs the subcommand parsed by Flags.dispatch (`read`), as described by [`verb.run`].
local function run_read(read: verb_spec.Read, io?: Io, from?: Again, nexts?: mut {Again}): integer
  local given = io or AgentTerminal.standard
  -- `cosmic serve agent` comes here too ([`verb.serve`]).
  local serves = read.path[1] == "serve"
  local complain = bare.complainer(if serves then "serve: agent" else "agent" end, given.err)
  -- Before anything starts, the process takes any secrets passed by another agent and clears its own secrets from the
  -- environment memory readable by other processes (D077: on macOS, any unsandboxed process of the same user can read
  -- it via KERN_PROCARGS2).
  if io == nil then
    local taken, take_why = Auth.take()
    if taken == nil then
      complain("the credentials: " .. tostring(take_why))
      return bare.undone
    end
  end
  local sub = assert(read.path[1], "Flags.dispatch refuses a line that names no subcommand")
  if io == nil then Auth.hide_secrets() end
  local to = if SESSIONS[sub] == true or sub == "prompt" or sub == "policy" or sub == "model" or serves then with_kept(given, complain) else given end
  if SESSIONS[sub] == true or (sub == "model" and read.line.set["--clear"] ~= true) then
    to = with_chosen(to, complain)
  end
  local parsed, argv = read.line, read.argv
  -- An unset shell variable gives these an empty value, which names nothing or, for --grant, the working directory.
  for _, option in ipairs({ "--audio", "--connect", "--grant", "--image", "--mcp", "--run-text" }) do
    for _, value in ipairs(parsed.all[option] or {}) do
      if value == "" then
        complain((if serves then "" else sub .. ": " end) .. option .. ": an empty value; " ..
            (if serves then Flags.usage(require("cmd.cosmic.help.serve"), "cosmic serve", { "agent" }) else Flags.usage(Verb, "cosmic agent", { sub }) end))
        return bare.refused
      end
    end
  end
  local environment: mut {string: string} = {}
  for _, name in ipairs({ "HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME" }) do
    local value = to.env(name)
    if value ~= nil then environment[name] = value end
  end
  local r: Run = { io = to, complain = complain, environment = environment, chats = sub == "chat", from = from,
    opens = sub == "ask" or sub == "resume" or (sub == "chat" and to.tty()) }
  local going = if to.env("COSMIC_AGENT_HELD") == "1" then to.env(AgentRun.GOES_ON) else nil end
  if going ~= nil and going ~= "" then
    r.again_id = going:match("^%S+")
    r.auto = going:find(" on", 1, true) ~= nil
  end
  -- Check before reading anything, whether or not this run is sandboxed: an earlier run's commands may have left a
  -- link. A session that is already held was checked at startup and may not be able to tell who owns a link.
  local judged = (SESSIONS[sub] == true or sub == "prompt") and to.env("COSMIC_AGENT_HELD") ~= "1"
  local planted = ""
  if judged then
    local config, _ = AgentRun.config_of(r, parsed, AgentRun.cwd(r))
    planted = AgentRun.planted_file(r, parsed, AgentRun.cwd(r), config)
  end
  if planted ~= "" then
    complain(sub .. ": " .. planted)
    return bare.refused
  end
  -- A session that is already held was told at startup, and `policy` lists them.
  local runs_tools = SESSIONS[sub] == true or serves
  if runs_tools and to.env("COSMIC_AGENT_HELD") ~= "1" and from == nil then
    for _, line in ipairs(AgentRun.left_out(r, parsed)) do
      complain(line)
    end
  end
  if runs_tools and to.env("COSMIC_AGENT_HELD") ~= "1" and
      not AgentMark.mark_run(r, parsed.values["--sandbox"] or "write") then
    return bare.undone
  end
  -- End any marked processes even if the run raises.
  local ran, code = pcall(function(): integer
    if SESSIONS[sub] == true and io == nil then
      local held_code = AgentHold.held(r, parsed, argv)
      if held_code ~= nil then return held_code end
    end
    local go = assert(SUBCOMMANDS[sub])
    if SESSIONS[sub] ~= true then return go(r, parsed) end
    -- One run for the whole session: its tasks serve the relay for the commands until their worker ends, and the proxy for Claude Code until that ends.
    local ended: integer = bare.undone
    Poll.run(function() ended = go(r, parsed) end)
    return ended
  end)
  local mark, mark_file = r.mark, r.mark_file
  if mark ~= nil and mark_file ~= nil then
    local ended, end_why = Sandbox.end_marked(mark)
    if ended == nil then
      complain("could not end all processes left by the run: " .. tostring(end_why) .. "; the next run ends them first")
    else
      if ended > 0 then
        complain("ended " .. String.counted(ended, "process", "processes") .. " the run left running")
      end
      local _, _ = Fs.remove(mark_file)
    end
    local lock = r.mark_lock
    if lock ~= nil then local _, _ = sys.close(lock) end
  end
  local again = r.again
  if again ~= nil and nexts ~= nil then nexts[1] = again end
  if ran and code is integer then return code end
  error(code, 0)
end

--- Runs [`run_read`], repeating while the session restarts with another granted path.
local function run_all(read: verb_spec.Read, io?: Io): integer
  local nexts: mut {Again} = {}
  local code = run_read(read, io, nil, nexts)
  while true do
    local from = table.remove(nexts, 1)
    if from == nil then return code end
    code = verb_spec.run("agent", Verb, from.argv, function(next_read: verb_spec.Read): integer
      return run_read(next_read, io, from, nexts)
    end, function(_: string) end, (io or AgentTerminal.standard).err)
    if #from.granted > 0 and not from.started and (code == bare.undone or code == bare.refused) then
      local without = table.concat(from.granted, ", ");
      (io or AgentTerminal.standard).err("cosmic: agent: the session did not start with " .. without .. ": continuing without")
      local kept: mut {string} = {}
      for _, grant in ipairs(from.openings.opened) do
        local new = false
        for _, each in ipairs(from.granted) do
          if each == grant then new = true end
        end
        if not new then kept[#kept + 1] = grant end
      end
      from.openings.opened = kept
      for _, grant in ipairs(from.granted) do
        from.openings.refused[grant] = "the sandbox failed to start with this grant or another opened with it."
      end
      nexts[1] = { ...from, argv = AgentHold.opened_line(from.openings, (io or AgentTerminal.standard).err), granted = {}, started = false }
    end
  end
end

--- Runs `cosmic agent <subcommand> ...` and returns the exit code: 0 on success, 1 if a turn was stopped or spent its
--- budget, 2 if the command line is refused, or 5 if a request failed, a session could not start, or output was lost.
--- `argv` is the command line with `agent` at index 1. `io` provides I/O, defaulting to the process's own when nil.
function verb.run(argv: {string}, io?: Io): integer
  local to = io or AgentTerminal.standard
  return verb_spec.run("agent", Verb, argv, function(read: verb_spec.Read): integer
    return run_all(read, io)
  end, function(text: string) local _, _ = to.out(text) end, to.err)
end

--- Runs `cosmic serve agent`, which `read` has read, and returns the exit code.
function verb.serve(read: verb_spec.Read): integer
  return run_read({ ...read, path = { "serve" } })
end

--- The `agent` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no
--- tree, so it is never stale-checked.
verb.spec = {
  name = "agent",
  guide = "more quick tools",
  tests = { "cmd.cosmic.agent_test", "cmd.cosmic.agent_ask_test", "cmd.cosmic.agent_grant_test", "cmd.cosmic.agent_held_test", "cmd.cosmic.agent_mark_test" },
  parsed = function(read: verb_spec.Read): integer return run_all(read) end,
  bare = true,
  exits = "`agent` prints the model's words or events and nothing after. It exits 0 on success. It exits 1 if a turn is stopped or spends its budget, or if there is no session to show. It exits 2 if it refuses the command line. It exits 5 if a request fails, a file or the sessions database cannot be read, a session cannot start, or output cannot be written.",
  passthrough = "its output is the model's words, so its exit status is the verdict (cmd/cosmic/agent_test.tl)",
}

return verb
