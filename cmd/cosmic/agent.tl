--- `cosmic agent`: a small coding agent, after pi. Claude, through the
--- Messages API, with one tool, run, which checks and runs snippets in
--- the cosmic environment: they read, write and edit files, run programs
--- where --commands lets them, and query what it has kept, held to a
--- sandbox. `cosmic agent worker` is the process that runs the snippets
--- ([`cmd.cosmic.agent_worker`]); the agent starts it. [`cosmic.agent`] runs the loop; this reads the
--- command line, opens the sessions database and writes what the model
--- says.
---
--- `cosmic agent ask [prompt...]` runs one prompt to the end: the words
--- given, else all of standard input. `chat` takes a prompt a line, in
--- one conversation, until `/exit` or the end of standard input. `resume`
--- finishes the turn a run left unfinished. ask and chat go on with the
--- newest session here unless `--new`; `--fork` goes on in a copy of
--- one. `rpc` runs one session for
--- another program. `sessions` lists the newest sessions in the working
--- directory, `prompt` prints the system prompt the model reads (then the
--- working directory, which follows it past its cache mark), and
--- `policy` the sandbox the tools would run under (`policy clear-home`
--- empties the commands' kept home).
---
--- A snippet of the run tool may call MCP servers through the agent
--- ([`cosmic.agent.host`]): those of the config `--mcp` names, else of
--- `~/.config/cosmic/mcp.json` (`$XDG_CONFIG_HOME/cosmic/mcp.json`)
--- where it is there ([`cosmic.agent.mcp`] holds its form). Each server
--- runs sandboxed unless its config says not, starts at its first call,
--- and ends with the session. The tools cannot reach that directory, so
--- no tool chooses what a later session starts.
---
--- On Linux ask, chat, resume and rpc run the session itself held: the
--- agent starts itself again in a sandbox of its own (`cosmic docs
--- cosmic.agent.policy`'s Policy.session) that has what its tools and its
--- MCP servers are granted, its sessions and cache, the instructions
--- files and configs it reads, the API's host and the servers' at a
--- url, and nothing else. A terminal reaches it through a pty of its own
--- (as `cosmic sandbox` relays one), signals are passed on to it, and a
--- standard stream that is a file is copied through. With --sandbox off
--- it runs unheld, with your user's rights, as its tools do; with an MCP
--- server that runs unsandboxed too, and says so on standard error. A
--- host that cannot hold it (no user namespaces) refuses the session.
---
--- The turn's answer goes to standard output. Each tool call, and what
--- the model says on the way, go to standard error. `ask --json` and `rpc` print events instead, one JSON
--- object a line, each after what it tells of is kept (but a delta):
---
---     {"type":"session","id":7}            the session (rpc adds
---                                          "unfinished", true or false)
---     {"type":"message","message":{...}}   a message joined the
---                                          conversation, as the API
---                                          takes it: a prompt, a reply,
---                                          or tool results
---     {"type":"delta","text":"...","index":0}   a piece of the model's
---                                          words as they arrive, before
---                                          the message that holds them;
---                                          index is its content block.
---                                          A failed stream ends the turn
---                                          after its pieces: drop them
---     {"type":"tool","name":"run","input":{...}}   a tool call starts
---     {"type":"result","name":"run","is_error":false}   it ended
---     {"type":"request","request":{...}}   a request ended: its model,
---                                          status, ms, tokens and cost
---     {"type":"end","ok":true}             the turn ended; when ok is
---                                          false, "error" says why
---     {"type":"error","error":"..."}       a command was refused
---
--- rpc reads commands, one JSON object a line, until standard input ends:
---
---     {"type":"prompt","text":"..."}       runs a turn
---     {"type":"steer","text":"..."}        during a turn: goes to the
---                                          model after the tool running,
---                                          and skips the calls after it
---     {"type":"follow_up","text":"..."}    during a turn: runs after it
---     {"type":"abort"}                     stops the turn at the next
---                                          step (SIGINT stops a tool or
---                                          a request at once)
---     {"type":"resume"}                    finishes an unfinished turn
---
--- Between turns, steer and follow_up run as prompts.
---
--- Like `cosmic json` it prints no summary: its standard output is the
--- model's words, or the events. Exit 0 is ok, 1 an ask or resume turn
--- that failed or a database it could not open (chat and rpc go on past a
--- failed turn, and say why on standard error or in its end event), 2 a command line it refuses or a session
--- it cannot start (no credential, no such session). Complaints go to
--- standard error as `cosmic: agent: ...`. Its `spec`
--- (cmd/cosmic/verb_spec.tl) is `bare`.

local Agent = require("cosmic.agent")
local AgentGithub = require("cosmic.agent.github")
local AgentMcp = require("cosmic.agent.mcp")
local Anthropic = require("cosmic.agent.anthropic")
local Auth = require("cosmic.agent.auth")
local Audio = require("cosmic.agent.audio")
local Image = require("cosmic.agent.image")
local OpenRouter = require("cosmic.agent.openrouter")
local Provider = require("cosmic.agent.provider")
local Child = require("cosmic.child")
local Verb = require("cmd.cosmic.help.agent")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Grant = require("cosmic.relay.grant")
local sys = require("cosmic.sys")
local Hash = require("cosmic.hash")
local Worker = require("cosmic.agent.worker")
local Json = require("cosmic.json")
local Number = require("cosmic.number")
local String = require("cosmic.string")
local Poll = require("cosmic.poll")
local Policy = require("cosmic.agent.policy")
local Proc = require("cosmic.proc")
local Prompt = require("cosmic.agent.prompt")
local Sandbox = require("cosmic.sandbox")
local Sessions = require("cosmic.agent.sessions")
local Show = require("cosmic.agent.show")
local Signal = require("cosmic.signal")
local Sqlite = require("cosmic.sqlite")
local Url = require("cosmic.url")
local TermRelay = require("cosmic.sandbox.term_relay")
local bare = require("build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic agent` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec

  --- A hold of the signals over one turn.
  record Hold
    --- The signal caught since the hold began, or 0.
    caught: function(): integer
    --- Ends the hold, without acting on what it caught.
    release: function()
  end

  --- Where `run` reads and writes: what a test stands in for.
  record Io
    --- Writes one line to standard output, adding its newline.
    out: function(line: string)
    --- Writes one complaint line, without its newline.
    err: function(line: string)
    --- The next line typed, `prompt` shown first where standard input
    --- is a terminal: nil at its end.
    read_line: function(prompt: string): string?
    --- Waits at most `ns` nanoseconds for a whole line, or the end, on
    --- standard input: whether one came, for [`read_line`] to take. Nil
    --- where nothing waits: [`read_line`] alone is used.
    wait?: function(ns: integer): boolean
    --- The time, as [`Clock.now_ns`] gives it; nil for that.
    now?: function(): integer
    --- All of standard input ([`Flags.read`] of "-"), or nil and why it could not be read.
    read_all: function(): string?, string
    --- The next whole line typed while the model works, without
    --- waiting: nil where none is whole yet.
    typed: function(): string?
    --- Holds SIGINT and SIGTERM while a turn runs ([`Signal.guard`]).
    hold: function(): verb.Hold
    --- Whether a person types into standard input.
    tty: function(): boolean
    --- The environment variable `name`.
    env: function(name: string): string?
    --- What opens the API's requests; nil for [`Http.open`].
    send?: Agent.Send
    --- What starts run's worker; nil for [`Worker.new`]'s `cosmic agent worker` of this program's own file.
    worker?: function(): Worker.Set
  end
end

local subcommands = Verb.subcommands or {}

-- What standard input holds past the last line read.
local pending = ""

local function read_line(prompt: string): string?
  if Proc.is_tty(Fs.stdin) then local _, _ = Fs.put(Fs.stdout, prompt) end
  while true do
    local nl = pending:find("\n", 1, true)
    if nl ~= nil then
      local line = pending:sub(1, nl - 1)
      pending = pending:sub(nl + 1)
      return line
    end
    local chunk, _ = Fs.take(Fs.stdin, 4096)
    if chunk == nil or chunk == "" then
      if pending == "" then return nil end
      local line = pending
      pending = ""
      return line
    end
    pending = pending .. chunk
  end
end

local function wait(ns: integer): boolean
  local deadline = Clock.now_ns() + ns
  while pending:find("\n", 1, true) == nil do
    local left = deadline - Clock.now_ns()
    if left <= 0 then return false end
    local ready, _ = Poll.readable(Fs.stdin, left)
    if not ready then return false end
    local chunk, _ = Fs.take(Fs.stdin, 4096)
    -- The end is for read_line to see.
    if chunk == nil or chunk == "" then return true end
    pending = pending .. chunk
  end
  return true
end

local function typed(): string?
  while pending:find("\n", 1, true) == nil do
    local ready, _ = Poll.readable(Fs.stdin, 0)
    if not ready then return nil end
    local chunk, _ = Fs.take(Fs.stdin, 4096)
    if chunk == nil or chunk == "" then return nil end
    pending = pending .. chunk
  end
  local nl = assert(pending:find("\n", 1, true))
  local line = pending:sub(1, nl - 1)
  pending = pending:sub(nl + 1)
  return line
end

local function hold(): verb.Hold
  local guard, _ = Signal.guard()
  return {
    caught = function(): integer return if guard ~= nil then guard:cancelled() else 0 end end,
    release = function()
      if guard == nil then return end
      -- Ctrl-C stops the turn alone; SIGTERM, delivered again as the guard
      -- closes, ends the run once the turn is kept.
      if guard:cancelled() == 2 then
        local _, _ = guard:release()
      else
        local _, _ = guard:close()
      end
    end,
  }
end

local function read_all(): string?, string
  local text, why = Flags.read("-")
  if text == nil then return nil, why end
  return text, ""
end

local standard: verb.Io = {
  out = function(line: string) local _, _ = bare.out(line .. "\n") end,
  err = bare.err,
  read_line = read_line,
  wait = wait,
  read_all = read_all,
  typed = typed,
  hold = hold,
  tty = function(): boolean return Proc.is_tty(Fs.stdin) end,
  env = Env.get,
}

--- `n` tokens, short: 950, 12.3k, 1.2M.
local function tokens(n: integer): string
  if n < 1000 then return tostring(n) end
  if n < 1000000 then return string.format("%.1fk", n / 1000) end
  return string.format("%.1fM", n / 1000000)
end

--- The build that sends each request: the start of this binary's SHA-256,
--- as `cosmic --version` prints it whole; "" where it cannot be read.
local function build(): string
  local path, _ = Proc.executable()
  if path == nil then return "" end
  local digest, _ = Hash.hex_file("sha256", path)
  return if digest ~= nil then digest:sub(1, 12) else "" end
end

--- One run of the verb: its io, and what it read of the environment.
local record Run
  io: verb.Io
  complain: function(line: string)
  --- The variables Fs.data_dir and Fs.cache_dir read.
  environment: {string: string}
end

--- The working directory.
local function cwd(r: Run): string
  local here, _ = Fs.absolute(".")
  return here or r.io.env("PWD") or "."
end

--- The sessions database, or nil and why.
local function store(r: Run): Sqlite.Handle?, string
  local dir, why = Fs.data_dir("cosmic", { environment = r.environment })
  if dir == nil then return nil, "no data directory: " .. tostring(why) end
  return Sessions.open(dir .. "/agent/sessions.db")
end

--- What `--modules` lets snippets load code from ([`Worker.Options`] `modules`): nil where it is not given, {} for
--- `none`.
local function modules_of(got: Flags.Parsed): {string}?, string
  local given = got.values["--modules"]
  if given == nil then return nil, "" end
  local out: mut {string} = {}
  local none = false
  for word in given:gmatch("[^,]+") do
    local trimmed = word:match("^%s*(.-)%s*$") or ""
    if trimmed == "none" then
      none = true
    elseif trimmed ~= "" then
      if trimmed ~= "cosmic" then
        local status, _ = Fs.status(trimmed)
        if status == nil or not status.is_dir then
          return nil, "--modules: " .. trimmed .. " is no directory; each word is cosmic, a directory, or none alone"
        end
      end
      out[#out + 1] = trimmed
    end
  end
  if none and #out > 0 then
    return nil, "--modules: none loads no code, so it stands alone; drop it, or the other words"
  end
  return out, ""
end

--- The commands' kept home, under the agent's cache, which [`Fs.cache_dir`]
--- makes and holds to its owner; nil where there is none.
local function sandbox_home(r: Run): string?
  local dir, _ = Fs.cache_dir("agent", { environment = r.environment })
  if dir == nil then return nil end
  return dir .. "/home"
end

--- The MCP config read by default: `$XDG_CONFIG_HOME/cosmic/mcp.json`, else `$HOME/.config/cosmic/mcp.json`.
local function mcp_config(r: Run): string
  local base = r.io.env("XDG_CONFIG_HOME") or ""
  if base:sub(1, 1) ~= "/" then base = (r.io.env("HOME") or "") .. "/.config" end
  return base .. "/cosmic/mcp.json"
end

--- The MCP servers `got` names: those of `--mcp`'s file, else of the default config where it is there, else none;
--- or nil and why.
local function mcp_servers(r: Run, got: Flags.Parsed): {AgentMcp.Server}?, string
  local given = got.values["--mcp"]
  local path = given or mcp_config(r)
  if given == nil then
    local status, _ = Fs.status(path)
    if status == nil or not status.exists then return {}, "" end
  end
  local servers, why = AgentMcp.load(path)
  if servers == nil then
    return nil, (if given ~= nil then "--mcp: " else "" end) .. tostring(why)
  end
  return servers, ""
end

--- What the tools may not reach, which no PATH entry and no grant may give: cosmic's data and cache directories, and
--- the directories of the MCP config, the default and `named`.
local function kept_out(r: Run, named?: string): {string}
  local out: mut {string} = {}
  local data, _ = Fs.data_dir("cosmic", { environment = r.environment, make = false })
  if data ~= nil then out[#out + 1] = data end
  local cache, _ = Fs.cache_dir("agent", { environment = r.environment, make = false })
  if cache ~= nil then out[#out + 1] = Fs.dirname(cache) end
  -- The MCP config, the default and the one --mcp names, where each lies and where its links lead: a tool that wrote
  -- it would choose what the next session starts, and with what rights.
  local configs: mut {string} = { mcp_config(r) }
  if named ~= nil then configs[#configs + 1] = named end
  for _, config in ipairs(configs) do
    local absolute = if config:sub(1, 1) == "/" then config else cwd(r) .. "/" .. config end
    out[#out + 1] = Fs.dirname(absolute)
    local real, _ = Fs.absolute(absolute)
    if real ~= nil then out[#out + 1] = Fs.dirname(real) end
  end
  return out
end

--- The policy the options of `got` ask for in `here`: nil and "" for
--- --sandbox off, or nil and why.
local function policy_of(r: Run, got: Flags.Parsed, here: string): Sandbox.Policy?, string
  local grants: mut {Sandbox.Path} = {}
  for _, given_grant in ipairs(got.all["--grant"] or {}) do
    local path, letters = given_grant:match("^(.-):(%a+)$")
    if letters ~= nil and letters:match("^[rwxc]+$") == nil then
      return nil, "--grant " .. given_grant .. ": the letters are of rwxc"
    end
    local named = path or given_grant
    local home = r.io.env("HOME") or ""
    if named == "~" or named:sub(1, 2) == "~/" then named = home .. named:sub(2) end
    local real, real_why = Fs.absolute(if named:sub(1, 1) == "/" then named else here .. "/" .. named end)
    if real == nil then return nil, "--grant " .. given_grant .. ": " .. tostring(real_why) end
    grants[#grants + 1] = { path = real, letters = letters or "r" }
  end
  local connect: mut {string} = {}
  for _, target in ipairs(got.all["--connect"] or {}) do
    local parsed, parse_why = Grant.parse(target)
    if parsed == nil then return nil, "--connect " .. target .. ": " .. tostring(parse_why) end
    connect[#connect + 1] = parsed.text
  end
  if got.values["--sandbox"] == "off" and (#grants > 0 or #connect > 0 or got.set["--network"] == true) then
    return nil, "--network, --connect and --grant hold a sandbox, which --sandbox off has none of"
  end
  local executable, _ = Proc.executable()
  return Policy.of(here, { mode = got.values["--sandbox"] or "write", home = sandbox_home(r),
    path = r.io.env("PATH"), user_home = r.io.env("HOME"), kept_out = kept_out(r, got.values["--mcp"]),
    network = got.set["--network"] == true, connect = connect, grants = grants,
    cert_file = r.io.env("SSL_CERT_FILE"), executable = executable })
end

-- What each unit of --budget's time is, in seconds.
local SECONDS_OF <const>: {string: number} = { [""] = 1, s = 1, m = 60, h = 3600 }

--- The budget `text` names, as `--budget` takes it: limits joined by
--- commas, each tokens=N, cost=USD, turns=N or time=N (seconds, or with
--- s, m or h), such as `cost=0.50,time=10m`. Nil and why where it names
--- none, one twice, or a value not a positive number.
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
        return nil, "--budget time takes a positive number of seconds, or of s, m or h: " .. value
      end
      seconds = n * per
    else
      return nil, usage .. "; not a limit: " .. key
    end
  end
  if next(named) == nil then return nil, usage end
  return { tokens = most_tokens, cost = cost, turns = turns, seconds = seconds }, ""
end

--- Holds session `id` for this run, so no other run appends to it at once: the lock's descriptor, or nil where
--- another run holds it (why is "" then), or nil and why. The lock ends when the descriptor closes, or the run.
local function hold_session(r: Run, id: integer): integer?, string
  local dir, why = Fs.data_dir("cosmic", { environment = r.environment })
  if dir == nil then return nil, "no data directory: " .. tostring(why) end
  local path = dir .. "/agent/held-" .. tostring(id) .. ".lock"
  local fd, open_why = sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x180)
  if fd == nil then return nil, path .. ": " .. tostring(open_why) end
  local locked, lock_why, errno = sys.flock(fd, "exclusive", 0)
  if locked then return fd, "" end
  local _, _ = sys.close(fd)
  -- A wait of 0 ms on a held lock ends in ETIMEDOUT.
  if sys.errno_name(errno) == "ETIMEDOUT" then return nil, "" end
  return nil, path .. ": " .. tostring(lock_why)
end

--- A session and the descriptor of its lock ([`hold_session`]), or nil where none was held.
local type Opened = {session: Agent.Session, lock: integer?}

--- Where a run sends its conversation, and how it signs.
local record Backend
  provider: Provider
  --- The model, as the provider names it.
  model: string
  sign: Auth.Sign
  --- The API's root.
  base: string
end

--- The backend `got` names: --provider, else COSMIC_AGENT_PROVIDER, else openrouter where the model is named
--- vendor/name (`kept`, the model a session used last, where --model is not given), else anthropic. Nil and why where
--- it cannot be had.
local function backend(r: Run, got: Flags.Parsed, kept?: string): Backend?, string
  local asked = got.values["--model"]
  local name = asked or kept
  local named = got.values["--provider"] or r.io.env("COSMIC_AGENT_PROVIDER")
  if named == "" then named = nil end
  if named ~= nil and named ~= "anthropic" and named ~= "openrouter" then
    return nil, "--provider is anthropic or openrouter"
  end
  if named == nil then
    named = if name ~= nil and name:find("/", 1, true) ~= nil then "openrouter" else "anthropic" end
  end
  if named == "openrouter" then
    if name == nil then
      return nil, "--provider openrouter needs --model vendor/name, such as anthropic/claude-haiku-4.5 " ..
        "(the models are listed at https://openrouter.ai/models)"
    end
    if name:find("/", 1, true) == nil then
      return nil, "--model " .. name .. " is not an OpenRouter model: name it vendor/name, such as " ..
        "anthropic/claude-haiku-4.5 (https://openrouter.ai/models)"
    end
    local base = OpenRouter.base_url(r.io.env)
    local sign, sign_why = OpenRouter.sign(r.io.env)
    if sign == nil then return nil, sign_why end
    return { provider = OpenRouter.provider, model = name, sign = sign, base = base }, ""
  end
  local model = name
  if asked == nil and kept ~= nil and kept:find("/", 1, true) ~= nil then
    return nil, "the session's model " .. kept .. " is an OpenRouter model: use --provider openrouter, or name " ..
      "--model opus, sonnet or haiku"
  end
  if asked ~= nil or kept == nil then
    local alias = asked or Agent.MODEL
    model = if alias == "opus" then Agent.MODELS.opus elseif alias == "sonnet" then Agent.MODELS.sonnet
      elseif alias == "haiku" then Agent.MODELS.haiku else nil end
    if model == nil then
      return nil, "--model takes opus, sonnet or haiku, not " .. tostring(alias) ..
        " (with --provider openrouter, name it vendor/name)"
    end
  end
  local base = r.io.env("ANTHROPIC_BASE_URL") or "https://api.anthropic.com"
  local sign, sign_why = Auth.from(r.io.env, base)
  if sign == nil then return nil, sign_why end
  return { provider = Anthropic.provider, model = assert(model), sign = sign, base = base }, ""
end

--- The session the options of `got` name, kept in `db`, or nil and why.
--- Where `newest`, no session named is the newest in the directory; where `by_default`, the newest is gone on with
--- unless --new, and a fresh one starts where there is none, or another run holds it.
local function session(r: Run, got: Flags.Parsed, db: Sqlite.Handle, newest: boolean,
                       by_default: boolean): Opened?, string
  local budget: Agent.Budget? = nil
  local limits = got.values["--budget"]
  if limits ~= nil then
    local b, budget_why = budget_of(limits)
    if b == nil then return nil, budget_why end
    budget = b
  end
  local forge, forge_why = AgentGithub.from(r.io.env)
  if forge == nil then return nil, tostring(forge_why) end
  local github = if forge ~= false then forge else nil end
  local here = cwd(r)
  local fresh, fork = got.set["--new"] == true, got.set["--fork"] == true
  if fresh and (newest or fork or got.set["--continue"] == true or got.values["--session"] ~= nil) then
    return nil, "--new starts a session, so it takes no --continue, --session or --fork, and resume none"
  end
  -- Only the default goes past a session another run holds; a session asked for by name or flag is refused.
  local asked = got.values["--session"] ~= nil or got.set["--continue"] == true or newest or fork
  local id: integer? = nil
  local given = got.values["--session"]
  if given ~= nil then
    local n, _ = Number.integer(given)
    if n == nil then return nil, "--session takes a session's id" end
    id = n
  elseif got.set["--continue"] == true or newest or fork or (by_default and not fresh) then
    local latest, why = Sessions.latest(db, here)
    if latest == nil and why ~= "" then return nil, why end
    -- Going on is the default, so a directory with no session yet starts one.
    if latest == nil and asked then return nil, "no session in " .. here .. " to go on with" end
    id = latest
  end
  local lock: integer? = nil
  local passed: integer? = nil
  -- A fork holds the other session while it copies it, so it never copies a turn another run is in.
  if id ~= nil then
    local fd, hold_why = hold_session(r, id)
    if fd == nil and hold_why ~= "" then return nil, hold_why end
    if fd == nil and asked then
      return nil, "session " .. tostring(id) .. " is in use by another run"
    end
    if fd == nil then passed, id = id, nil end
    lock = fd
  end
  local function refused(why: string): (nil, string)
    local open_lock = lock
    if open_lock ~= nil then local _, _ = sys.close(open_lock) end
    return nil, why
  end
  local held: {Json.Value} = {}
  local kept_model: string? = nil
  local restarts, ended = 0, true
  local forked: integer? = nil
  if id ~= nil then
    local loaded, why = Sessions.load(db, id)
    if loaded == nil then return refused(why) end
    held, restarts, ended = loaded.messages, loaded.restarts, loaded.ended
    -- A session goes on with the model it used last, unless one is named.
    kept_model = loaded.model
    if fork then forked, id, restarts = id, nil, 0 end
  end
  local chosen, chosen_why = backend(r, got, kept_model)
  if chosen == nil then return refused(chosen_why) end
  local model, sign, base = chosen.model, chosen.sign, chosen.base
  -- The policy and the MCP servers before a new session's row, so a refused one leaves none.
  local policy, policy_why = policy_of(r, got, here)
  if policy == nil and policy_why ~= "" then return refused(policy_why) end
  local servers, servers_why = mcp_servers(r, got)
  if servers == nil then return refused(servers_why) end
  local commands = got.set["--commands"] == true
  local modules, modules_why = modules_of(got)
  if modules == nil and modules_why ~= "" then return refused(modules_why) end
  local now = Clock.now_ns() // Clock.seconds(1)
  if id == nil then
    -- A fork copies all the other session kept; this run goes on in the copy, and the other is left as it was.
    local started: integer? = nil
    local why = ""
    if forked ~= nil then
      started, why = Sessions.fork(db, forked, here, model, now)
    else
      started, why = Sessions.start(db, here, model, now)
    end
    if started == nil then return refused(why) end
    id = started
    -- Done copying, so the other session is let go.
    if forked ~= nil and lock ~= nil then
      local _, _ = sys.close(lock)
      lock = nil
    end
    local fd, hold_why = hold_session(r, started)
    if fd == nil then
      return refused(if hold_why ~= "" then hold_why else "session " .. tostring(started) ..
          " is in use by another run" end)
    end
    lock = fd
    if forked ~= nil then
      r.io.err("cosmic: agent: session " .. tostring(started) .. ", forked from session " .. tostring(forked))
    elseif passed ~= nil then
      r.io.err("cosmic: agent: session " .. tostring(passed) .. " is in use by another run; started session " ..
          tostring(started))
    end
  elseif #held > 0 then
    local unfinished = if not ended then ", and first finishes the turn it left unfinished" else "" end
    r.io.err("cosmic: agent: going on with session " .. tostring(id) .. " (" .. String.counted(#held, "message") ..
        ", " .. model .. unfinished .. "); --new starts a fresh one")
  end
  local s = Agent.new({ model = model, effort = got.values["--effort"], sign = sign, base_url = base,
    provider = chosen.provider, cwd = here,
    send = r.io.send, system = Prompt.build(here, Prompt.contexts(here),
      { commands = commands, loads = modules, github = if github ~= nil then github.prefix else nil end }),
    sandbox = if policy == nil then nil else { policy } end, commands = commands, modules = modules,
    worker = if r.io.worker ~= nil then r.io.worker() else Worker.new() end,
    mcp = AgentMcp.new(servers, here), github = github, build = build(), messages = held, db = db, id = id, restarts = restarts, ended = ended, budget = budget })
  if budget ~= nil and budget.cost ~= nil and not chosen.provider.reports_cost and Agent.cost(model, {}) == nil then
    s:close()
    return refused("--budget cost: no price is known for " .. model .. ", so its cost cannot be counted")
  end
  local settled, settle_why = s:settle()
  if not settled then
    s:close()
    return refused(settle_why)
  end
  return { session = s, lock = lock }, ""
end

--- Runs `go` with a session from `got`: its exit status.
-- The cache keeps a request's prefix 5 minutes from when it was sent: a
-- warm request goes out at 4.5, while the user is idle for at most
-- `--keep-warm` minutes (60 unless given). Each costs 0.05x of the
-- conversation's input price, where a miss writes it all again at
-- 1.25x: an hour of them costs about half of one miss.
local WARM_EVERY <const> = Clock.seconds(270)
local WARM_FOR <const> = 60

--- How long `got` says to keep the cache warm while idle, in
--- nanoseconds (0 for not at all): nil and why for a value not a
--- whole number of minutes.
local function warm_for(got: Flags.Parsed): integer?, string
  local given = got.values["--keep-warm"]
  if given == nil then return Clock.minutes(WARM_FOR), "" end
  if not given:match("^%d+$") then
    return nil, "--keep-warm takes whole minutes, such as 60, or 0 for never: " .. given
  end
  return Clock.minutes(assert(math.tointeger(tonumber(given)))), ""
end

--- The next line `r` reads, `prompt` shown first, keeping `s`'s cache
--- warm while it waits, for at most `keep` nanoseconds: nil at the
--- input's end. Each warm request is told to `on`.
local function next_line(r: Run, s: Agent.Session, name: string, prompt: string, keep: integer,
                         on?: function(event: Agent.Event)): string?
  local waits = r.io.wait
  local sent = s.sent_ns
  if waits == nil or sent == nil or keep <= 0 then return r.io.read_line(prompt) end
  local clock = r.io.now or Clock.now_ns
  local idle = clock()
  -- When the next warm request is due, on `clock`: the last request was
  -- sent `Clock.now_ns() - sent` ago.
  local due = idle + WARM_EVERY - (Clock.now_ns() - sent)
  local shown = r.io.tty()
  if shown then local _, _ = bare.out(prompt) end
  while true do
    local now = clock()
    if now - idle >= keep then break end
    if due > now then
      if waits(math.min(due, idle + keep) - now) then break end
    else
      local before = s.on
      s.on = on
      local ok, why = s:warm()
      s.on = before
      if not ok then
        r.complain(name .. ": keeping the cache warm: " .. why)
        -- The complaint took the prompt's line.
        if shown then local _, _ = bare.out(prompt) end
        break
      end
      due = clock() + WARM_EVERY
    end
  end
  return r.io.read_line("")
end

local function with_session(r: Run, name: string, got: Flags.Parsed, go: function(s: Agent.Session): integer,
                            newest?: boolean): integer
  local db, why = store(r)
  if db == nil then
    r.complain(name .. ": " .. why)
    return bare.failed
  end
  -- ask and chat go on with the newest session here unless told not to.
  local opened, session_why = session(r, got, db, newest == true, name == "ask" or name == "chat")
  local code = bare.refused
  if opened == nil then
    r.complain(name .. ": " .. session_why)
  else
    code = go(opened.session)
    opened.session:close()
    local lock = opened.lock
    if lock ~= nil then local _, _ = sys.close(lock) end
  end
  local _, _ = db:close()
  return code
end

--- Prints `event` as a line of JSON.
local function emit(r: Run, event: Json.Value)
  local text, why = Json.encode(event)
  r.io.out(text or assert(Json.encode({ type = "error", error = tostring(why) })))
end

--- The end event, which leaves "error" out when the turn went well.
local function emit_end(r: Run, ok: boolean, trouble: string)
  if ok then
    emit(r, { type = "end", ok = true })
  else
    emit(r, { type = "end", ok = false, error = trouble })
  end
end

--- What a turn does: an agent's `prompt` or `resume`.
local type Go = function(Agent.Session): (boolean, string)

--- Runs `go` on `s` with `on` hearing its events, the signals held:
--- Ctrl-C stops the turn. `poll` reads what is typed meanwhile into
--- `steers`, and says whether the user stopped the turn. The agent's
--- `on`, `steering` and `stopping` are as they were after.
local function turn(r: Run, s: Agent.Session, on: function(event: Agent.Event), go: Go, poll?: function(): boolean,
                    steers?: mut {string}): boolean, string
  local held_signals = r.io.hold()
  local held: mut {string} = steers or {}
  local was_on, was_steering, was_stopping = s.on, s.steering, s.stopping
  s.on = on
  s.steering = function(): {string}
    if poll ~= nil then poll() end
    local out: mut {string} = {}
    for i, t in ipairs(held) do
      out[i] = t
    end
    for i = #held, 1, -1 do
      table.remove(held, i)
    end
    return out
  end
  s.stopping = function(): boolean
    local asked = poll ~= nil and poll()
    return asked or held_signals.caught() ~= 0
  end
  local ok, why = go(s)
  s.on, s.steering, s.stopping = was_on, was_steering, was_stopping
  local lost = s.on_failed
  if lost ~= nil then
    r.io.err("cosmic: agent: an event could not be shown: " .. lost)
    s.on_failed = nil
  end
  -- A signal but Ctrl-C ends the run as the hold ends: the worker and the MCP servers first.
  local caught = held_signals.caught()
  if caught ~= 0 and caught ~= 2 then s:close() end
  held_signals.release()
  if not ok then return false, why end
  return true, ""
end

--- The turn that resumes the unfinished one.
local function resuming(s: Agent.Session): boolean, string
  return s:resume()
end

--- A run call's code as `cosmic fix` lays out a Teal file, for showing; nil where the formatter refuses it. The fix
--- module is required at the first call, so a turn with no run call never loads it.
local function laid_out(code: string): string?
  local laid = require("build.fix").format_text(code, "run.tl").text
  if laid == nil then return nil end
  return (laid:gsub("\n+$", ""))
end

local function prompting(text: string, images?: {Image.Picture}, audio?: {Audio.Clip}): Go
  return function(s: Agent.Session): boolean, string
    return s:prompt(text, images, audio)
  end
end

--- What the repeats of `flag` name, read as `open` reads a file and `parse` reads bytes from standard
--- input (`-`, once, and not where the prompt takes it, which `taken` says): the list, whether standard
--- input is taken now, and no code; or no list and the refusal's code.
local function load_inputs<T>(r: Run, got: Flags.Parsed, flag: string, wants: boolean, taken: boolean,
                              parse: function(string): T?, string, open: function(string): T?, string,
                              noun: string): {T}?, boolean, integer
  local found: mut {T} = {}
  for _, path in ipairs(got.all[flag] or {}) do
    local item: T? = nil
    local why = ""
    if path == "-" then
      -- Standard input is read once: the prompt, where it reads it, has it.
      if wants or taken then
        r.complain("ask: " .. flag .. " -: standard input is the prompt's or another file's; name a file")
        return nil, taken, bare.refused
      end
      if r.io.tty() then
        r.complain("ask: " .. flag .. " -: standard input is a terminal: pipe " .. noun .. " in, or name a file")
        return nil, taken, bare.refused
      end
      taken = true
      local bytes, bytes_why = r.io.read_all()
      if bytes == nil then
        r.complain("ask: " .. flag .. " -: " .. bytes_why)
        return nil, taken, bare.undone
      end
      item, why = parse(bytes)
      if item == nil then why = "standard input: " .. why end
    else
      item, why = open(path)
    end
    if item == nil then
      r.complain("ask: " .. flag .. " " .. why)
      return nil, taken, bare.refused
    end
    found[#found + 1] = item
  end
  return found, taken, 0
end

local function ask(r: Run, got: Flags.Parsed): integer
  -- A word `-` stands for all of standard input, read once.
  local wants = #got.words == 0
  for _, word in ipairs(got.words) do
    if word == "-" then wants = true end
  end
  local input = ""
  if wants then
    -- A terminal would wait for an end of input it was never told to give.
    if r.io.tty() then
      r.complain("ask: standard input is a terminal: give the prompt as words, or pipe it in")
      return bare.refused
    end
    local read, read_why = r.io.read_all()
    if read == nil then
      r.complain("ask: " .. read_why)
      return bare.undone
    end
    input = read
    if input:match("^%s*$") then
      r.complain("ask: standard input is empty")
      return bare.refused
    end
  end
  local words: mut {string} = {}
  for _, word in ipairs(got.words) do
    words[#words + 1] = if word == "-" then input else word end
  end
  local text = if #got.words == 0 then input else table.concat(words, " ") end
  if text:match("^%s*$") then
    r.complain("ask: give a prompt, as words or on standard input; " .. Flags.usage(Verb, "cosmic agent", { "ask" }))
    return bare.refused
  end
  -- The images and clips are read before a session starts, so a bad file leaves none.
  local images, taken, refusal = load_inputs(r, got, "--image", wants, false, Image.new, Image.from_file, "an image")
  if images == nil then return refusal end
  local fits, fit_why = Image.check(images)
  if not fits then
    r.complain("ask: --image: " .. fit_why)
    return bare.refused
  end
  local clips, _, clips_refusal = load_inputs(r, got, "--audio", wants, taken, Audio.new, Audio.from_file, "a clip")
  if clips == nil then return clips_refusal end
  local sounds, sound_why = Audio.check(clips)
  if not sounds then
    r.complain("ask: --audio: " .. sound_why)
    return bare.refused
  end
  local json = got.set["--json"] == true
  local events = if json then Show.json(r.io.out) else Show.text(r.io.out, r.io.err, laid_out) end
  return with_session(r, "ask", got, function(s: Agent.Session): integer
    if json then emit(r, { type = "session", id = s.id or 0 }) end
    -- Before the unfinished turn: that one is a paid request the audio's refusal should not follow.
    if #clips > 0 and not s.provider.takes_audio then
      r.complain("ask: --audio: the " .. s.provider.name .. " provider takes no audio: use --provider openrouter " ..
          "with a model that hears")
      return bare.refused
    end
    -- A turn the last run left unfinished is finished first.
    if s:unfinished() then
      local ok, trouble = turn(r, s, events, resuming)
      if json then emit_end(r, ok, trouble) end
      if not ok then
        r.complain("ask: the unfinished turn: " .. trouble)
        if s.stopped then return bare.failed end
      end
    end
    local ok, trouble = turn(r, s, events, prompting(text, images, clips))
    if json then emit_end(r, ok, trouble) end
    if not ok then
      -- A spent turn is over: resume finds nothing to finish, and a new prompt goes on.
      local next_step = if s.spent then
        "; go on with `cosmic agent ask --session " .. tostring(s.id or 0) .. " 'go on'` and a larger --budget" else
        "" end
      r.complain("ask: " .. trouble .. next_step)
      return bare.failed
    end
    return bare.ok
  end)
end

local function chat(r: Run, got: Flags.Parsed): integer
  if #got.words > 0 then
    r.complain("chat: takes no words; type the prompts; " .. Flags.usage(Verb, "cosmic agent", { "chat" }))
    return bare.refused
  end
  local keep, keep_why = warm_for(got)
  if keep == nil then
    r.complain("chat: " .. keep_why)
    return bare.refused
  end
  local events = Show.text(r.io.out, r.io.err, laid_out)
  return with_session(r, "chat", got, function(s: Agent.Session): integer
    local later: mut {string} = {}
    local steers: mut {string} = {}
    -- What a person types while the model works: /later waits for the turn to end.
    local function poll(): boolean
      if not r.io.tty() then return false end
      while true do
        local line = r.io.typed()
        if line == nil then return false end
        if line == "/exit" then
          later[#later + 1] = line
        elseif line:sub(1, 7) == "/later " then
          local rest = line:sub(8)
          later[#later + 1] = rest
        elseif not line:match("^%s*$") then
          steers[#steers + 1] = line
        end
      end
    end
    if s:unfinished() then
      local ok, trouble = turn(r, s, events, resuming, poll, steers)
      if not ok then r.complain("chat: the unfinished turn: " .. trouble) end
    end
    while true do
      local line = table.remove(steers, 1) or table.remove(later, 1) or next_line(r, s, "chat", "> ", keep)
      if line == nil or line == "/exit" then return bare.ok end
      if not line:match("^%s*$") then
        local ok, trouble = turn(r, s, events, prompting(line), poll, steers)
        if not ok then r.complain("chat: " .. trouble) end
      end
    end
  end)
end

local function resume(r: Run, got: Flags.Parsed): integer
  if #got.words > 0 then
    r.complain("resume: takes no words; " .. Flags.usage(Verb, "cosmic agent", { "resume" }))
    return bare.refused
  end
  return with_session(r, "resume", got, function(s: Agent.Session): integer
    if not s:unfinished() then
      r.complain("resume: session " .. tostring(s.id) .. " has no unfinished turn")
      return bare.ok
    end
    local ok, trouble = turn(r, s, Show.text(r.io.out, r.io.err, laid_out), resuming)
    if not ok then
      r.complain("resume: " .. trouble)
      return bare.failed
    end
    return bare.ok
  end, true)
end

local function rpc(r: Run, got: Flags.Parsed): integer
  if #got.words > 0 then
    r.complain("rpc: takes no words; " .. Flags.usage(Verb, "cosmic agent", { "rpc" }))
    return bare.refused
  end
  local keep, keep_why = warm_for(got)
  if keep == nil then
    r.complain("rpc: " .. keep_why)
    return bare.refused
  end
  local events = Show.json(r.io.out)
  return with_session(r, "rpc", got, function(s: Agent.Session): integer
    local queue: mut {{string: Json.Value}} = {}
    local steers: mut {string} = {}
    local stopping = false
    local function command(line: string): {string: Json.Value}?
      if line:match("^%s*$") then return nil end
      local c, bad = Json.decode_object(line)
      if c == nil then
        emit(r, { type = "error", error = "not a JSON object: " .. tostring(bad) })
      end
      return c
    end
    -- Commands that come while a turn runs: steer and abort act on it, the rest wait.
    local function poll(): boolean
      while true do
        local line = r.io.typed()
        if line == nil then return stopping end
        local c = command(line)
        local text = c and c["text"]
        if c ~= nil and c["type"] == "steer" and text is string then
          steers[#steers + 1] = text
        elseif c ~= nil and c["type"] == "abort" then
          stopping = true
        elseif c ~= nil then
          queue[#queue + 1] = c
        end
      end
    end
    emit(r, { type = "session", id = s.id or 0, unfinished = s:unfinished() })
    while true do
      local c = table.remove(queue, 1)
      if c == nil then
        local line = next_line(r, s, "rpc", "", keep, events)
        if line == nil then return bare.ok end
        c = command(line)
      end
      if c ~= nil then
        local kind, text = c["type"], c["text"]
        local go: Go? = nil
        if (kind == "prompt" or kind == "steer" or kind == "follow_up") and text is string and
            not text:match("^%s*$") then
          go = prompting(text)
        elseif kind == "resume" then
          go = resuming
        end
        if go == nil then
          emit(r, { type = "error", error = "not a command: prompt, steer, follow_up (each with text), abort " ..
              "or resume" })
        else
          stopping = false
          local ok, trouble = turn(r, s, events, go, poll, steers)
          emit_end(r, ok, trouble)
          -- A steer that came too late for the turn is the next prompt.
          for i, t in ipairs(steers) do
            table.insert(queue, i, { type = "prompt", text = t })
          end
          for i = #steers, 1, -1 do
            table.remove(steers, i)
          end
        end
      end
    end
  end)
end

local function sessions(r: Run, got: Flags.Parsed): integer
  if #got.words > 0 then
    r.complain("sessions: takes no words; " .. Flags.usage(Verb, "cosmic agent", { "sessions" }))
    return bare.refused
  end
  local db, why = store(r)
  if db == nil then
    r.complain("sessions: " .. why)
    return bare.failed
  end
  local list, list_why = Sessions.list(db, cwd(r), 20)
  local _, _ = db:close()
  if list == nil then
    r.complain("sessions: " .. list_why)
    return bare.failed
  end
  if #list == 0 then
    r.io.err("sessions: none in " .. cwd(r))
    return bare.ok
  end
  r.io.out(string.format("%4s  %-19s  %-17s  %4s  %7s  %7s  %s", "id", "started", "model", "msgs", "context", "cost",
    "first prompt"))
  for _, e in ipairs(list) do
    r.io.out(string.format("%4d  %-19s  %-17s  %4d  %7s  %7s  %s", e.id, e.started, e.model, e.messages,
      tokens(e.context), string.format("$%.3f", e.cost), Show.brief(e.first)))
  end
  return bare.ok
end

--- `cosmic agent show`: a kept session as Markdown, the newest in this directory or the one `--session` names.
local function show(r: Run, got: Flags.Parsed): integer
  if #got.words > 0 then
    r.complain("show: takes no words; " .. Flags.usage(Verb, "cosmic agent", { "show" }))
    return bare.refused
  end
  local id: integer? = nil
  local given = got.values["--session"]
  if given ~= nil then
    local n, _ = Number.integer(given)
    if n == nil then
      r.complain("show: --session takes a session's id")
      return bare.refused
    end
    id = n
  end
  local db, why = store(r)
  if db == nil then
    r.complain("show: " .. why)
    return bare.failed
  end
  if id == nil then
    local latest, latest_why = Sessions.latest(db, cwd(r))
    if latest == nil then
      local _, _ = db:close()
      r.complain("show: " .. (if latest_why == "" then "no session in " .. cwd(r) else latest_why end))
      return bare.failed
    end
    id = latest
  end
  local history, read_why = Sessions.read(db, id)
  local _, _ = db:close()
  if history == nil then
    r.complain("show: " .. read_why)
    return bare.failed
  end
  r.io.out((Show.session(history, { most_lines = if got.set["--full"] == true then nil else 40 end }):gsub("\n$", "")))
  return bare.ok
end

local function prompt(r: Run, got: Flags.Parsed): integer
  if #got.words > 0 then
    r.complain("prompt: takes no words; " .. Flags.usage(Verb, "cosmic agent", { "prompt" }))
    return bare.refused
  end
  local here = cwd(r)
  local loads, loads_why = modules_of(got)
  if loads == nil and loads_why ~= "" then
    r.complain("prompt: " .. loads_why)
    return bare.refused
  end
  -- The system prompt, then the working directory that follows it.
  r.io.out(Prompt.build(here, Prompt.contexts(here), { commands = got.set["--commands"] == true,
    loads = loads }) .. "\n\n" ..
      Prompt.where(here))
  return bare.ok
end

--- Removes the commands' kept home, made writable first where a tool
--- left it read-only (go's module cache).
local function clear_home(r: Run): integer
  local home = sandbox_home(r)
  if home == nil then return bare.ok end
  local there, _ = Fs.status(home)
  if there == nil or not there.exists then return bare.ok end
  local chmod, _ = Proc.find("chmod")
  local _, _ = Child.run({ chmod or "/bin/chmod", "-R", "u+w", home }, { stdout = "null", stderr = "null",
    timeout_ns = Clock.seconds(60) })
  local removed, why = Fs.remove_tree(home)
  if not removed then
    r.complain("policy: " .. home .. ": " .. tostring(why))
    return bare.failed
  end
  r.io.out("removed " .. home)
  return bare.ok
end

local function policy(r: Run, got: Flags.Parsed): integer
  if got.words[1] == "clear-home" and #got.words == 1 then return clear_home(r) end
  if #got.words > 0 then
    r.complain("policy: takes no words but clear-home; " .. Flags.usage(Verb, "cosmic agent", { "policy" }))
    return bare.refused
  end
  local p, why = policy_of(r, got, cwd(r))
  if p == nil then
    if why ~= "" then
      r.complain("policy: " .. why)
      return bare.refused
    end
    r.io.out("--sandbox off: no sandbox; the tools have your user's rights")
    return bare.ok
  end
  local merged, merged_why = Sandbox.union(p)
  if merged == nil then
    r.complain("policy: " .. tostring(merged_why))
    return bare.failed
  end
  -- The grants below hold Host.bash; without --commands the worker runs no program, however much x they give.
  if got.set["--commands"] == true then
    r.io.out("programs: Host.bash runs those the grants below let it run (x)")
  elseif not Sandbox.on_macos() then
    r.io.out("programs: none run without --commands: the sandbox lets no file but cosmic's own run, " ..
        "whatever x the grants below give")
  else
    r.io.out("programs: none run by Host.bash without --commands, but on macOS a snippet may still run those the " ..
        "grants below let it run (x)")
  end
  for _, line in ipairs(Policy.describe(merged, sandbox_home(r))) do
    r.io.out(line)
  end
  return bare.ok
end

--- `cosmic agent worker`: the process the `run` tool sends its snippets to ([`cmd.cosmic.agent_worker`]), required here
--- alone, since it brings the checker.
local function worker(r: Run, got: Flags.Parsed): integer
  local modules, why = modules_of(got)
  if modules == nil and why ~= "" then
    r.complain("worker: " .. why)
    return bare.refused
  end
  return require("cmd.cosmic.agent_worker").main(modules)
end

--- The subcommands that run a session, which run held ([`held`]).
local SESSIONS <const>: {string: boolean} = { ask = true, chat = true, resume = true, rpc = true }

--- How often a held run looks for its child's end and a signal to pass on.
local HELD_POLL_NS <const> = 20 * 1000000

--- `url`'s host and port as a connect target, or nil where it names neither.
local function target_of(url: string): string?
  local parts, _ = Url.parse(url)
  if parts == nil or parts.host == "" then return nil end
  local port = parts.port or (if parts.scheme == "http" then 80 else 443 end)
  local host = if parts.host:find(":", 1, true) then "[" .. parts.host .. "]" else parts.host end
  return host .. ":" .. tostring(port)
end

--- The variables the relay of a `connect` sets for its program, which
--- the session reaches the network by.
local RELAY_SETS <const>: {string: boolean} = {
  ALL_PROXY = true, HTTPS_PROXY = true, HTTP_PROXY = true, NODE_USE_ENV_PROXY = true, NO_PROXY = true,
  all_proxy = true, http_proxy = true, https_proxy = true, no_proxy = true,
}

--- What holds a session: its policy, or why there is none and whether
--- the session then runs unheld rather than refused.
local record Holding
  policy?: Sandbox.Policy
  why: string
  unheld: boolean
end

--- The session's own policy ([`Policy.session`]) for `got` in `here`. It
--- runs unheld under --sandbox off, with an MCP server whose config runs
--- it unsandboxed, and where the run itself refuses its options (which it
--- then says why); it is refused where a part of the policy cannot be had.
local function session_policy(r: Run, got: Flags.Parsed, here: string): Holding
  local tools, _ = policy_of(r, got, here)
  if tools == nil then return { why = "", unheld = true } end
  local servers, _ = mcp_servers(r, got)
  if servers == nil then return { why = "", unheld = true } end
  local connect: mut {string} = {}
  local api = target_of(r.io.env("ANTHROPIC_BASE_URL") or "https://api.anthropic.com")
  if api ~= nil then connect[#connect + 1] = api end
  -- OpenRouter's too, where it is asked for or its key is set.
  local wanted = got.values["--provider"] or r.io.env("COSMIC_AGENT_PROVIDER")
  local routed = wanted == "openrouter" or (got.values["--model"] or ""):find("/", 1, true) ~= nil or
    (r.io.env("OPENROUTER_API_KEY") or "") ~= ""
  if routed then
    local via = target_of(OpenRouter.base_url(r.io.env))
    if via ~= nil then connect[#connect + 1] = via end
  end
  for _, target in ipairs(AgentGithub.reaches(r.io.env)) do
    connect[#connect + 1] = target
  end
  local held_servers: mut {Sandbox.Policy} = {}
  for _, server in ipairs(servers) do
    local url, server_policy = server.url, server.policy
    if url ~= nil then
      local reached = target_of(url)
      if reached ~= nil then connect[#connect + 1] = reached end
    elseif server_policy ~= nil then
      held_servers[#held_servers + 1] = server_policy
    else
      return { why = "the MCP server " .. server.name .. " runs unsandboxed, with the agent's rights", unheld = true }
    end
  end
  local keeps: mut {string} = {}
  local data, data_why = Fs.data_dir("cosmic", { environment = r.environment })
  if data == nil then
    return { why = "no data directory: " .. tostring(data_why), unheld = false }
  end
  local cache, cache_why = Fs.cache_dir("agent", { environment = r.environment })
  if cache == nil then
    return { why = "no cache directory: " .. tostring(cache_why), unheld = false }
  end
  for _, dir in ipairs({ data .. "/agent", cache }) do
    local made, made_why = Fs.mkdirs(dir, 0x1c0)
    if not made then return { why = dir .. ": " .. tostring(made_why), unheld = false } end
    keeps[#keeps + 1] = dir
  end
  -- Each file by its real path, which the root binds; the identity
  -- token's by its directory, where a token renamed over the old one (a
  -- projected one is a link into a directory swapped whole) is still read
  -- anew at each exchange.
  local named: mut {string} = { got.values["--mcp"] or mcp_config(r), r.io.env("SSL_CERT_FILE") or "",
    r.io.env("GITHUB_APP_KEY_FILE") or "" }
  for _, context in ipairs(Prompt.contexts(here)) do
    named[#named + 1] = context.path
  end
  local token = r.io.env("ANTHROPIC_IDENTITY_TOKEN_FILE") or ""
  if token ~= "" then
    named[#named + 1] = Fs.dirname(if token:sub(1, 1) == "/" then token else here .. "/" .. token end)
  end
  local reads: mut {string} = {}
  for _, file in ipairs(named) do
    if file ~= "" then
      local real, _ = Fs.absolute(if file:sub(1, 1) == "/" then file else here .. "/" .. file end)
      if real ~= nil then
        local status, _ = Fs.status(real)
        if status ~= nil and status.exists then reads[#reads + 1] = real end
      end
    end
  end
  local env: mut {string} = {}
  for name, _ in pairs(Env.all()) do
    if RELAY_SETS[name] ~= true and name ~= "COSMIC_AGENT_HELD" then env[#env + 1] = name end
  end
  table.sort(env)
  local held_to, why = Policy.session(tools, { keeps = keeps, reads = reads, connect = connect, env = env,
    servers = held_servers })
  return { policy = held_to, why = why, unheld = false }
end

--- Whether this process's descriptor `fd` may be handed as it is to a
--- child that promises nest: not a regular file opened for less than
--- reading and writing, which the child could open again for more
--- through /proc/self/fd ([`Child.start`] refuses one).
local function handable(fd: integer): boolean
  local st, _ = sys.fstat(fd)
  if st == nil or st.kind ~= "file" then return true end
  local info, _ = Fs.read("/proc/self/fdinfo/" .. tostring(fd))
  local flags = if info ~= nil then info:match("flags:%s*(%d+)") else nil end
  local mode = if flags ~= nil then (math.tointeger(tonumber(flags, 8)) or 0) & 3 else 0 end
  return mode == 2
end

--- The chunk a pump runs: it copies its standard input to its standard
--- output, to the end of the input or until the output is gone.
local PUMP <const> = 'local Stream = require("cosmic.stream") ' ..
  'local _, _ = Stream.copy(Stream.from_fd(0), Stream.to_fd(1))'

--- A FIFO at `path`, made and opened at both ends, each blocking: its
--- reader and its writer, or nil and why.
local function fifo(path: string): {integer}?, string
  local made, make_why = sys.mkfifo(path, 0x180)
  if not made then return nil, path .. ": " .. tostring(make_why) end
  -- The writer opens at once only where a reader is open, and the reader
  -- does without blocking only where it is told not to: the first reader
  -- holds the FIFO open while the two blocking ends are opened.
  local first, first_why = sys.open(path, sys.O_RDONLY | sys.O_NONBLOCK, 0)
  if first == nil then return nil, path .. ": " .. tostring(first_why) end
  local writer, writer_why = sys.open(path, sys.O_WRONLY, 0)
  local reader, reader_why: integer?, string = nil, ""
  if writer ~= nil then reader, reader_why = sys.open(path, sys.O_RDONLY, 0) end
  local _, _ = sys.close(first)
  if writer == nil then return nil, path .. ": " .. tostring(writer_why) end
  if reader == nil then
    local _, _ = sys.close(writer)
    return nil, path .. ": " .. tostring(reader_why)
  end
  return { reader, writer }, ""
end

--- The plumbing of a held run: what its child is given for each of its
--- standard streams, the pumps that copy between a FIFO and a stream that
--- a child that nests may not hold, and the ends this process keeps until
--- the child has ended.
local record Plumbing
  streams: mut {integer: integer}
  pumps: mut {Child.Handle}
  kept: mut {integer}
end

--- Ends `plumbing`'s pumps' input, so they finish, and waits for them.
local function unplumb(plumbing: Plumbing)
  for _, fd in ipairs(plumbing.kept) do
    local _, _ = sys.close(fd)
  end
  for _, pump in ipairs(plumbing.pumps) do
    local _, _ = pump:wait()
  end
end

--- The plumbing of a held run of `program`: each standard stream that
--- is a file open for reading or writing alone ([`handable`]) goes
--- through a FIFO in `dir`, a pump of this program copying it; the rest,
--- terminals among them, are the child's as they are. Nil and why where
--- a pump cannot start.
local function plumbed(program: string, dir: string): Plumbing?, string
  local plumbing: Plumbing = { streams = {}, pumps = {}, kept = {} }
  for number = 0, 2 do
    if not handable(number) then
      local ends, why = fifo(dir .. "/" .. tostring(number))
      if ends == nil then
        unplumb(plumbing)
        return nil, why
      end
      local reader, writer = assert(ends[1]), assert(ends[2])
      local inward = number == 0
      local pump, pump_why = Child.start({ program, "-e", PUMP }, { timeout_ns = Child.FOREVER,
        stdin = if inward then 0 else reader end, stdout = if inward then writer else number end })
      -- The pump holds its end now: this process keeps the child's own
      -- until the child has it, and closes the pump's, so the pump of
      -- standard input ends the FIFO when it is done, and the child's
      -- writes fail once the pump of an output is gone.
      local _, _ = sys.close(if inward then writer else reader end)
      local child_end = if inward then reader else writer end
      plumbing.kept[#plumbing.kept + 1] = child_end
      if pump == nil then
        unplumb(plumbing)
        return nil, "a pump of standard stream " .. tostring(number) .. ": " .. tostring(pump_why)
      end
      plumbing.pumps[#plumbing.pumps + 1] = pump
      plumbing.streams[number] = child_end
    end
  end
  return plumbing, ""
end

--- Runs `argv`, a session's command line, again in a child held to the
--- session's own policy: its exit code, or nil where the session runs
--- here (held already, or on macOS, which has no nest). A terminal among
--- the standard streams is relayed through a pty of the child's own
--- ([`cosmic.sandbox.term_relay`]), which passes SIGINT and SIGTERM on; else this
--- passes them on itself. Where the session cannot be held it runs
--- unheld for --sandbox off and an MCP server that runs unsandboxed
--- (saying why for the server), and is refused otherwise.
local function held(r: Run, got: Flags.Parsed, argv: {string}): integer?
  if r.io.env("COSMIC_AGENT_HELD") == "1" or Sandbox.on_macos() then return nil end
  local here = cwd(r)
  local holding = session_policy(r, got, here)
  local held_to = holding.policy
  if held_to == nil then
    if holding.unheld then
      if holding.why ~= "" then r.complain("the session runs unheld: " .. holding.why) end
      return nil
    end
    r.complain("the session's sandbox: " .. holding.why)
    return bare.refused
  end
  local program, missing = Proc.executable()
  if program == nil then
    r.complain("the session's sandbox: this program: " .. tostring(missing))
    return bare.refused
  end
  local dir, dir_why = Fs.mkdtemp("agent-held-")
  if dir == nil then
    r.complain("the session's sandbox: " .. tostring(dir_why))
    return bare.refused
  end
  local plumbing, plumb_why = plumbed(program, dir)
  local _, _ = Fs.remove_tree(dir)
  if plumbing == nil then
    r.complain("the session's sandbox: " .. plumb_why)
    return bare.refused
  end
  local command: {string} = { program, table.unpack(argv) }
  local options: Child.Options = { policy = held_to, cwd = here, timeout_ns = Child.FOREVER,
    stdin = plumbing.streams[0], stdout = plumbing.streams[1], stderr = plumbing.streams[2] }
  local code = 1
  if sys.isatty(0) or sys.isatty(1) or sys.isatty(2) then
    local result, trouble = TermRelay.run(command, options)
    unplumb(plumbing)
    if result == nil then
      r.complain("the session's sandbox: " .. trouble)
      return bare.refused
    end
    return result.code or (128 + (result.signal or 0))
  end
  local guard, _ = Signal.guard()
  local handle, trouble = Child.start(command, options)
  if handle == nil then
    if guard ~= nil then local _, _ = guard:close() end
    unplumb(plumbing)
    r.complain("the session's sandbox: " .. tostring(trouble))
    return bare.refused
  end
  while true do
    local state, wait_trouble = handle:try_wait()
    if state == nil then
      r.complain("the session: " .. tostring(wait_trouble))
      local _, _ = handle:close()
      break
    end
    local result = state.result
    if state.finished and result ~= nil then
      code = result.code or (128 + (result.signal or 0))
      break
    end
    local taken = if guard ~= nil then guard:take() else 0 end
    if taken ~= 0 then local _, _ = handle:stop(taken) end
    local _, _ = sys.nanosleep(HELD_POLL_NS)
  end
  if guard ~= nil then local _, _ = guard:release() end
  unplumb(plumbing)
  return code
end

--- `serve`: the page of one rpc session ([`cmd.cosmic.agent_serve`]). The session is
--- the `rpc` of this command line without `--port`, run as a child, so it is held
--- to the sandbox the line names, as any rpc is.
local function serve(r: Run, got: Flags.Parsed, argv: {string}): integer
  if #got.words > 0 then
    r.complain("serve: takes no words; " .. Flags.usage(Verb, "cosmic agent", { "serve" }))
    return bare.refused
  end
  local port = got.integers["--port"] or 8765
  local program, missing = Proc.executable()
  if program == nil then
    r.complain("serve: this program: " .. tostring(missing))
    return bare.refused
  end
  local command: mut {string} = { program, "agent", "rpc" }
  local i = 3
  while i <= #argv do
    local word = argv[i] or ""
    i = i + 1
    if word == "--port" then
      i = i + 1
    elseif word:sub(1, 7) ~= "--port=" then
      command[#command + 1] = word
    end
  end
  return require("cmd.cosmic.agent_serve").main(command, port, r.complain)
end

--- `path` by its real name, where only some of it is there: its nearest
--- ancestor that is there by its real name, and the rest as written, so
--- a link on the way (macOS's /var) names what it leads to.
local function real_of(path: string): string
  local rest = ""
  local at = path
  while true do
    local real, _ = Fs.absolute(at)
    if real ~= nil then return real .. rest end
    local up = Fs.dirname(at)
    if up == at then return path end
    rest = "/" .. Fs.basename(at) .. rest
    at = up
  end
end

--- The empty .git a run of `sub` holds in its working directory under
--- --sandbox write ([`Policy.hold_git`]), for the whole run, so its end
--- can take it away: held by the outermost process alone (not the held
--- session it starts, nor a worker), and by a bare `policy` too, which
--- prints the cap on it. Nil and "" where none is wanted or there is no
--- data directory to lock in; nil and why where its lock cannot be had,
--- which refuses the run:
--- a .git made without the lock could be taken away by another run's end
--- while this one's snippets still need its name held.
local function hold_git(r: Run, sub: string, got: Flags.Parsed): Policy.Held?, string
  if SESSIONS[sub] ~= true and (sub ~= "policy" or #got.words > 0) then return nil, "" end
  if r.io.env("COSMIC_AGENT_HELD") == "1" or (got.values["--sandbox"] or "write") ~= "write" then
    return nil, ""
  end
  -- No data directory to lock in, or one the working directory holds,
  -- which Policy.of refuses: nothing is made, the run says why where it
  -- needs one, and `policy` shows what Policy.of alone holds.
  local named, _ = Fs.data_dir("cosmic", { environment = r.environment, make = false })
  if named == nil or Fs.within(real_of(named), cwd(r)) then return nil, "" end
  local data, _ = Fs.data_dir("cosmic", { environment = r.environment })
  if data == nil then return nil, "" end
  local locks = data .. "/agent"
  local made, _ = Fs.mkdirs(locks, 0x1c0)
  if not made then return nil, "" end
  return Policy.hold_git(cwd(r), locks)
end

local SUBCOMMANDS <const>: {string: function(Run, Flags.Parsed): integer} = {
  ask = ask, chat = chat, resume = resume, rpc = rpc, sessions = sessions, show = show, prompt = prompt, policy = policy,
  worker = worker,
}

--- `cosmic agent <subcommand> ...`: runs it and returns the exit code:
--- 0 ok, 1 a turn that failed or a database it could not open, 2 a
--- command line it refuses or a session it cannot start.
--- @param argv the command line, `agent` at slot 1
--- @param io where it reads and writes; the process's own when nil
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  local complain = bare.complainer("agent", to.err)
  local sub = argv[2]
  local described = if sub == nil then nil else subcommands[sub] end
  if sub == nil or described == nil then
    complain((if sub == nil then "name ask, chat, resume, rpc, serve, sessions, show, prompt, policy or worker" else
      "no such command: " .. sub end) .. "; " .. Flags.usage(Verb, "cosmic agent"))
    return bare.refused
  end
  local got, trouble = Flags.parse(argv, 3, described.spec or {})
  if got == nil then
    complain(sub .. ": " .. trouble .. "; " .. Flags.usage(Verb, "cosmic agent", { sub }))
    return bare.refused
  end
  local parsed: Flags.Parsed = got
  local environment: mut {string: string} = {}
  for _, name in ipairs({ "HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME" }) do
    local value = to.env(name)
    if value ~= nil then environment[name] = value end
  end
  local r: Run = { io = to, complain = complain, environment = environment }
  if sub == "serve" then return serve(r, parsed, argv) end
  local git, git_why = hold_git(r, sub, parsed)
  if git == nil and git_why ~= "" then
    complain(sub .. ": the empty .git the sandbox holds: " .. git_why)
    return bare.refused
  end
  -- Let go even where the run raises, so its .git does not wait for a later run's end.
  local ran, code = pcall(function(): integer
    if SESSIONS[sub] == true and io == nil then
      local held_code = held(r, parsed, argv)
      if held_code ~= nil then return held_code end
    end
    return assert(SUBCOMMANDS[sub])(r, parsed)
  end)
  if git ~= nil then Policy.release_git(git) end
  if ran and code is integer then return code end
  error(code, 0)
end

--- The `agent` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no
--- tree, so it is never stale-checked.
verb.spec = {
  name = "agent",
  guide = "more quick tools",
  tests = { "cmd.cosmic.agent_test", "cmd.cosmic.agent_held_test", "cmd.cosmic.agent_serve_test" },
  run = function(argv: {string}): integer return verb.run(argv) end,
  bare = true,
  takes = "ask, chat, resume, rpc, serve, sessions, show, prompt, policy or worker, and its options",
  exits = "`agent` prints the model's words or its events, and nothing after; it exits 0 when it did what was asked, 1 when an ask or resume turn failed or the sessions database could not be opened, 2 when it refuses its command line or cannot start a session.",
  passthrough = "its output is the model's words, so its exit status is the verdict (cmd/cosmic/agent_test.tl)",
}

return verb
