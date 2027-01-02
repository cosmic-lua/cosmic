--- Opens a session of `cosmic agent` for `ask`, `chat` and `resume`: its budget, its model, its lock, and who answers
--- when a command wants a host ([`AgentSession.with_session`]).

local Agent = require("cosmic.agent")
local Map = require("cosmic.map")
local AgentGithub = require("cosmic.agent.github")
local Ask = require("cmd.cosmic.agent_ask")
local Auto = require("cmd.cosmic.agent_auto")
local AgentMcp = require("cosmic.agent.mcp")
local Models = require("cosmic.agent.models")
local Attachment = require("cosmic.agent.attachment")
local Judge = require("cosmic.agent.judge")
local Child = require("cosmic.child")
local Choice = require("cosmic.agent.choice")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Worker = require("cosmic.agent.worker")
local Json = require("cosmic.json")
local String = require("cosmic.string")
local Prompt = require("cosmic.agent.prompt")
local Sessions = require("cosmic.agent.sessions")
local Sqlite = require("cosmic.sqlite")
local TerminalText = require("cosmic.terminal_text")
local Tools = require("cosmic.agent.tools")
local bare = require("internal.build.bare")
local AgentRun = require("cmd.cosmic.agent_run")
local type Run = AgentRun.Run

--- A session and its lock descriptor ([`hold_session`]), or nil if no lock was held.
local type Opened = {session: Agent.Session, lock: integer?}

--- Why a session does not start and its exit status: 2 for a refused command line, or 5 for a failure outside the
--- command line (no credential, a session in use).
local record Stop
  why: string
  code: integer
end

--- An act of a snippet that a judge is asked about.
local record Meant
  --- What it does, and with what ([`Judge.Act`]).
  does: string
  given?: string
  --- What a push would send.
  sends?: AgentGithub.Carried
  --- Why a judge cannot know what it does.
  unread?: string
  --- Why it would fail, so that nobody is asked.
  refused?: string
end

local record AgentSession
  type Stop = Stop
end

-- Seconds per time unit for --budget.
local SECONDS_OF <const>: {string: number} = { [""] = 1, s = 1, m = 60, h = 3600 }

--- Parses a `--budget` value from `text`: comma-separated limits of the form tokens=N, cost=USD, turns=N or time=N
--- (seconds, or with s, m or h), such as `cost=0.50,time=10m`. Returns nil and an error if `text` names no limit,
--- repeats a limit, or gives a value that is not a positive number.
local function budget_of(text: string): Agent.Budget?, string
  local most_tokens, turns: integer?, integer? = nil, nil
  local cost, seconds: number?, number? = nil, nil
  local named: mut {string: boolean} = {}
  local usage = "--budget takes limits joined by commas: tokens=N, cost=USD, turns=N, time=N[s|m|h]"
  for part in text:gmatch("[^,]+") do
    local key, value = part:match("^%s*(%a+)=(.-)%s*$")
    if key == nil or value == nil then return nil, usage .. "; not one: " .. part end
    if named[key] == true then return nil, "--budget names " .. key .. " twice" end
    named[key] = true
    if key == "tokens" or key == "turns" then
      local n = if value:match("^[1-9]%d*$") then math.tointeger(tonumber(value)) else nil end
      if n == nil then
        return nil, "--budget " .. key .. " takes a positive whole number: " .. value
      end
      if key == "tokens" then most_tokens = n else turns = n end
    elseif key == "cost" then
      local n = if value:match("^%d*%.?%d+$") then tonumber(value) else nil end
      if n == nil or n <= 0 then
        return nil, "--budget cost takes a positive number of USD: " .. value
      end
      cost = n
    elseif key == "time" then
      local amount, unit = value:match("^(%d*%.?%d+)([smh]?)$")
      local n = if amount ~= nil then tonumber(amount) else nil end
      local per = if unit ~= nil then SECONDS_OF[unit] else nil end
      if n == nil or per == nil or n <= 0 then
        return nil, "--budget time takes a positive number of seconds, or a number with s, m or h: " .. value
      end
      seconds = n * per
    else
      return nil, usage .. "; not a limit: " .. key
    end
  end
  if next(named) == nil then return nil, usage end
  return { tokens = most_tokens, cost = cost, turns = turns, seconds = seconds }, ""
end

--- Locks session `id` for this run so no other run appends to it at the same time. Returns the lock descriptor, nil
--- and "" if another run holds the lock, or nil and an error. The lock ends when the descriptor closes or the run
--- ends.
function AgentSession.hold_session(r: Run, id: string): integer?, string
  local dir, why = Fs.data_dir("cosmic", { environment = r.environment })
  if dir == nil then return nil, "no data directory: " .. tostring(why) end
  local path = dir .. "/agent/held-" .. id .. ".lock"
  local fd, open_why = sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x180)
  if fd == nil then return nil, path .. ": " .. tostring(open_why) end
  local locked, lock_why, errno = sys.flock(fd, "exclusive", 0)
  if locked then return fd, "" end
  local _, _ = sys.close(fd)
  -- A wait of 0 ms on a held lock ends in ETIMEDOUT.
  if sys.errno_name(errno) == "ETIMEDOUT" then return nil, "" end
  return nil, path .. ": " .. tostring(lock_why)
end

--- Returns the providers that have a credential or a Unix socket with their name, in selection order: those set in the
--- environment first, then those whose key `cosmic keys` keeps (cmd/cosmic/agent.tl's `with_kept`).
function AgentSession.signed_in(r: Run): {string}
  local kept = " " .. (r.io.env(AgentRun.KEPT) or "") .. " "
  local out: mut {string} = {}
  local later: mut {string} = {}
  for _, name in ipairs(Choice.signed(r.io.env)) do
    local into = if kept:find(" " .. name .. " ", 1, true) ~= nil then later else out end
    into[#into + 1] = name
  end
  return table.move(later, 1, #later, #out + 1, out)
end

--- Returns `got` adjusted to continue a session with `model`, ignoring what the command line named and setting the
--- provider implied by `model` when known. When openai is named with another API root, a model may have any name, so
--- the provider stays unchanged.
function AgentSession.with_model(r: Run, got: Flags.Parsed, model: string): Flags.Parsed
  local values = Map.copy(got.values)
  local of = Choice.provider(model)
  values["--model"] = nil
  local elsewhere = (got.values["--provider"] or r.io.env("COSMIC_AGENT_PROVIDER")) == "openai" and
    (r.io.env("OPENAI_BASE_URL") or "") ~= ""
  if of ~= nil and not elsewhere then values["--provider"] = of end
  return { ...got, values = values }
end

--- Returns `got` with --model set to `name` and the provider set to the one `name` implies, when known.
function AgentSession.naming_model(r: Run, got: Flags.Parsed, name: string): Flags.Parsed
  local values = Map.copy(AgentSession.with_model(r, got, name).values)
  values["--model"] = name
  return { ...got, values = values }
end

--- Returns the backend that `got` names, or nil and a reason ([`Choice.backend`]). `kept` is the last model of the
--- session that goes on, for when --model is left out. A fresh session takes the model chosen with `cosmic agent model`
--- then, unless a named provider does not have it.
function AgentSession.backend(r: Run, got: Flags.Parsed, kept?: string): (Choice.Backend) | (nil, Stop)
  local provider, asked = got.values["--provider"], got.values["--model"]
  local choice = if asked == nil and kept == nil then r.io.env(AgentRun.CHOSEN) else nil end
  local chose = if choice ~= nil and Choice.fits(choice, r.io.env, provider) then choice else nil end
  local signed = AgentSession.signed_in(r)
  local on, why, unsigned = Choice.backend(r.io.env, { provider = provider, model = asked or chose, kept = kept, otherwise = signed[1] })
  if on ~= nil then return on end
  -- With nothing named, the key of any provider would do.
  local free = (asked or chose or kept) == nil and (provider or r.io.env("COSMIC_AGENT_PROVIDER") or "") == ""
  return nil, { why = tostring(why) .. (if unsigned and free then "; or OPENAI_API_KEY, GEMINI_API_KEY or OPENROUTER_API_KEY" else "" end) ..
      (if unsigned then "; or keep a key with cosmic keys add" else "" end) ..
      (if chose ~= nil then "; you chose " .. chose .. ", and cosmic agent model NAME chooses another" else "" end),
    code = if unsigned then bare.undone else bare.refused end }
end

--- Returns the tools offered to the model: the stock tools, with the run tool's text taken from the file named by
--- `--run-text` if `got` gives one. Returns nil and an error if the file cannot be read or is empty.
function AgentSession.tools_of(got: Flags.Parsed): {Tools.Tool}?, string
  local path = got.values["--run-text"]
  if path == nil then return Tools.all(), "" end
  local text, why = Fs.read(path)
  if text == nil then return nil, "--run-text " .. path .. ": " .. tostring(why) end
  if text:match("^%s*$") then return nil, "--run-text " .. path .. ": file is empty" end
  return Tools.with_run_text(text), ""
end

--- Shows the user the judge's decision and returns the text as shown.
local function told(r: Run, note: Auto.Note): string
  local said = TerminalText.escape(note.does .. ": " .. note.why, { strict_utf8 = true })
  r.io.err("cosmic: agent: auto mode " .. (if note.allowed then "let it " else "refused to " end) .. said)
  return said
end

--- Returns the judge options for a session on `on`.
function AgentSession.judge_on(r: Run, on: Choice.Backend): Judge.Options
  local small = Models.SMALL[on.provider.name]!
  -- A provider with a process of its own waits there for the call that is judged, so the judge gets another one.
  local own = if on.provider.close ~= nil then Choice.backend(r.io.env, { provider = on.provider.name, model = small }) else nil end
  return { provider = (own or on).provider, model = Models.id(small), sign = on.sign, base_url = on.base_url }
end

--- Returns the conversation of `s` (a session of this process on `on`) for its judge.
local function talk_in(r: Run, s: Agent.Session, on: Choice.Backend): Auto.Talk
  return { messages = s.messages, judge = { ...AgentSession.judge_on(r, on), send = r.io.send }, keep = function(request: Sessions.Request)
    local db, id = s.db, s.id
    if db == nil or id == nil then return end
    -- Recording a request's cost is best-effort and does not fail the action.
    local _, _ = Sessions.request(db, id, { ...request, build = s.build })
  end }
end

--- Returns the callback a session's worker uses to ask about a target not covered by a grant
--- (`ask_connect` of [`Child.Options`]), or nil if nothing is asked. A held session asks its starter; otherwise the
--- judge or the user is asked. `on` is the backend for the session's conversation.
local function ask_connect_of(r: Run, got: Flags.Parsed, on: Choice.Backend): (function(host: string, port: integer): Child.Approval?)?
  if not AgentRun.answers(r, got) then return nil end
  if r.io.env("COSMIC_AGENT_HELD") == "1" then
    return function(host: string, port: integer): Child.Approval?
      local said = Ask.through(host, port)
      -- The judge's approval lasts only for the current calls, so ask about each connection.
      return if said ~= nil and AgentRun.auto_on(r, got) then "once" else said end
    end
  end
  local asker: Ask.Asker? = if AgentRun.asks(r, got) then Ask.new(r.io.err) else nil end
  r.asker = asker
  local notes: mut {Auto.Note} = {}
  r.notes = function(): {Auto.Note}
    local out = notes
    notes = {}
    return out
  end
  local judged = Auto.new(function(): (Auto.Talk) | (nil, Failure)
    local s = r.judged
    if s == nil then return nil, Failure.new("the session has not begun") end
    return talk_in(r, s, on)
  end, function(note: Auto.Note) notes[#notes + 1] = note end, asker)
  return function(host: string, port: integer): Child.Approval?
    if AgentRun.auto_on(r, got) then return judged:decide(host, port) end
    return if asker ~= nil then asker:decide(host, port) else nil end
  end
end

--- Describes what a snippet's call would change outside its sandbox for the judge, or returns nil if the call changes
--- nothing outside.
local function act_of(s: Agent.Session, call: Agent.Call): Meant?
  local input = call.input
  local function named(field: string): string
    local name = Json.string_of(input[field]) or ""
    return Json.quote(String.cut(name, 200)) .. (if #name > 200 then " (cut)" else "" end)
  end
  if call.name == "git.push" or call.name == "github.pr" then
    local forge = s.github
    local asked = if forge ~= nil then forge.origin else nil end
    local where = "the origin on GitHub"
    if asked ~= nil then
      local origin, _ = asked()
      if origin ~= nil then where = where .. ", " .. AgentGithub.key(origin) end
    end
    if call.name == "git.push" then
      local does = "push HEAD to the branch " .. named("branch") .. " of " .. where
      -- Let the push itself refuse with a better error.
      if forge == nil then return nil end
      local found, why = AgentGithub.carried(forge, Agent.reads(s, forge.timeout_ns), Json.string_of(input["branch"]) or "")
      if found == nil then return { does = does, refused = tostring(why) } end
      return { does = does, given = found.given, unread = found.unread, sends = found }
    end
    return { does = "open a pull request on " .. where, given = Json.encode(input) }
  end
  if call.name ~= "mcp.call" then return nil end
  local server, tool = Json.string_of(input["server"]) or "", Json.string_of(input["tool"]) or ""
  local set = s.mcp
  if set ~= nil and AgentMcp.only_reads(set, server, tool) then return nil end
  local arguments = input["arguments"]
  return { does = "call the tool " .. named("tool") .. " of the MCP server " .. named("server"),
    given = Json.encode(if arguments == nil then Json.null else arguments end) }
end

--- Calls `ask`, which waits for the user. The wait is added to the running snippet's deadline, up to the limit in
--- [`Worker.asked`].
local function person_waited(s: Agent.Session, ask: function())
  local worker = s.worker
  if worker ~= nil then Worker.asked(worker, ask) else ask() end
end

--- Maximum bytes of an act's input shown in a question.
local MOST_SHOWN <const> = 1500

--- Formats a question asking the user whether the agent may do `does` with `given`, cut to MOST_SHOWN bytes.
local function act_shown(does: string, given: string): string
  local shown = String.cut(given, MOST_SHOWN)
  return "the agent wants to " .. TerminalText.escape(does, { strict_utf8 = true }) .. (if given == "" then "" else " with " ..
      TerminalText.escape(shown, { strict_utf8 = true }) .. (if #shown < #given then " (and " .. String.counted(#given - #shown, "byte") ..
          " more)" else "" end) end)
end

--- Configures `s` so that, in auto mode, the judge decides whether each snippet call that changes something outside
--- the sandbox is allowed.
local function judge_calls(r: Run, got: Flags.Parsed, s: Agent.Session, on: Choice.Backend, own: Auto.Own)
  local judged = Auto.new(function(): (Auto.Talk) | (nil, Failure)
    return talk_in(r, s, on)
  end, function(note: Auto.Note) told(r, note) end, nil, own)
  s.before = function(call: Agent.Call): string?
    if call.caller ~= "code" then return nil end
    local forge = s.github
    if not AgentRun.auto_on(r, got) then
      if forge ~= nil then forge.judged = nil end
      return nil
    end
    -- A push is allowed only if it was judged, and only as judged.
    if call.name == "git.push" and forge ~= nil then forge.judged = {} end
    local act = act_of(s, call)
    if act == nil then return nil end
    local refused = act.refused or judged:refusal(act.does, act.given, act.unread)
    local sends = act.sends
    if refused == nil and sends ~= nil and forge ~= nil then
      forge.judged = { [Json.string_of(call.input["branch"]) or ""] = sends }
    end
    return refused
  end
end

--- Maximum judge decisions shown after one tool call.
local MOST_NOTES <const> = 10

--- Configures `s` to show the judge's decisions after each tool call and tell the model what was refused.
local function notes_after(r: Run, s: Agent.Session)
  local notes = r.notes
  if notes == nil then return end
  local before = s.after
  s.after = function(call: Agent.Call, result: Tools.Result): Tools.Result?
    local made = if before ~= nil then before(call, result) else nil end
    if call.caller ~= "model" then return made end
    local refused: mut {string} = {}
    local all = notes()
    for at, note in ipairs(all) do
      if at > MOST_NOTES then
        local more = "Auto mode decided on " .. tostring(#all - MOST_NOTES) .. " more hosts."
        r.io.err("cosmic: agent: " .. more)
        refused[#refused + 1] = more
        break
      end
      local said = told(r, note)
      if not note.allowed then refused[#refused + 1] = "Auto mode refused to " .. said end
    end
    if #refused == 0 then return made end
    local last = made or result
    return { ...last, text = last.text .. "\n\n" .. table.concat(refused, "\n") ..
        "\nDo it another way within what the user asked for, or tell them what you need." }
  end
end

--- Opens or creates the session named by `got` in `db`, or returns nil and a reason. Without --session, picks the
--- newest session in the directory when --continue, --fork or `newest` is set; otherwise starts a fresh session.
--- `items` are prompt attachments: audio for a provider that does not support it, or more attachments than the
--- session allows, is refused before creating a session row.
local function session(r: Run, got: Flags.Parsed, db: Sqlite.Handle, newest: boolean,
                       items: {Attachment.Item}): (Opened) | (nil, Stop)
  local budget: Agent.Budget? = nil
  local limits = got.values["--budget"]
  if limits ~= nil then
    local b, budget_why = budget_of(limits)
    if b == nil then return nil, { why = budget_why, code = bare.refused } end
    budget = b
  end
  local forge, forge_why = AgentGithub.from(r.io.env)
  if forge == nil then return nil, { why = tostring(forge_why), code = bare.undone } end
  local github = if forge ~= false then forge else nil end
  local here = AgentRun.cwd(r)
  local fork = got.set["--fork"] == true and r.again_id == nil
  local id = r.again_id
  local given = got.values["--session"]
  if id ~= nil then
    -- On restart, keep the previous session regardless of the command line.
  elseif given ~= nil then
    if not Sessions.is_id(given) then
      return nil, { why = "--session takes a session's id", code = bare.refused }
    end
    id = given
  elseif got.set["--continue"] == true or newest or fork then
    local latest, why = Sessions.latest(db, here)
    if latest == nil then return nil, { why = tostring(why), code = bare.undone } end
    if latest == false then
      return nil, { why = "no session in " .. here .. " to continue", code = bare.undone }
    end
    id = latest
  end
  local lock: integer? = nil
  -- A fork locks the source session while copying it, so it never copies a turn in progress.
  if id ~= nil then
    local fd, hold_why = AgentSession.hold_session(r, id)
    if fd == nil then
      return nil, {
        why = if hold_why ~= "" then hold_why else "session " .. id .. " is in use by another run" end,
        code = bare.undone,
      }
    end
    lock = fd
  end
  local function refused(why: string, code?: integer): (nil, Stop)
    local open_lock = lock
    if open_lock ~= nil then local _, _ = sys.close(open_lock) end
    return nil, { why = why, code = code or bare.refused }
  end
  local held: {Json.Value} = {}
  local kept_model: string? = nil
  local restarts, ended = 0, true
  local forked: string? = nil
  if id ~= nil then
    local loaded, why = Sessions.load(db, id)
    if loaded == nil then return refused(tostring(why), bare.undone) end
    held, restarts, ended = loaded.messages, loaded.restarts, loaded.ended
    -- A session continues with its last model unless another is named.
    kept_model = if loaded.model ~= "" then loaded.model else nil end
    -- A restarted session may have changed its model via `/model` since the command line named one.
    if r.again_id ~= nil then got = AgentSession.with_model(r, got, loaded.model) end
    if fork then forked, id, restarts = id, nil, 0 end
  end
  -- Branches pushed by this session (or its fork source) in an earlier run can be advanced by it, and new pushes are
  -- saved for later runs. Read them before inserting a new session row so a read failure leaves no row.
  local pushed: mut {string: mut {string: string}} = {}
  local pushed_by = forked or id
  if github ~= nil and pushed_by ~= nil then
    local read, read_why = Sessions.pushed(db, pushed_by)
    if read == nil then
      return refused("session " .. pushed_by .. ": pushed branches: " .. tostring(read_why), bare.undone)
    end
    pushed = read
  end
  local chosen, unsigned = AgentSession.backend(r, got, kept_model)
  if chosen == nil then return refused(unsigned.why, unsigned.code) end
  for _, item in ipairs(items) do
    if item.kind == "audio" and not chosen.provider.takes_audio then
      return refused("--audio: the " .. chosen.provider.name .. " provider does not support audio; use --provider gemini, or openrouter " ..
          "with an audio-capable model")
    end
  end
  local room, room_why = Attachment.fits_session(Agent.since_clear(held), items)
  if not room then return refused(tostring(room_why), bare.undone) end
  local model, sign, base = chosen.model, chosen.sign, chosen.base_url
  -- Resolve the policy and MCP servers before creating a session row so a failure leaves no row.
  local policy, policy_why = AgentRun.policy_of(r, got, here)
  if policy == nil then return refused(tostring(policy_why)) end
  local held_to = if policy == false then nil else policy end
  local servers, servers_why = AgentRun.mcp_servers(r, got)
  if servers == nil then return refused(servers_why, bare.undone) end
  if r.mark ~= nil then
    for _, name in ipairs(AgentMcp.unmarked(servers)) do
      r.complain("the MCP server " .. name .. " runs unsandboxed, so a process it leaves behind is not ended with the run")
    end
  end
  local commands = got.set["--commands"] == true
  local modules, modules_why = AgentRun.modules_of(got)
  if modules == nil and modules_why ~= "" then return refused(modules_why) end
  local tools, tools_why = AgentSession.tools_of(got)
  if tools == nil then return refused(tools_why, bare.undone) end
  local now = Clock.now_ns() // Clock.seconds(1)
  if id == nil then
    -- A fork copies the source session; this run continues in the copy and leaves the original unchanged.
    local started: string? = nil
    local why: Failure? = nil
    if forked ~= nil then
      started, why = Sessions.fork(db, forked, here, model, now)
    else
      started, why = Sessions.start(db, here, model, now)
    end
    if started == nil then return refused(tostring(why), bare.undone) end
    id = started
    -- Release the source session's lock now that copying is done.
    if forked ~= nil and lock ~= nil then
      local _, _ = sys.close(lock)
      lock = nil
    end
    local fd, hold_why = AgentSession.hold_session(r, started)
    if fd == nil then
      return refused(if hold_why ~= "" then hold_why else "session " .. started ..
          " is in use by another run" end, bare.undone)
    end
    lock = fd
    if forked ~= nil then
      r.io.err("cosmic: agent: session " .. started .. ", forked from session " .. forked)
    end
  elseif #held > 0 and r.again_id == nil then
    local unfinished = if not ended then ", finishing the unfinished turn first" else "" end
    r.io.err("cosmic: agent: continuing session " .. id .. " (" .. String.counted(#held, "message") ..
        ", " .. model .. unfinished .. ")")
  end
  if #held == 0 and r.again_id == nil and got.values["--model"] == nil and (chosen.provider.name ~= "anthropic" or #AgentSession.signed_in(r) > 1) then
    r.io.err("cosmic: agent: " .. chosen.model .. " answers, by " .. chosen.provider.name .. " (use --model to override, or cosmic agent model to choose one)")
  end
  local forge_of_session: AgentGithub.Forge? = nil
  if github ~= nil then
    local session_id = assert(id)
    forge_of_session = { ...github, pushed = pushed,
      keep = function(repo: string, branch: string, oid: string): (true) | (nil, Failure)
        return Sessions.keep_push(db, session_id, repo, branch, oid)
      end }
  end
  -- A held session's starter reports which instructions files it left out (cmd/cosmic/agent_hold.tl's `session_policy`).
  local skipped = if r.io.env("COSMIC_AGENT_HELD") == "1" then nil else r.complain end
  local s = Agent.new({ model = model, effort = got.values["--effort"], sign = sign, base_url = base,
    provider = chosen.provider, cwd = here, tools = tools,
    send = r.io.send, system = Prompt.build(here, Prompt.contexts(here, skipped),
      { commands = commands, loads = modules, github = if github ~= nil then github.prefix else nil end,
        requests = r.io.env("COSMIC_AGENT_HELD") == "1" and AgentRun.opens(r, got) }),
    sandbox = if held_to == nil then nil else { held_to } end, commands = commands, modules = modules,
    worker = if r.io.worker ~= nil then r.io.worker() else Worker.new(nil, { timeout_ns = Child.FOREVER,
      ask_connect = ask_connect_of(r, got, chosen) }) end,
    mcp = AgentMcp.new(servers, here, held_to, r.mark), github = forge_of_session, build = AgentRun.build(), messages = held, db = db, id = id, restarts = restarts, ended = ended, budget = budget })
  if budget ~= nil and budget.cost ~= nil and not chosen.provider.reports_cost and Agent.cost(model, {}) == nil then
    s:close()
    return refused("--budget cost: pricing is unknown for " .. model .. ", so cost cannot be tracked")
  end
  if AgentRun.answers(r, got) then
    r.judged = s
    if r.io.env("COSMIC_AGENT_HELD") == "1" then
      local starter = Auto.held()
      starter.say(assert(id))
      r.notes = starter.notes
      r.tell_auto, r.starter = starter.auto, starter
      if AgentRun.opens(r, got) then
        s.request, s.pausing = function(path: string, letters: string): string?
          local closed: string? = nil
          person_waited(s, function() closed = starter.request(path, letters) end)
          return closed
        end, starter.opened
      end
    end
    notes_after(r, s)
    local confirm: (function(does: string, with: string, why: string): boolean?)? = nil
    if AgentRun.asks(r, got) and AgentRun.opens(r, got) then
      local starter = r.starter
      local asker = r.asker
      confirm = function(does: string, with: string, why: string): boolean?
        local question, reason = act_shown(does, with), "auto mode is not sure: " .. why
        local said: boolean? = nil
        person_waited(s, function()
          if starter ~= nil then
            said = starter.confirm(question, reason)
          elseif asker ~= nil then
            said = asker:once(question, "Allow it this once?", reason)
          end
        end)
        return said
      end
    end
    local allowed, allowed_why = Sessions.allowed(db, assert(id))
    if allowed == nil then
      s:close()
      return refused(tostring(allowed_why), bare.undone)
    end
    judge_calls(r, got, s, chosen, { done = allowed, keep = function(does: string, with: string): (true) | (nil, Failure)
      return Sessions.keep_allowed(db, assert(id), does, with)
    end, confirm = confirm })
  end
  local settled, settle_why = s:settle()
  if not settled then
    s:close()
    return refused(tostring(settle_why), bare.undone)
  end
  return { session = s, lock = lock }
end

function AgentSession.with_session(r: Run, name: string, got: Flags.Parsed, go: function(s: Agent.Session): integer,
                                   newest?: boolean, items?: {Attachment.Item}): integer
  local db, why = AgentRun.store(r)
  if db == nil then
    r.complain(name .. ": " .. tostring(why))
    return bare.undone
  end
  local opened, stop = session(r, got, db, newest == true, items or {})
  local code: integer
  if opened == nil then
    r.complain(name .. ": " .. stop.why)
    code = stop.code
  else
    code = go(opened.session)
    opened.session:close()
    local lock = opened.lock
    if lock ~= nil then local _, _ = sys.close(lock) end
  end
  local _, _ = db:close()
  return code
end

return AgentSession
