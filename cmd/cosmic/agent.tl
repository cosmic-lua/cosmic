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
--- finishes the turn a run left unfinished. `rpc` runs one session for
--- another program, and `serve` shows one as a web page. ask, chat, rpc
--- and serve start a session: `--continue` goes on with the newest one
--- here instead, `--session` with any, and `--fork` in a copy of one. `sessions` lists the newest sessions in the working
--- directory, `prompt` prints what the model reads before a prompt (the
--- system prompt, then the working directory and the MCP servers, which
--- follow it past its cache mark, then the run tool's description), and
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
--- server that runs unsandboxed, or that is reached at a socket, too, and
--- says so on standard error. A host that cannot hold it (no user namespaces) refuses the session.
---
--- The turn's answer goes to standard output. Each tool call, and what
--- the model says on the way, go to standard error. `ask --json` and `rpc` print events instead, one JSON
--- object a line, each after what it tells of is kept (but a delta):
---
---     {"type":"session","id":7}            the session (rpc adds
---                                          "unfinished", true or false,
---                                          and "model", which answers)
---     {"type":"message","message":{...},"at":"...","model":"..."}
---                                          a message joined the
---                                          conversation, as the API
---                                          takes it: a prompt, a reply,
---                                          or tool results; when it came,
---                                          and the model of a reply
---     {"type":"clear","at":"..."}          the agent began anew: it
---                                          reads nothing from before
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
---                                          "warm":true kept the cache,
---                                          "summary":true summed up the
---                                          conversation: neither a turn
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
---                                          (a prompt and a follow_up may
---                                          carry "attachments", a list of
---                                          images and sounds, each a
---                                          file's bytes in base64, and
---                                          "model", a name that --model
---                                          takes: it answers from then on,
---                                          as a model event says)
---     {"type":"abort"}                     stops the turn, a tool or a
---                                          reply where it is, as SIGINT
---                                          does; the words so far stay
---     {"type":"resume"}                    finishes an unfinished turn
---     {"type":"clear"}                     begins anew in this session,
---                                          after the turn, as a clear
---                                          event says; all stays kept
---     {"type":"history"}                   tells the messages so far, each
---                                          a message or a clear event
---                                          with "past":true, then how many:
---                                          {"type":"history","messages":4}
---
--- Between turns, steer and follow_up run as prompts.
---
--- Like `cosmic json` it prints no summary: its standard output is the
--- model's words, or the events. Exit 0 is ok, 1 an ask or resume turn
--- that was stopped or spent its budget, 2 a command line it refuses, 5 a
--- turn that failed, a session it cannot start (no credential, no such
--- session) or output that was lost. chat and rpc go on past a failed turn, and say why on standard
--- error or in its end event. Complaints go to
--- standard error as `cosmic: agent: ...`. Its `spec`
--- (cmd/cosmic/verb_spec.tl) is `bare`.

local Agent = require("cosmic.agent")
local AgentGithub = require("cosmic.agent.github")
local Ask = require("cmd.cosmic.agent_ask")
local Auto = require("cmd.cosmic.agent_auto")
local AgentGrant = require("cmd.cosmic.agent_grant")
local AgentMcp = require("cosmic.agent.mcp")
local Anthropic = require("cosmic.agent.anthropic")
local Auth = require("cosmic.agent.auth")
local Http = require("cosmic.http")
local Model = require("cmd.cosmic.agent_model")
local Named = require("cmd.cosmic.agent_named")
local Attachment = require("cosmic.agent.attachment")
local Image = require("cosmic.image")
local Ip = require("internal.cosmic.ip")
local Judge = require("cosmic.agent.judge")
local KeyWords = require("cmd.cosmic.agent_key_words")
local Keys = require("cosmic.agent.keys")
local OpenAI = require("cosmic.agent.openai")
local Oauth = require("cosmic.oauth")
local GithubSignIn = require("cosmic.agent.github_sign_in")
local OpenRouterSignIn = require("cosmic.agent.openrouter_sign_in")
local OpenRouter = require("cosmic.agent.openrouter")
local Provider = require("cosmic.agent.provider")
local Child = require("cosmic.child")
local Codec = require("cosmic.codec")
local Verb = require("cmd.cosmic.help.agent")
local Choice = require("cosmic.agent.choice")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Grant = require("cosmic.relay.grant")
local sys = require("cosmic.sys")
local Hash = require("cosmic.hash")
local Worker = require("cosmic.agent.worker")
local Git = require("cosmic.git")
local Json = require("cosmic.json")
local Number = require("cosmic.number")
local String = require("cosmic.string")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Policy = require("cosmic.agent.policy")
local Proc = require("cosmic.proc")
local Prompt = require("cosmic.agent.prompt")
local Sandbox = require("cosmic.sandbox")
local Sessions = require("cosmic.agent.sessions")
local Show = require("cosmic.agent.show")
local Stream = require("cosmic.stream")
local Signal = require("cosmic.signal")
local Sqlite = require("cosmic.sqlite")
local Time = require("cosmic.time")
local TerminalText = require("internal.build.terminal_text")
local Tools = require("cosmic.agent.tools")
local Url = require("cosmic.url")
local HeldRun = require("cosmic.sandbox.held_run")
local bare = require("internal.build.bare")
local logger = require("internal.build.logger")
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
  record Io is bare.Io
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
    --- Holds SIGHUP, SIGINT and SIGTERM while a turn runs ([`Signal.guard`]).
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

-- What standard input holds past the last line read: `pending`, then the chunks of `unended`, none of which holds a
-- newline, nor does `pending` while there is one. A line of many megabytes (an rpc prompt with images) is so joined
-- once, not at each chunk.
local pending = ""
local unended: mut {string} = {}

--- Joins `unended` to `pending`.
local function join_pending()
  if #unended == 0 then return end
  pending = pending .. table.concat(unended)
  unended = {}
end

-- How long a turn waits for the rest of a line that has begun, in all. Each byte that comes earns a microsecond back,
-- so an upload of 1 MB a second or more is waited for to its end, and a client that stops, or trickles, holds a turn
-- for about half a second a line. One call reads for no longer than that either, so that signals and the tool that
-- asks meanwhile are heeded.
local LINE_WAIT_NS <const> = Clock.ms(500)
local BYTE_EARNS_NS <const> = 1000
-- What is left of LINE_WAIT_NS for the line begun.
local line_wait_ns = LINE_WAIT_NS

--- Reads what standard input has, waiting for it: false at its end.
local function take_chunk(): boolean
  local chunk, _ = Fs.stdin:read(64 * 1024)
  if chunk == nil or chunk == false then return false end
  unended[#unended + 1] = chunk
  line_wait_ns = math.min(LINE_WAIT_NS, line_wait_ns + #chunk * BYTE_EARNS_NS)
  if chunk:find("\n", 1, true) ~= nil then join_pending() end
  return true
end

--- The whole line `pending` begins with, taken from it, or nil.
local function take_line(): string?
  local nl = pending:find("\n", 1, true)
  if nl == nil then return nil end
  local line = pending:sub(1, nl - 1)
  pending = pending:sub(nl + 1)
  line_wait_ns = LINE_WAIT_NS
  return line
end

local function read_line(prompt: string): string?
  if Proc.tty(Fs.stdin.fd) then local _, _ = Fs.stdout:write(prompt) end
  while true do
    local line = take_line()
    if line ~= nil then return line end
    -- The other tasks of a chat that asks go on meanwhile.
    if Poll.in_task() then local _, _ = Poll.readable(Fs.stdin.fd) end
    if not take_chunk() then
      join_pending()
      if pending == "" then return nil end
      local last = pending
      pending = ""
      return last
    end
  end
end

local function wait(ns: integer): boolean
  local deadline = Clock.now_ns() + ns
  while pending:find("\n", 1, true) == nil do
    local left = deadline - Clock.now_ns()
    if left <= 0 then return false end
    local ready, _ = Poll.readable(Fs.stdin.fd, left)
    if not ready then return false end
    -- The end is for read_line to see.
    if not take_chunk() then return true end
  end
  return true
end

--- A line that has begun is read to its end while it keeps coming (LINE_WAIT_NS): a pipe holds 64 KiB, so a line of
--- many megabytes would otherwise take a step of the turn for each, with an abort behind it unread. The wait holds the
--- thread, and yields to no other task: a tool's calls ask here too, and of two tasks woken by one chunk the second
--- would block in its read.
local function typed(): string?
  local last = Clock.monotonic_ns() + LINE_WAIT_NS
  while true do
    local line = take_line()
    if line ~= nil then return line end
    local begun = pending ~= "" or #unended > 0
    local before = Clock.monotonic_ns()
    if before >= last then return nil end
    local most = if begun then math.max(0, math.min(line_wait_ns, last - before)) else 0 end
    local ready, _ = sys.poll({ Fs.stdin.fd }, { sys.POLLIN }, most // Clock.ms(1))
    if begun then line_wait_ns = line_wait_ns - (Clock.monotonic_ns() - before) end
    if ready == nil or (ready[1] or 0) == 0 or not take_chunk() then return nil end
  end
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
  if text == nil then return nil, tostring(why) end
  return text, ""
end

local standard: verb.Io = {
  out = logger.out,
  err = bare.err,
  read_line = read_line,
  wait = wait,
  read_all = read_all,
  typed = typed,
  hold = hold,
  tty = function(): boolean return Proc.tty(Fs.stdin.fd) end,
  env = Env.get,
}

--- Writes `line` and its newline to standard output. A lost write does not stop the turn, whose tools may be at work;
--- the run's exit status says it ([`logger.verdict`]).
local function say(io: verb.Io, line: string)
  local _, _ = io.out(line .. "\n")
end

--- [`say`] on `io`, for [`Show`], which writes a line at a time.
local function liner(io: verb.Io): function(line: string)
  return function(line: string) say(io, line) end
end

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

--- The requests of a session for paths, over all the starts of one run.
local record Openings
  --- What asks the person; nil where nobody is at the terminal.
  asker?: Ask.Asker
  --- The judge, with what it refused so far.
  mut judged?: Auto.Judged
  --- The first command line, and the grants of what was opened since.
  first: {string}
  mut opened: mut {string}
  --- Why each was refused since the person last wrote, by the grant, and how many requests that were.
  mut refused: mut {string: string}
  mut refusals: integer
  --- How many messages the person had written then.
  mut said: integer
end

--- What a held session that was granted a path goes on with, started again.
local record Again
  --- The command line: the one before, with one more `--grant` for each path.
  argv: {string}
  --- The new grants, for where the session does not start with them: none where it goes on without.
  granted: {string}
  --- The session.
  id: integer
  --- Whether auto mode is on.
  auto: boolean
  openings: Openings
  --- Whether the session came as far as to say its id.
  mut started: boolean
end

--- The status a held session ends with to be started again, where it was granted a path: its starter alone sees it.
local AGAIN <const> = 86

--- One run of the verb: its io, and what it read of the environment.
local record Run
  io: verb.Io
  complain: function(line: string)
  --- The variables Fs.data_dir and Fs.cache_dir read.
  environment: {string: string}
  --- Whether it is the `chat` subcommand.
  chats: boolean
  --- Whether its session can be started again with one more path open to it ([`cmd.cosmic.agent_grant`]): one that reads
  --- no more of a pipe, which the next start would not get.
  opens: boolean
  --- What the starter goes on with, where it starts the session again.
  from?: Again
  --- What it is to go on with, once its session was granted a path.
  mut again?: Again
  --- The session to go on with, in a session that was started again.
  mut again_id?: integer
  --- On macOS: what finds the processes the run's commands and sandboxed
  --- MCP servers started, named in each policy ([`Sandbox.mark`]), so the
  --- run's end ends them.
  mut mark?: string
  --- The file, named as `mark` is, that says the mark is not done with, and
  --- the descriptor that holds it locked while the run lives, so another
  --- run tells a live run's mark from one left behind.
  mut mark_file?: string
  mut mark_lock?: integer
  --- The questions a chat asks itself, where its session runs unheld ([`Ask`]).
  mut asker?: Ask.Asker
  --- Whether auto mode is on, once `/auto` said it; nil where `--auto` alone says it.
  mut auto?: boolean
  --- Tells the starter of a held session that auto mode is on or off.
  mut tell_auto?: function(on: boolean)
  --- In a held session: what it says to its starter by, and hears.
  mut starter?: Auto.Held
  --- What the judge answered since the last call.
  mut notes?: function(): {Auto.Note}
  --- Where the session runs unheld: the session, once it is there.
  mut judged?: Agent.Session
end

--- Whether the run is a chat that asks about each host its commands are refused ([`Ask`]): one on a terminal, whose
--- tools are held and not given the network whole.
local function asks(r: Run, got: Flags.Parsed): boolean
  return r.chats and r.io.tty() and got.values["--sandbox"] ~= "off" and got.set["--network"] ~= true
end

--- Whether a judge says, in the person's place, if a command may connect to a host that no grant names ([`Auto`]).
local function judges(got: Flags.Parsed): boolean
  return got.set["--auto"] == true
end

--- Whether auto mode is on now: `/auto` turns it on and off in a chat.
local function auto_on(r: Run, got: Flags.Parsed): boolean
  local said = r.auto
  return if said ~= nil then said else judges(got) end
end

--- Whether something answers for a host that a command is refused: the person, a judge, or both.
local function answers(r: Run, got: Flags.Parsed): boolean
  return asks(r, got) or judges(got)
end

--- Whether a snippet may ask to have a path opened: somebody answers, and the session can start again.
local function opens(r: Run, got: Flags.Parsed): boolean
  return r.opens and answers(r, got) and got.values["--sandbox"] ~= "off"
end

--- The working directory.
local function cwd(r: Run): string
  local here, _ = Fs.absolute(".")
  return here or r.io.env("PWD") or "."
end

--- Where the sessions database lies, or nil and why.
local function store_path(r: Run): (string) | (nil, Failure)
  local dir, why = Fs.data_dir("cosmic", { environment = r.environment })
  if dir == nil then return nil, Failure.within(why, "no data directory") end
  return dir .. "/agent/sessions.db"
end

--- The sessions database, or nil and why.
local function store(r: Run): (Sqlite.Handle) | (nil, Failure)
  local path, why = store_path(r)
  if path == nil then return nil, why end
  return Sessions.open(path)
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

--- The user's own cosmic cache directory, there or not; nil where there is none.
local function cosmic_cache(r: Run): string?
  local cache, _ = Fs.cache_dir("agent", { environment = r.environment, make = false })
  return if cache ~= nil then Fs.dirname(cache) else nil end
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

--- The variable that names the providers whose key was kept, and not set by the user: a session held is told it.
local KEPT <const> = "COSMIC_AGENT_KEPT"

--- The variable that names the model chosen with `cosmic agent model` ([`with_chosen`]): a session held is told it.
local CHOSEN <const> = "COSMIC_AGENT_CHOSEN"

--- The variable that tells a held session that it was started again: its id, and whether auto mode is on.
local GOES_ON <const> = "COSMIC_AGENT_GOES_ON"

--- What the starter sets it to: empty for a session it starts first.
local function goes_on(r: Run): string
  local from = r.from
  return if from == nil then "" else tostring(from.id) .. (if from.auto then " on" else " off" end) end
end

--- `path` by its real name, where only some of it is there: its nearest
--- ancestor that is there by its real name, and the rest as written, so
--- a link on the way (macOS's /var) names what it leads to.
local function by_real_name(path: string): string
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

--- What the tools may not reach, which no PATH entry and no grant may give: cosmic's data and cache directories, and
--- the directories of the MCP config, the default and `named`, the file of the kept keys, and those of the secrets that
--- the environment names.
local function kept_out(r: Run, named?: string): {string}
  local out: mut {string} = {}
  local data, _ = Fs.data_dir("cosmic", { environment = r.environment, make = false })
  if data ~= nil then out[#out + 1] = data end
  local cache = cosmic_cache(r)
  if cache ~= nil then out[#out + 1] = cache end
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
  -- The kept keys lie beside the default config, and may be a link to elsewhere too.
  local keys = Keys.path(r.io.env)
  local real_keys, _ = Fs.absolute(keys or "")
  if keys ~= nil and real_keys ~= nil then out[#out + 1] = real_keys end
  -- The files of the secrets that the environment names, so that no grant that is asked for opens one. One in the
  -- working directory is the tools' already.
  local here = cwd(r)
  for _, name in ipairs({ "GITHUB_APP_KEY_FILE", "ANTHROPIC_IDENTITY_TOKEN_FILE" }) do
    local file = r.io.env(name) or ""
    if file ~= "" then
      local real = by_real_name(if file:sub(1, 1) == "/" then file else here .. "/" .. file end)
      if not Fs.within(real, here) then out[#out + 1] = real end
    end
  end
  return out
end

--- The grant `text` of a --grant names, `~` as the home and its path absolute,
--- its links not followed: [`Policy.of`] does, and refuses a planted one.
local function grant_of(r: Run, text: string, here: string): Sandbox.Path
  local given = Sandbox.split_grant(text)
  local named = given.path
  if named == "~" or named:sub(1, 2) == "~/" then
    named = (r.io.env("HOME") or "") .. named:sub(2)
  end
  return { path = if named:sub(1, 1) == "/" then named else here .. "/" .. named end, letters = given.letters }
end

--- Who commits in `here`: what the environment, the config of a repository there or the person's own says, which the tools
--- do not read; nil where none does. A name or address that no variable holds, or that is no person's by its length, is
--- none.
local function committer(here: string): Git.Person?
  local person, _ = Git.author(here)
  if person == nil or #person.name + #person.email > 1000 or (person.name .. person.email):find("%c") ~= nil then
    return nil
  end
  return person
end

--- What the options of `got` ask of the tools' policy in `here`, or nil and why.
local function config_of(r: Run, got: Flags.Parsed, here: string): Policy.Config?, string
  local grants: mut {Sandbox.Path} = {}
  for _, given_grant in ipairs(got.all["--grant"] or {}) do
    local given = grant_of(r, given_grant, here)
    if given.letters:match("^[rwxc]+$") == nil then
      return nil, "--grant " .. given_grant .. ": the letters are of rwxc"
    end
    local there, there_why = Fs.absolute(given.path)
    if there == nil then return nil, "--grant " .. given_grant .. ": " .. tostring(there_why) end
    grants[#grants + 1] = given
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
  if judges(got) and (got.values["--sandbox"] == "off" or got.set["--network"] == true) then
    return nil, "--auto judges the hosts that the sandbox refuses, and " ..
      (if got.set["--network"] == true then "--network" else "--sandbox off" end) .. " refuses none: leave one of them out"
  end
  local executable, _ = Proc.executable()
  return { mode = got.values["--sandbox"] or "write", home = sandbox_home(r), seed = cosmic_cache(r),
    path = r.io.env("PATH"), user_home = r.io.env("HOME"), kept_out = kept_out(r, got.values["--mcp"]),
    network = got.set["--network"] == true, connect = connect, grants = grants,
    asks = answers(r, got), person = committer(here),
    cert_file = r.io.env("SSL_CERT_FILE"), executable = executable, mark = r.mark }, ""
end

--- The tools' policy in `here`: false for --sandbox off, or nil and why.
local function tools_policy(here: string, config: Policy.Config): (Sandbox.Policy | false) | (nil, Failure)
  if config.mode == "off" then return false end
  return Policy.of(here, config)
end

--- The policy the options of `got` ask for in `here`: false for
--- --sandbox off, or nil and why.
local function policy_of(r: Run, got: Flags.Parsed, here: string): (Sandbox.Policy | false) | (nil, Failure)
  local config, why = config_of(r, got, here)
  if config == nil then return nil, Failure.new(why) end
  return tools_policy(here, config)
end

--- Why a file that `got` or the environment names, for the agent itself to read, is not read, or "": a command may
--- have left the link that leads to it. The certificates are not among them ([`session_policy`]).
local function planted_file(r: Run, got: Flags.Parsed, here: string): string
  local named: {{string}} = { { "--run-text", got.values["--run-text"] or "" },
    if got.values["--mcp"] ~= nil then { "--mcp", got.values["--mcp"] or "" } else { "the MCP config", mcp_config(r) } end,
    { "GITHUB_APP_KEY_FILE", r.io.env("GITHUB_APP_KEY_FILE") or "" },
    -- Read where no key is given ([`Auth.from`]).
    { "ANTHROPIC_IDENTITY_TOKEN_FILE", if (r.io.env("ANTHROPIC_API_KEY") or "") == "" and
        (r.io.env("ANTHROPIC_AUTH_TOKEN") or "") == "" then r.io.env("ANTHROPIC_IDENTITY_TOKEN_FILE") or "" else "" end } }
  local config, _ = config_of(r, got, here)
  -- A config that is refused is told of where the policy is made.
  if config == nil then return "" end
  for _, entry in ipairs(named) do
    local what, file = entry[1] or "", entry[2] or ""
    if file ~= "" then
      local real, why = Policy.reach(here, config, file)
      -- One that is not there is told of where it is read.
      if real == nil and why.errno == 0 then
        return what .. " " .. file .. ": " .. why.message .. "; name its real path" ..
          (if what == "the MCP config" then " with --mcp" else "" end)
      end
    end
  end
  return ""
end

--- What the environment names and the tools of `got` are not given, a line each ([`Policy.left_out`]).
local function left_out(r: Run, got: Flags.Parsed): {string}
  local config, _ = config_of(r, got, cwd(r))
  -- A config that is refused is told of where the policy is made.
  return if config ~= nil then Policy.left_out(cwd(r), config) else {} end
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
local type Opened = {session: Agent.Session, lock: integer?, on: Backend}

--- Where a run sends its conversation, and how it signs.
local record Backend
  provider: Provider
  --- The model, as the provider names it.
  model: string
  sign: Auth.Sign
  --- The API's root.
  base: string
end

--- Why a session does not start, and the exit status that says it: 2 for a command line that is refused, 5 for what
--- is not the line's fault (no credential, a session in use).
local record Stop
  why: string
  code: integer
end

--- The providers there is a credential of, in the order one is picked in: those the user set in the environment, then
--- those whose key `cosmic agent key` kept ([`with_kept`]).
local function signed_in(r: Run): {string}
  local signed: {string: boolean} = { anthropic = Auth.from(r.io.env, "") ~= nil, openai = OpenAI.sign(r.io.env) ~= nil,
    openrouter = OpenRouter.sign(r.io.env) ~= nil }
  local kept = " " .. (r.io.env(KEPT) or "") .. " "
  local out: mut {string} = {}
  local later: mut {string} = {}
  for _, name in ipairs(Keys.PROVIDERS) do
    if signed[name] == true then
      local into = if kept:find(" " .. name .. " ", 1, true) ~= nil then later else out end
      into[#into + 1] = name
    end
  end
  return table.move(later, 1, #later, #out + 1, out)
end

--- `got` for a session that goes on with `model`, whatever its line named: by the provider that the name says, where it
--- says one. Where openai is named and its API has another root, a model may have any name, so the provider stays.
local function with_model(r: Run, got: Flags.Parsed, model: string): Flags.Parsed
  local values: mut {string: string} = {}
  for option, value in pairs(got.values) do
    values[option] = value
  end
  local of = Choice.provider(model)
  values["--model"] = nil
  local elsewhere = (got.values["--provider"] or r.io.env("COSMIC_AGENT_PROVIDER")) == "openai" and
    (r.io.env("OPENAI_BASE_URL") or "") ~= ""
  if of ~= nil and not elsewhere then values["--provider"] = of end
  return { ...got, values = values }
end

--- `got` as a line that names the model `name` with --model, whose provider is the name's own where it says one.
local function naming_model(r: Run, got: Flags.Parsed, name: string): Flags.Parsed
  local values: mut {string: string} = {}
  for option, value in pairs(with_model(r, got, name).values) do
    values[option] = value
  end
  values["--model"] = name
  return { ...got, values = values }
end

--- The backend `got` names: --provider, else COSMIC_AGENT_PROVIDER, else the provider the model's name says (`kept`, the
--- model a session used last, where --model is not given, or for a fresh session the one chosen with `cosmic agent
--- model`), else the first that a credential is set for. Nil and why where it cannot be had.
local function backend(r: Run, got: Flags.Parsed, kept?: string): (Backend) | (nil, Stop)
  local named = got.values["--provider"] or r.io.env("COSMIC_AGENT_PROVIDER")
  if named == "" then named = nil end
  local asked = got.values["--model"]
  local chose = ""
  local choice = if asked == nil and kept == nil then r.io.env(CHOSEN) else nil end
  -- A provider that is named and is not the choice's own leaves the choice out.
  if choice ~= nil and Choice.fits(choice, r.io.env, named) then
    asked, chose = choice, "; you chose " .. choice .. ", and cosmic agent model NAME chooses another"
  end
  local name = asked or kept
  if named ~= nil and named ~= "anthropic" and named ~= "openai" and named ~= "openrouter" then
    return nil, { why = "--provider is anthropic, openai or openrouter", code = bare.refused }
  end
  local of = if name ~= nil then Choice.provider(name) else nil end
  -- Behind another root, OpenAI's API may serve models by any name.
  local elsewhere = named == "openai" and (r.io.env("OPENAI_BASE_URL") or "") ~= ""
  if asked == nil and kept ~= nil and named ~= nil and of ~= nil and of ~= named and not elsewhere then
    return nil, { why = "the session's model " .. kept .. " is one of --provider " .. of .. ": use that, or name another " ..
        "with --model", code = bare.refused }
  end
  if asked == nil and kept ~= nil and named == nil and of == nil then
    return nil, { why = "the session's model " .. kept .. " does not say whose it is: name its provider with --provider",
      code = bare.refused }
  end
  local chosen = named or of or (if name == nil then signed_in(r)[1] else nil end) or "anthropic"
  if chosen == "openai" then
    local wanted = name or "sol"
    local base = OpenAI.base_url(r.io.env)
    local sign, sign_why = OpenAI.sign(r.io.env)
    if sign == nil then return nil, { why = tostring(sign_why) .. chose, code = bare.undone } end
    return { provider = OpenAI.provider, model = OpenAI.MODELS[wanted] or wanted, sign = sign, base = base }
  elseif chosen == "openrouter" then
    local wanted = name or OpenRouter.MODEL
    if wanted:find("/", 1, true) == nil then
      return nil, { why = "--model " .. wanted .. " is not an OpenRouter model: name it vendor/name, such as " ..
          "anthropic/claude-haiku-5.5 (https://openrouter.ai/models)" .. chose, code = bare.refused }
    end
    local base = OpenRouter.base_url(r.io.env)
    local sign, sign_why = OpenRouter.sign(r.io.env)
    if sign == nil then return nil, { why = tostring(sign_why) .. chose, code = bare.undone } end
    return { provider = OpenRouter.provider, model = wanted, sign = sign, base = base }
  end
  local model = name
  if asked ~= nil or kept == nil then
    local alias = asked or Agent.MODEL
    model = if alias == "opus" then Agent.MODELS.opus elseif alias == "sonnet" then Agent.MODELS.sonnet
      elseif alias == "haiku" then Agent.MODELS.haiku else nil end
    if model == nil then
      return nil, { why = "--model takes opus, sonnet or haiku, not " .. bare.shown(tostring(alias)) ..
          " (an OpenAI model is astra, sol, terra, luna or gpt-...; an OpenRouter one, vendor/name)" .. chose, code = bare.refused }
    end
  end
  local base = r.io.env("ANTHROPIC_BASE_URL") or "https://api.anthropic.com"
  local sign, sign_why = Auth.from(r.io.env, base)
  if sign == nil then
    return nil, { why = tostring(sign_why) .. "; or OPENAI_API_KEY or OPENROUTER_API_KEY; or keep a key with cosmic agent key" .. chose,
      code = bare.undone }
  end
  return { provider = Anthropic.provider, model = assert(model), sign = sign, base = base }
end

--- The tools a run offers the model: the stock ones, run's text from the file `--run-text` names where `got` gives
--- it. Nil and why where the file cannot be read or is empty.
local function tools_of(got: Flags.Parsed): {Tools.Tool}?, string
  local path = got.values["--run-text"]
  if path == nil then return Tools.all(), "" end
  local text, why = Fs.read(path)
  if text == nil then return nil, "--run-text " .. path .. ": " .. tostring(why) end
  if text:match("^%s*$") then return nil, "--run-text " .. path .. ": it is empty" end
  return Tools.with_run_text(text), ""
end

--- Shows the person what the judge answered, and gives it back as shown.
local function told(r: Run, note: Auto.Note): string
  local said = TerminalText.escape(note.does .. ": " .. note.why, { strict_utf8 = true })
  r.io.err("cosmic: agent: auto mode " .. (if note.allowed then "let it " else "refused to " end) .. said)
  return said
end

--- What the judge of a session on `on` asks with.
local function judge_on(on: Backend): Judge.Options
  return { provider = on.provider, model = assert(Judge.MODELS[on.provider.name]), sign = on.sign, base_url = on.base }
end

--- The conversation of `s`, a session of this process on `on`, for its judge.
local function talk_in(r: Run, s: Agent.Session, on: Backend): Auto.Talk
  return { messages = s.messages, judge = { ...judge_on(on), send = r.io.send }, keep = function(request: Sessions.Request)
    local db, id = s.db, s.id
    if db == nil or id == nil then return end
    -- What a request cost is worth keeping, but not worth the act.
    local _, _ = Sessions.request(db, id, { ...request, build = s.build })
  end }
end

--- What a session's worker asks about a target that no grant names ([`Child.Options.ask_connect`]), nil where nothing is
--- asked: the starter of a held session, else the judge or the person. `on` is where the session's conversation goes.
local function ask_connect_of(r: Run, got: Flags.Parsed, on: Backend): (function(host: string, port: integer): Child.Approval?)?
  if not answers(r, got) then return nil end
  if r.io.env("COSMIC_AGENT_HELD") == "1" then
    return function(host: string, port: integer): Child.Approval?
      local said = Ask.through(host, port)
      -- The judge's yes ends with the calls that run, so each connection is asked about.
      return if said ~= nil and auto_on(r, got) then "once" else said end
    end
  end
  local asker: Ask.Asker? = if asks(r, got) then Ask.new(r.io.err) else nil end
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
    if auto_on(r, got) then return judged:decide(host, port) end
    return if asker ~= nil then asker:decide(host, port) else nil end
  end
end

--- The variable by which the page of a desktop names the socket where it asks a session for its judge ([`Auto.serve`]).
local JUDGE_AT <const> = "COSMIC_AGENT_JUDGE"

--- Has `s`, a session on `on`, judge for the page of the desktop it runs on, where there is one: the task of it.
local function judges_for_page(r: Run, s: Agent.Session, on: Backend): Poll.Task?
  local path = r.io.env(JUDGE_AT)
  if path == nil or path == "" then return nil end
  local kept_before = #s.messages
  return Poll.spawn(function()
    -- Without a judge the page asks the person.
    local conn, _ = Net.connect(Net.unix(path), { timeout_ns = Clock.seconds(10) })
    if conn == nil then return end
    conn:set_timeout(nil)
    Auto.serve(conn, kept_before, function(): (Auto.Talk) | (nil, Failure)
      return talk_in(r, s, on)
    end, function(note: Auto.Note)
      -- The page shows it too, but not in a terminal.
      if r.io.tty() then local _ = told(r, note) end
    end)
    local _, _ = conn:close()
  end)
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

--- What a snippet's call of the agent would change outside its sandbox, for the judge; nil for one that changes nothing
--- there.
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
      -- What refuses the push itself says so better.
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

--- Calls `ask`, which waits for the person: the snippet that runs meanwhile loses no time by it.
local function person_waited(s: Agent.Session, ask: function())
  local worker = s.worker
  if worker ~= nil then Worker.asked(worker, ask) else ask() end
end

--- How many bytes of what an act is given a question shows.
local MOST_SHOWN <const> = 1500

--- What asks the person whether the agent may do `does` with `given`, for a question: as much of it as is read.
local function act_shown(does: string, given: string): string
  local shown = String.cut(given, MOST_SHOWN)
  return "the agent wants to " .. TerminalText.escape(does, { strict_utf8 = true }) .. (if given == "" then "" else " with " ..
      TerminalText.escape(shown, { strict_utf8 = true }) .. (if #shown < #given then " (and " .. String.counted(#given - #shown, "byte") ..
          " more)" else "" end) end)
end

--- Has the judge say, while auto mode is on, of each call by which a snippet changes something elsewhere whether it may
--- be made.
local function judge_calls(r: Run, got: Flags.Parsed, s: Agent.Session, on: Backend, own: Auto.Own)
  local judged = Auto.new(function(): (Auto.Talk) | (nil, Failure)
    return talk_in(r, s, on)
  end, function(note: Auto.Note) told(r, note) end, nil, own)
  s.before = function(call: Agent.Call): string?
    if call.caller ~= "code" then return nil end
    local forge = s.github
    if not auto_on(r, got) then
      if forge ~= nil then forge.judged = nil end
      return nil
    end
    -- A push goes through where it was judged, and only as it was.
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

--- How many of the judge's answers are shown after one tool call.
local MOST_NOTES <const> = 10

--- Has `s` show, after each tool call, what the judge answered meanwhile, and tell the model what was refused.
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
        local more = "Auto mode answered for " .. tostring(#all - MOST_NOTES) .. " more hosts."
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

--- The session the options of `got` name, kept in `db`, or nil and why.
--- With no --session, it is the newest in the directory under --continue or --fork, or where `newest`, and else a
--- fresh one. `items` are what the prompt carries beside its words: sound on a provider that takes none, or more than
--- the session may keep, is refused before any session row.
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
  local here = cwd(r)
  local fork = got.set["--fork"] == true and r.again_id == nil
  local id = r.again_id
  local given = got.values["--session"]
  if id ~= nil then
    -- Started again: the session it was, whatever the line names.
  elseif given ~= nil then
    local n, _ = Number.integer(given)
    if n == nil then return nil, { why = "--session takes a session's id", code = bare.refused } end
    id = n
  elseif got.set["--continue"] == true or newest or fork then
    local latest, why = Sessions.latest(db, here)
    if latest == nil then return nil, { why = tostring(why), code = bare.undone } end
    if latest == false then
      return nil, { why = "no session in " .. here .. " to go on with", code = bare.undone }
    end
    id = latest
  end
  local lock: integer? = nil
  -- A fork holds the other session while it copies it, so it never copies a turn another run is in.
  if id ~= nil then
    local fd, hold_why = hold_session(r, id)
    if fd == nil then
      return nil, {
        why = if hold_why ~= "" then hold_why else "session " .. tostring(id) .. " is in use by another run" end,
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
  -- What the MCP servers said as the session began: nil for one that begins now.
  local at_start: {string: string}? = nil
  local restarts, ended = 0, true
  local forked: integer? = nil
  if id ~= nil then
    local loaded, why = Sessions.load(db, id)
    if loaded == nil then return refused(tostring(why), bare.undone) end
    held, restarts, ended, at_start = loaded.messages, loaded.restarts, loaded.ended, loaded.at_start
    -- A session goes on with the model it used last, unless one is named.
    kept_model = loaded.model
    -- One that is started again may have changed its model since the line named one (`/model`).
    if r.again_id ~= nil then got = with_model(r, got, loaded.model) end
    if fork then forked, id, restarts = id, nil, 0 end
  end
  -- The branches the session (or the one it forks) pushed in an earlier run are its own to move forward, and each it
  -- pushes now is kept for a later run: read before a new session's row, so a refused read leaves none.
  local pushed: mut {string: mut {string: string}} = {}
  local pushed_by = forked or id
  if github ~= nil and pushed_by ~= nil then
    local read, read_why = Sessions.pushed(db, pushed_by)
    if read == nil then
      return refused("session " .. tostring(pushed_by) .. ": its pushed branches: " .. tostring(read_why), bare.undone)
    end
    pushed = read
  end
  local chosen, unsigned = backend(r, got, kept_model)
  if chosen == nil then return refused(unsigned.why, unsigned.code) end
  for _, item in ipairs(items) do
    if item.kind == "audio" and not chosen.provider.takes_audio then
      return refused("--audio: the " .. chosen.provider.name .. " provider takes no audio: use --provider openrouter " ..
          "with a model that hears")
    end
  end
  local room, room_why = Attachment.fits_session(Agent.since_clear(held), items)
  if not room then return refused(tostring(room_why), bare.undone) end
  local model, sign, base = chosen.model, chosen.sign, chosen.base
  -- The policy and the MCP servers before a new session's row, so a refused one leaves none.
  local policy, policy_why = policy_of(r, got, here)
  if policy == nil then return refused(tostring(policy_why)) end
  local held_to = if policy == false then nil else policy end
  local servers, servers_why = mcp_servers(r, got)
  if servers == nil then return refused(servers_why, bare.undone) end
  -- One that goes on is told what it was told as it began: another text would have the provider read all of it anew.
  local told_at_start: mut {string: string} = {}
  local told_servers: mut {AgentMcp.Server} = {}
  for _, server in ipairs(servers) do
    local said = if at_start ~= nil then at_start[server.name] else server.at_start end
    if said ~= nil then told_at_start[server.name] = said end
    told_servers[#told_servers + 1] = { ...server, at_start = said }
  end
  if r.mark ~= nil then
    for _, name in ipairs(AgentMcp.unmarked(servers)) do
      r.complain("the MCP server " .. name .. " runs unsandboxed, so a process it leaves behind is not ended with the run")
    end
  end
  local commands = got.set["--commands"] == true
  local modules, modules_why = modules_of(got)
  if modules == nil and modules_why ~= "" then return refused(modules_why) end
  local tools, tools_why = tools_of(got)
  if tools == nil then return refused(tools_why, bare.undone) end
  local now = Clock.now_ns() // Clock.seconds(1)
  if id == nil then
    -- A fork copies all the other session kept; this run goes on in the copy, and the other is left as it was.
    local started: integer? = nil
    local why: Failure? = nil
    if forked ~= nil then
      started, why = Sessions.fork(db, forked, here, model, now)
    else
      started, why = Sessions.start(db, here, model, now, told_at_start)
    end
    if started == nil then return refused(tostring(why), bare.undone) end
    id = started
    -- Done copying, so the other session is let go.
    if forked ~= nil and lock ~= nil then
      local _, _ = sys.close(lock)
      lock = nil
    end
    local fd, hold_why = hold_session(r, started)
    if fd == nil then
      return refused(if hold_why ~= "" then hold_why else "session " .. tostring(started) ..
          " is in use by another run" end, bare.undone)
    end
    lock = fd
    if forked ~= nil then
      r.io.err("cosmic: agent: session " .. tostring(started) .. ", forked from session " .. tostring(forked))
    end
  elseif #held > 0 and r.again_id == nil then
    local unfinished = if not ended then ", and first finishes the turn it left unfinished" else "" end
    r.io.err("cosmic: agent: going on with session " .. tostring(id) .. " (" .. String.counted(#held, "message") ..
        ", " .. model .. unfinished .. ")")
  end
  if #held == 0 and r.again_id == nil and got.values["--model"] == nil and (chosen.provider.name ~= "anthropic" or #signed_in(r) > 1) then
    r.io.err("cosmic: agent: " .. chosen.model .. " answers, by " .. chosen.provider.name .. " (--model names another, and cosmic agent model chooses one)")
  end
  local forge_of_session: AgentGithub.Forge? = nil
  if github ~= nil then
    local session_id = assert(id)
    forge_of_session = { ...github, pushed = pushed,
      keep = function(repo: string, branch: string, oid: string): (true) | (nil, Failure)
        return Sessions.keep_push(db, session_id, repo, branch, oid)
      end }
  end
  -- A held session's starter said which instructions files it left out ([`session_policy`]).
  local skipped = if r.io.env("COSMIC_AGENT_HELD") == "1" then nil else r.complain end
  local s = Agent.new({ model = model, effort = got.values["--effort"], sign = sign, base_url = base,
    provider = chosen.provider, cwd = here, tools = tools,
    send = r.io.send, system = Prompt.build(here, Prompt.contexts(here, skipped),
      { commands = commands, loads = modules, github = if github ~= nil then github.prefix else nil end,
        requests = r.io.env("COSMIC_AGENT_HELD") == "1" and opens(r, got) }),
    sandbox = if held_to == nil then nil else { held_to } end, commands = commands, modules = modules,
    worker = if r.io.worker ~= nil then r.io.worker() else Worker.new(nil, { timeout_ns = Child.FOREVER,
      ask_connect = ask_connect_of(r, got, chosen) }) end,
    mcp = AgentMcp.new(told_servers, here, held_to, r.mark), github = forge_of_session, build = build(), messages = held, db = db, id = id, restarts = restarts, ended = ended, budget = budget })
  if budget ~= nil and budget.cost ~= nil and not chosen.provider.reports_cost and Agent.cost(model, {}) == nil then
    s:close()
    return refused("--budget cost: no price is known for " .. model .. ", so its cost cannot be counted")
  end
  if answers(r, got) then
    r.judged = s
    if r.io.env("COSMIC_AGENT_HELD") == "1" then
      local starter = Auto.held()
      starter.say(assert(id))
      r.notes = starter.notes
      r.tell_auto, r.starter = starter.auto, starter
      if opens(r, got) then
        s.request, s.pausing = function(path: string, letters: string): string?
          local closed: string? = nil
          person_waited(s, function() closed = starter.request(path, letters) end)
          return closed
        end, starter.opened
      end
    end
    notes_after(r, s)
    local confirm: (function(does: string, with: string, why: string): boolean?)? = nil
    if asks(r, got) and opens(r, got) then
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
  return { session = s, lock = lock, on = chosen }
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
        r.complain(name .. ": keeping the cache warm: " .. tostring(why))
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
                            newest?: boolean, items?: {Attachment.Item}): integer
  local db, why = store(r)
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
    local judging = judges_for_page(r, opened.session, opened.on)
    code = go(opened.session)
    if judging ~= nil then
      judging:cancel()
      local _, _ = judging:join()
    end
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
  say(r.io, text or assert(Json.encode({ type = "error", error = tostring(why) })))
end

--- The end event of a turn, which leaves "error" out when it went well: `trouble` is nil then.
local function emit_end(r: Run, trouble?: Failure)
  if trouble == nil then
    emit(r, { type = "end", ok = true })
  else
    emit(r, { type = "end", ok = false, error = tostring(trouble) })
  end
end

--- What a turn does: an agent's `prompt` or `resume`.
local type Go = function(Agent.Session): (true) | (nil, Failure)

--- Runs `go` on `s` with `on` hearing its events, the signals held:
--- Ctrl-C stops the turn. `poll` reads what is typed meanwhile into
--- `steers`, and says whether the user stopped the turn. The agent's
--- `on`, `steering` and `stopping` are as they were after.
local function turn(r: Run, s: Agent.Session, on: function(event: Agent.Event), go: Go, poll?: function(): boolean,
                    steers?: mut {string}): (true) | (nil, Failure)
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
  if not ok then return nil, why end
  return true
end

--- The turn that resumes the unfinished one.
local function resuming(s: Agent.Session): (true) | (nil, Failure)
  return s:resume()
end

--- A run call's code as `cosmic fix` lays out a Teal file, for showing; nil where the formatter refuses it. The fix
--- module is required at the first call, so a turn with no run call never loads it.
local function laid_out(code: string): string?
  local laid = require("internal.build.fix").format_text(code, "run.tl").text
  if laid == nil then return nil end
  return (laid:gsub("\n+$", ""))
end

local function prompting(text: string, attachments?: {Attachment.Item}): Go
  return function(s: Agent.Session): (true) | (nil, Failure)
    return s:prompt(text, attachments)
  end
end

--- What the repeats of `flag` name, read as `open` reads a file and `parse` reads bytes from standard
--- input (`-`, once, and not where the prompt takes it, which `taken` says): the list, whether standard
--- input is taken now, and no code; or no list and the refusal's code.
local function load_inputs<T is Some>(r: Run, got: Flags.Parsed, flag: string, wants: boolean, taken: boolean,
                                      parse: function(string): (T) | (nil, Failure),
                                      open: function(string): (T) | (nil, Failure),
                                      noun: string): {T}?, boolean, integer
  local found: mut {T} = {}
  for _, path in ipairs(got.all[flag] or {}) do
    local item: T? = nil
    local why: Failure? = nil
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
      if why ~= nil then why = Failure.about(why, "standard input") end
    else
      item, why = open(path)
    end
    if item == nil then
      r.complain("ask: " .. flag .. " " .. tostring(why))
      return nil, taken, bare.undone
    end
    found[#found + 1] = item
  end
  return found, taken, 0
end

local function ask(r: Run, got: Flags.Parsed): integer
  local json = got.set["--json"] == true
  local events = if json then Show.json(liner(r.io)) else Show.text(liner(r.io), r.io.err, laid_out) end
  local function last(s: Agent.Session, go: Go): integer
    local ok, trouble = turn(r, s, events, go)
    if s.paused then return AGAIN end
    if json then emit_end(r, trouble) end
    if not ok then
      -- A spent turn is over: resume finds nothing to finish, and a new prompt goes on.
      local next_step = if s.spent then
        "; go on with `cosmic agent ask --session " .. tostring(s.id or 0) .. " 'go on'` and a larger --budget" else
        "" end
      r.complain("ask: " .. tostring(trouble) .. next_step)
      return if s.spent or s.stopped then bare.failed else bare.undone end
    end
    return bare.ok
  end
  -- The prompt is in the session.
  if r.again_id ~= nil then
    return with_session(r, "ask", got, function(s: Agent.Session): integer
      return last(s, resuming)
    end)
  end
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
      return bare.undone
    end
    local read, read_why = r.io.read_all()
    if read == nil then
      r.complain("ask: " .. read_why)
      return bare.undone
    end
    input = read
    if input:match("^%s*$") then
      r.complain("ask: standard input is empty")
      return bare.undone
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
  local images, taken, refusal = load_inputs(r, got, "--image", wants, false, function(data: string): (Attachment.Item) | (nil, Failure)
    return Attachment.new(data, "image")
  end, function(path: string): (Attachment.Item) | (nil, Failure)
    return Attachment.from_file(path, "image")
  end, "an image")
  if images == nil then return refusal end
  local clips, _, clips_refusal = load_inputs(r, got, "--audio", wants, taken, function(data: string): (Attachment.Item) | (nil, Failure)
    return Attachment.new(data, "audio")
  end, function(path: string): (Attachment.Item) | (nil, Failure)
    return Attachment.from_file(path, "audio")
  end, "a clip")
  if clips == nil then return clips_refusal end
  local attachments: mut {Attachment.Item} = {}
  for _, flag in ipairs({ "--image", "--audio" }) do
    local list = if flag == "--image" then images else clips end
    local fits, fit_why = Attachment.check(list)
    if not fits then
      r.complain("ask: " .. flag .. ": " .. tostring(fit_why))
      return bare.undone
    end
    for _, item in ipairs(list) do
      attachments[#attachments + 1] = item
    end
  end
  return with_session(r, "ask", got, function(s: Agent.Session): integer
    if json then emit(r, { type = "session", id = s.id or 0 }) end
    -- A turn the last run left unfinished is finished first, and not left for a start that would not know the prompt.
    if s:unfinished() then
      local pausing = s.pausing
      s.pausing = nil
      local ok, trouble = turn(r, s, events, resuming)
      s.pausing = pausing
      if json then emit_end(r, trouble) end
      if not ok then
        r.complain("ask: the unfinished turn: " .. tostring(trouble))
        if s.stopped then return bare.failed end
      end
    end
    return last(s, prompting(text, attachments))
  end, false, attachments)
end

--- Whether a file is at `path`.
local function exists(path: string): boolean
  local status, _ = Fs.status(path)
  return status ~= nil and status.exists
end

--- Whether `line` names a picture that is there, or that [`pictures_in`] says why it can not read.
local function takes_picture(line: string): boolean
  for _, path in ipairs(Named.pictures(line)) do
    if exists(path) or path:sub(1, 1) == "/" then return true end
  end
  return false
end

--- The pictures that `line`, typed at a chat, names and that are there, each told of on standard error. A name with no
--- file is a word of the prompt, but for a whole path, which a terminal writes for a file dropped on it: why that one
--- can not be read is told too. A damaged one is left out: the provider would refuse it with every later prompt.
local function pictures_in(r: Run, line: string): {Attachment.Item}
  local items: mut {Attachment.Item} = {}
  for _, path in ipairs(Named.pictures(line)) do
    if not exists(path) and path:sub(1, 1) ~= "/" then continue end
    local item, why = Attachment.from_file(path, "image")
    if item ~= nil then
      local pixels, damage = Image.decode(item.data)
      if pixels == nil then item, why = nil, Failure.about(damage, path) end
    end
    if item == nil then
      r.complain("chat: the prompt goes without a picture: " .. tostring(why))
    else
      r.io.err("cosmic: agent: the prompt takes the picture " .. bare.escape(path))
      items[#items + 1] = item
    end
  end
  return items
end

--- Does `line` where it is `/auto`, `/auto on` or `/auto off`: whether it was. `/auto` with other words is told so, and
--- never sent to the model.
local function switches_auto(r: Run, got: Flags.Parsed, line: string): boolean
  local rest = line:match("^/auto$") or line:match("^/auto%s+(.*)$")
  if rest == nil then return false end
  local word = if rest == "/auto" then "" else String.trim(rest) end
  if (r.io.env(JUDGE_AT) or "") ~= "" then
    r.io.err("cosmic: agent: auto mode is the desktop's here: `cosmic desktop hosts auto on` and `cosmic desktop hosts auto off` in a terminal switch it")
    return true
  end
  if not answers(r, got) then
    r.io.err("cosmic: agent: auto mode judges the hosts that the sandbox refuses, and this chat has none to judge")
    return true
  end
  if word ~= "on" and word ~= "off" and word ~= "" then
    r.io.err("cosmic: agent: /auto takes on or off, or nothing to switch it")
    return true
  end
  local on = if word == "on" then true elseif word == "off" then false else not auto_on(r, got) end
  r.auto = on
  local tell = r.tell_auto
  if tell ~= nil then tell(on) end
  local unasked = "pushes, pull requests and MCP calls are made with no question"
  r.io.err("cosmic: agent: auto mode is " .. (if on then "on: a small model judges each new host, path to read, push, pull request and MCP call"
    elseif asks(r, got) then "off: you are asked about each new host and path, and " .. unasked
    else "off: each new host stays closed, and " .. unasked end))
  return true
end

--- Has `s` go on with the model `name` from its next turn on: "", or why it does not.
local function changes_model(r: Run, got: Flags.Parsed, s: Agent.Session, name: string): string
  local on, stop = backend(r, naming_model(r, got, name))
  if on == nil then return stop.why end
  local budget = s.budget
  if budget ~= nil and budget.cost ~= nil and not on.provider.reports_cost and Agent.cost(on.model, {}) == nil then
    return "no price is known for " .. on.model .. ", so --budget cost cannot be counted"
  end
  s.model, s.provider, s.sign, s.base_url = on.model, on.provider, on.sign, on.base
  s.effort = got.values["--effort"] or Agent.effort(on.model)
  -- The cache that is kept warm is the other model's.
  s.sent_ns = nil
  return ""
end

--- Does `line` where it is `/model` or `/model NAME`: whether it was.
local function switches_model(r: Run, got: Flags.Parsed, s: Agent.Session, line: string): boolean
  local name = if line:match("^/model%s*$") ~= nil then "" else line:match("^/model%s+(.*)$") end
  if name == nil then return false end
  name = String.trim(name)
  if name == "" then
    r.io.err("cosmic: agent: " .. s.model .. " answers, by " .. s.provider.name ..
        " (/model NAME goes on with another; cosmic agent model lists them)")
    return true
  end
  local why = changes_model(r, got, s, name)
  r.io.err("cosmic: agent: " .. (if why ~= "" then "/model: " .. why else "this chat goes on with " .. s.model .. ", by " .. s.provider.name end))
  return true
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
  local events = Show.text(liner(r.io), r.io.err, laid_out)
  return with_session(r, "chat", got, function(s: Agent.Session): integer
    local later: mut {string} = {}
    local steers: mut {string} = {}
    -- What a person types while the model works: /later waits for the turn to end.
    local function poll(): boolean
      if not r.io.tty() then return false end
      while true do
        local line = r.io.typed()
        if line == nil then return false end
        local asker = r.asker
        if asker == nil or not asker:answer(line) then
          if switches_auto(r, got, line) then continue end
          local clears = false
          for _, one in ipairs(later) do
            clears = clears or one:match("^/clear%s*$") ~= nil
          end
          -- What is typed after a /clear that waits is for the agent that begins anew.
          if (clears and line:sub(1, 7) ~= "/later ") or line == "/exit" or line:match("^/clear%s*$") ~= nil or line:match("^/model%f[^%w]") ~= nil then
            -- Another model takes over, or the agent begins anew, once the turn has ended.
            later[#later + 1] = line
          elseif line:sub(1, 7) == "/later " then
            local rest = line:sub(8)
            later[#later + 1] = rest
          elseif takes_picture(line) then
            -- What steers is words alone.
            r.io.err("cosmic: agent: a line with a picture waits for the turn to end")
            later[#later + 1] = line
          elseif not line:match("^%s*$") then
            steers[#steers + 1] = line
          end
        end
      end
    end
    -- Whether a path was opened, which the next start of the session has.
    local function opened(): boolean
      local pausing = s.pausing
      return pausing ~= nil and pausing()
    end
    -- Leaves the turn for the next start of the session, which was granted a path.
    local function leave(): integer
      local _ = poll()
      for _, lines in ipairs({ steers, later }) do
        for _, line in ipairs(lines) do
          if line == "/exit" then return bare.ok end
          r.io.err("cosmic: agent: not sent, type it again: " .. line)
        end
      end
      return AGAIN
    end
    if s:unfinished() then
      local ok, trouble = turn(r, s, events, resuming, poll, steers)
      if s.paused then return leave() end
      if not ok then r.complain("chat: the unfinished turn: " .. tostring(trouble)) end
      if opened() then return leave() end
    end
    while true do
      local line: string? = table.remove(steers, 1) or table.remove(later, 1)
      if line == nil then
        line = next_line(r, s, "chat", "> ", keep)
        local asker = r.asker
        -- What a snippet left running may be asked about between turns; a line typed before is no answer to it.
        if asker ~= nil and line ~= nil and asker:answer(line) then continue end
      end
      if line == nil or line == "/exit" then return bare.ok end
      if switches_auto(r, got, line) or switches_model(r, got, s, line) then continue end
      if line:match("^/clear%s*$") ~= nil then
        local anew, why = s:clear()
        if anew == nil then
          r.complain("chat: /clear: " .. tostring(why))
        else
          r.io.err("cosmic: agent: the agent begins anew; what was said stays in session " .. tostring(s.id))
        end
        continue
      end
      if not line:match("^%s*$") then
        local pictures = pictures_in(r, line)
        local ok, trouble = turn(r, s, events, prompting(line, pictures), poll, steers)
        if s.paused then return leave() end
        if not ok then
          r.complain("chat: " .. tostring(trouble) .. (if #pictures == 0 or tostring(trouble):find("HTTP 40[04]") == nil then "" else
            "; where the model takes no pictures, start another chat: this one sends it again with every prompt" end))
        end
        if opened() then return leave() end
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
    local ok, trouble = turn(r, s, Show.text(liner(r.io), r.io.err, laid_out), resuming)
    if s.paused then return AGAIN end
    if not ok then
      r.complain("resume: " .. tostring(trouble))
      return if s.spent or s.stopped then bare.failed else bare.undone end
    end
    return bare.ok
  end, true)
end

--- The files rpc command `c` carries in `attachments`, each its bytes in base64; nil and why for one that is none of
--- the kinds [`cosmic.agent.attachment`] takes. How many a prompt takes is the session's to say.
local function attachments_of(c: {string: Json.Value}): {Attachment.Item}?, string
  local given = c["attachments"]
  if given == nil then return {}, "" end
  local list = Json.array_of(given)
  if list == nil then return nil, "attachments is a list of files, each its bytes in base64" end
  local items: mut {Attachment.Item} = {}
  for i, text in ipairs(list) do
    local at = "attachment " .. tostring(i)
    if not text is string then return nil, at .. " is not a string of base64" end
    local bytes, bad = Codec.unbase64(text)
    if bytes == nil then return nil, at .. " is not base64: " .. tostring(bad) end
    local item, why = Attachment.new(bytes)
    if item == nil then return nil, at .. ": " .. tostring(why) end
    items[#items + 1] = item
  end
  return items, ""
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
  local events = Show.json(liner(r.io))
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
        local waits = false
        for _, one in ipairs(queue) do
          waits = waits or one["type"] == "clear"
        end
        -- One after a clear that waits is for the agent that begins anew.
        if c ~= nil and c["type"] == "steer" and not waits and text is string and c["attachments"] == nil and c["model"] == nil then
          steers[#steers + 1] = text
        elseif c ~= nil and c["type"] == "abort" then
          -- What was sent before it is not to run either, but the agent begins anew where that was asked.
          local clears: mut {{string: Json.Value}} = {}
          for _, one in ipairs(queue) do
            if one["type"] == "clear" then table.insert(clears, one) end
          end
          stopping, queue = true, clears
          for i = #steers, 1, -1 do
            table.remove(steers, i)
          end
        elseif c ~= nil then
          queue[#queue + 1] = c
        end
      end
    end
    emit(r, { type = "session", id = s.id or 0, unfinished = s:unfinished(), model = String.as_utf8(s.model) })
    while true do
      local c = table.remove(queue, 1)
      if c == nil then
        local line = next_line(r, s, "rpc", "", keep, events)
        if line == nil then return bare.ok end
        c = command(line)
      end
      if c ~= nil and c["type"] == "history" then
        local db, id = s.db, s.id
        local kept, why: ({Sessions.Kept})?, Failure? = nil, nil
        if db ~= nil and id ~= nil then kept, why = Sessions.since(db, id, 0) end
        if why ~= nil then emit(r, { type = "error", error = tostring(why) }) end
        for _, one in ipairs(kept or {}) do
          local past = Show.message(one.message, one.at, one.model)
          past["past"] = true
          emit(r, past)
        end
        emit(r, { type = "history", messages = #s.messages })
      elseif c ~= nil and c["type"] == "clear" then
        local was_on = s.on
        s.on = events
        local anew, why = s:clear()
        s.on = was_on
        if anew == nil then emit(r, { type = "error", error = tostring(why) }) end
      elseif c ~= nil and c["type"] == "abort" then
        -- The turn that it was for has ended.
      elseif c ~= nil then
        local kind, text = c["type"], c["text"]
        local go: Go? = nil
        local refusal = "not a command: prompt, steer, follow_up (each with text; prompt and follow_up with " ..
          "attachments and a model, if any), abort, resume, clear or history"
        local name = c["model"]
        if kind == "steer" and (c["attachments"] ~= nil or name ~= nil) then
          refusal = "steer takes no attachments and no model: send them with a prompt or a follow_up"
        elseif name ~= nil and not name is string then
          refusal = "model is the name of a model"
        elseif (kind == "prompt" or kind == "steer" or kind == "follow_up") and text is string and
            not text:match("^%s*$") then
          local items, why = attachments_of(c)
          if items == nil then refusal = why else go = prompting(text, items) end
        elseif kind == "resume" then
          go = resuming
        end
        if go == nil then
          emit(r, { type = "error", error = refusal })
          continue
        end
        -- The prompt was meant for the model it names, so no other answers it.
        local unchanged = if name is string then changes_model(r, got, s, name) else "" end
        if unchanged ~= "" then
          emit_end(r, Failure.new(unchanged))
        else
          if name ~= nil then emit(r, { type = "model", model = String.as_utf8(s.model) }) end
          stopping = false
          local _, trouble = turn(r, s, events, go, poll, steers)
          emit_end(r, trouble)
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
    r.complain("sessions: " .. tostring(why))
    return bare.undone
  end
  local list, list_why = Sessions.list(db, cwd(r), 20)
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
    r.io.err("sessions: none in " .. cwd(r))
    return bare.ok
  end
  local lines: mut {string} = { string.format("%4s  %-19s  %-17s  %4s  %7s  %7s  %s\n", "id", "started", "model", "msgs",
    "context", "cost", "first prompt") }
  for _, e in ipairs(list) do
    lines[#lines + 1] = string.format("%4d  %-19s  %-17s  %4d  %7s  %7s  %s\n", e.id, e.started, e.model, e.messages,
      tokens(e.context), string.format("$%.3f", e.cost), Show.brief(e.first))
  end
  return bare.written(r.complain, r.io.out(table.concat(lines)))
end

--- Writes `text` and its newline, all that a command prints, to standard output: the command's exit code.
local function printed(r: Run, text: string): integer
  return bare.written(r.complain, r.io.out(text .. "\n"))
end

--- How often `show --follow` looks for more.
local FOLLOWS <const> = Clock.ms(200)

--- `cosmic agent show`: a kept session as Markdown or as lines of JSON, the newest in this directory or the one `--session` names.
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
    r.complain("show: " .. tostring(why))
    return bare.undone
  end
  if id == nil then
    local latest, latest_why = Sessions.latest(db, cwd(r))
    if latest == nil or latest == false then
      local _, _ = db:close()
      r.complain("show: " .. (if latest == nil then tostring(latest_why) else "no session in " .. cwd(r) end))
      return if latest == nil then bare.undone else bare.failed end
    end
    id = latest
  end
  -- What is said where the session is not there, or not there any more.
  local function lost(began: (integer | false)?, began_why: Failure?): integer
    local _, _ = db:close()
    r.complain("show: " .. (if began == nil then tostring(began_why) else "no session " .. tostring(id) end))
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
  -- Which file the database is: one deleted meanwhile is still open here, and gets no more.
  local function file(): string
    local path, _ = store_path(r)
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
    -- True where the reader of a pipe has gone: nothing else is waited for.
    local gone, _ = Poll.wait(Fs.stdout.fd, 0, FOLLOWS)
    if gone == true then break end
    if file() ~= opened then return lost(false, nil) end
  end
  local _, _ = db:close()
  return if delivered then bare.ok else bare.undone end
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
  local forge, forge_why = AgentGithub.from(r.io.env)
  if forge == nil then
    r.complain("prompt: " .. tostring(forge_why))
    return bare.undone
  end
  local servers, servers_why = mcp_servers(r, got)
  if servers == nil then
    r.complain("prompt: " .. servers_why)
    return bare.undone
  end
  local tools, tools_why = tools_of(got)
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
    return bare.undone
  end
  return printed(r, "removed " .. home)
end

local function policy(r: Run, got: Flags.Parsed): integer
  if got.words[1] == "clear-home" and #got.words == 1 then return clear_home(r) end
  if #got.words > 0 then
    r.complain("policy: takes no words but clear-home; " .. Flags.usage(Verb, "cosmic agent", { "policy" }))
    return bare.refused
  end
  local p, why = policy_of(r, got, cwd(r))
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
  -- The grants below hold Host.bash; without --commands the worker runs no program, however much x they give.
  local programs = if got.set["--commands"] == true then "Host.bash runs those the grants below let it run (x)"
    else "none run without --commands: the sandbox lets no file but cosmic's own run, whatever x the grants below give" end
  local lines: mut {string} = { "programs: " .. programs }
  for _, line in ipairs(Policy.describe(merged, sandbox_home(r))) do
    lines[#lines + 1] = line
  end
  for _, line in ipairs(left_out(r, got)) do
    -- A command may have named what the line names.
    lines[#lines + 1] = TerminalText.escape(line, { strict_utf8 = true })
  end
  return printed(r, table.concat(lines, "\n"))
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

--- `url`'s host and port as a connect target, or nil where it names neither.
local function target_of(url: string): string?
  local parts, _ = Url.parse(url)
  if parts == nil or parts.host == "" then return nil end
  local port = parts.port or (if parts.scheme == "http" then 80 else 443 end)
  return Ip.authority(parts.host, port)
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

--- `argv` with each image and clip it names, for the session to read, and each --grant by its real name, and the names of
--- the images and clips: the session's root need then hold no link that leads to one. `-` is standard input, and a file that is not there is told of by the
--- session, which reads it: both stay as given.
local function with_real_names(r: Run, argv: {string}, here: string, tools: Sandbox.Policy): {string}, {string}
  local words: mut {string} = {}
  local files: mut {string} = {}
  local function real(file: string): string
    if file == "-" or file == "" then return file end
    local found, _ = Fs.absolute(if file:sub(1, 1) == "/" then file else here .. "/" .. file end)
    if found == nil then return file end
    files[#files + 1] = found
    return found
  end
  local function real_of(flag: string, value: string): string
    if flag ~= "--grant" then return real(value) end
    local grant = grant_of(r, value, here)
    local found, _ = Fs.absolute(grant.path)
    -- Only as `tools` grants it: a link swapped since keeps its name, which the session walks and refuses itself.
    for _, given in ipairs(Sandbox.paths(tools)) do
      if given.path == found then return given.path .. ":" .. grant.letters end
    end
    return grant.path .. ":" .. grant.letters
  end
  local names_file: {string: boolean} = { ["--image"] = true, ["--audio"] = true, ["--grant"] = true }
  -- The option the next word is the value of, or "".
  local valued, options = "", true
  for _, word in ipairs(argv) do
    local flag, file = word:match("^(%-%-%l+)=(.*)$")
    if valued ~= "" then
      words[#words + 1] = real_of(valued, word)
    elseif options and flag ~= nil and file ~= nil and names_file[flag] == true then
      words[#words + 1] = flag .. "=" .. real_of(flag, file)
    else
      words[#words + 1] = word
    end
    -- What follows `--` is the prompt's.
    if valued == "" and word == "--" then options = false end
    valued = if options and valued == "" and names_file[word] == true then word else "" end
  end
  return words, files
end

--- The session's own policy ([`Policy.session`]) for `got` in `here`,
--- whose tools `tools` holds, with the MCP servers `servers`, which reads
--- the images and clips `media`, each by its real path; `config` made `tools`. It runs
--- unheld with a server whose config runs it unsandboxed or names its socket; it is refused
--- where a part of the policy cannot be had.
local function session_policy(r: Run, got: Flags.Parsed, here: string, tools: Sandbox.Policy, config: Policy.Config,
                              servers: {AgentMcp.Server}, media: {string}): Holding
  local connect: mut {string} = {}
  local api = target_of(r.io.env("ANTHROPIC_BASE_URL") or "https://api.anthropic.com")
  if api ~= nil then connect[#connect + 1] = api end
  -- Another provider's too, where it is asked for or its key is set.
  local wanted = got.values["--provider"] or r.io.env("COSMIC_AGENT_PROVIDER") or Choice.provider(got.values["--model"] or "")
  local others: {{string}} = { { "openai", OpenAI.base_url(r.io.env) }, { "openrouter", OpenRouter.base_url(r.io.env) } }
  local signed = " " .. table.concat(signed_in(r), " ") .. " "
  for _, other in ipairs(others) do
    local name = other[1] or ""
    local reached = if wanted == name or signed:find(" " .. name .. " ", 1, true) ~= nil then target_of(other[2] or "") else nil end
    if reached ~= nil then connect[#connect + 1] = reached end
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
    elseif server.socket ~= nil then
      -- A session that nests other sandboxes cannot be given one socket of a directory.
      return { why = "the MCP server " .. server.name .. " is reached at a socket, which a held session cannot be given alone", unheld = true }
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
  -- Each file by its real path, which the root binds, and none reached
  -- through a link that a command may have left; the identity
  -- token's by its directory, where a token renamed over the old one (a
  -- projected one is a link into a directory swapped whole) is still read
  -- anew at each exchange.
  local named: mut {string} = { got.values["--mcp"] or mcp_config(r), r.io.env("SSL_CERT_FILE") or "",
    r.io.env("GITHUB_APP_KEY_FILE") or "", got.values["--run-text"] or "" }
  local token = r.io.env("ANTHROPIC_IDENTITY_TOKEN_FILE") or ""
  if token ~= "" then
    named[#named + 1] = Fs.dirname(if token:sub(1, 1) == "/" then token else here .. "/" .. token end)
  end
  local reads: mut {string} = {}
  for _, file in ipairs(named) do
    if file ~= "" then
      local real, _ = Policy.reach(here, config, file)
      if real ~= nil then reads[#reads + 1] = real end
    end
  end
  -- One under a path the tools are granted is read by that grant: a grant of its own would hold it read-only to them.
  for _, file in ipairs(media) do
    local granted = false
    for _, grant in ipairs(Sandbox.paths(tools)) do
      local at, _ = Fs.absolute(grant.path)
      if at ~= nil and Fs.within(file, at) then granted = true end
    end
    if not granted then reads[#reads + 1] = file end
  end
  -- An instructions file by the name it is found by: the root holds a link there, and what it leads to.
  for _, context in ipairs(Prompt.contexts(here, r.complain)) do
    reads[#reads + 1] = context.path
  end
  -- The secrets go by a descriptor (Auth.hand), not by the environment.
  local kept: mut {string: boolean} = { COSMIC_AGENT_HELD = true, [GOES_ON] = true }
  for _, name in ipairs(Auth.SECRETS) do
    kept[name] = true
  end
  local env: mut {string} = {}
  for name, _ in pairs(Env.all()) do
    if RELAY_SETS[name] ~= true and kept[name] ~= true then env[#env + 1] = name end
  end
  table.sort(env)
  local set_env: mut {string: string} = { [Auth.KEYS_VARIABLE] = tostring(Auth.KEYS_FD), [KEPT] = r.io.env(KEPT) or "",
    [CHOSEN] = r.io.env(CHOSEN) or "", [GOES_ON] = goes_on(r) }
  -- The session makes the tools' policy again, and the person's git config is not there.
  if config.person ~= nil then
    for name, value in pairs(Policy.commits_as(config.person)) do
      set_env[name] = value
    end
  end
  local held_to, why = Policy.session(tools, { keeps = keeps, reads = reads, connect = connect, env = env,
    set_env = set_env, servers = held_servers })
  return { policy = held_to, why = tostring(why), unheld = false }
end

--- The conversation of session `id`, which a session held by this process keeps, and what its judge asks with. `last` is
--- what this gave before, which is given again while the session holds no more messages.
local function talk_of(r: Run, got: Flags.Parsed, id?: integer, last?: Auto.Talk): (Auto.Talk) | (nil, Failure)
  if id == nil then return nil, Failure.new("the session has not said which it is") end
  local db, why = store(r)
  if db == nil then return nil, why end
  local _db <close> = Defer.new(function() local _, _ = db:close() end)
  if last ~= nil and Sessions.count(db, id) == #last.messages then return last end
  local loaded, load_why = Sessions.load(db, id)
  if loaded == nil then return nil, load_why end
  local on, stop = backend(r, with_model(r, got, loaded.model), loaded.model)
  if on == nil then return nil, Failure.new(stop.why) end
  return { messages = loaded.messages, judge = judge_on(on), keep = function(request: Sessions.Request)
    local own, _ = store(r)
    if own == nil then return end
    local _, _ = Sessions.request(own, id, { ...request, build = build() })
    local _, _ = own:close()
  end }
end

--- How many paths one run opens, each by a new start of its session, and how many requests may be refused before no
--- more is heard until the person writes.
local MOST_GRANTED <const> = 16
local MOST_REFUSED <const> = 3

--- The command line that starts a session with what `openings` opened, but for what is gone since, which `tell` hears.
local function opened_line(openings: Openings, tell: function(line: string)): {string}
  local first = openings.first
  local out: mut {string} = { first[1] or "agent", first[2] or "ask" }
  local kept: mut {string} = {}
  for _, grant in ipairs(openings.opened) do
    local path = grant:match("^(.*):[rwxc]+$") or grant
    local real, _ = Fs.absolute(path)
    -- A link in its place would be refused, and the session with it.
    if real == path then
      out[#out + 1] = "--grant=" .. grant
      kept[#kept + 1] = grant
    else
      tell("cosmic: agent: the session goes on without " .. grant .. ", which is gone")
    end
  end
  for at = 3, #first do
    out[#out + 1] = first[at]
  end
  openings.opened = kept
  return out
end

--- What the grants of `config`, with which a session runs, let it do at `path` already, as letters; nil where none does.
local function covered(config: Policy.Config, path: string): string?
  local nearest, held = "", ""
  for _, each in ipairs(config.grants) do
    local real, _ = Fs.absolute(each.path)
    if real ~= nil and Fs.within(path, real) then
      if #real > #nearest then nearest, held = real, "" end
      if real == nearest then held = held .. each.letters end
    end
  end
  return if nearest == "" then nil else held end
end

--- The command line `got` with `more` grants.
local function with_grants(got: Flags.Parsed, more: {string}): Flags.Parsed
  local grants: mut {string} = {}
  for _, list in ipairs({ got.all["--grant"] or {}, more }) do
    for _, each in ipairs(list) do
      grants[#grants + 1] = each
    end
  end
  local all: mut {string: mut {string}} = {}
  for name, values in pairs(got.all) do
    all[name] = values
  end
  all["--grant"] = grants
  return { ...got, all = all }
end

--- Decides on `request` of a session that runs held in `here`, by the judge where there is one, and by the person: why the
--- path stays closed; nil where it is opened, and whether it was already. One that is new is put in `granted`.
local function granting(r: Run, got: Flags.Parsed, here: string, request: Auto.Request, granted: mut {string},
                        openings: Openings, judged?: Auto.Judged): string?, boolean
  local asker = openings.asker
  if request.question ~= "" then
    if asker == nil then return "nobody is there to ask", false end
    return if asker:once(request.question, "Allow it this once?", request.why) == true then nil else "the user did not allow it" end, false
  end
  local now, now_why = config_of(r, got, here)
  if now == nil then return now_why, false end
  -- With what this start of the session was granted, and does not have yet.
  local soon, soon_why = config_of(r, with_grants(got, granted), here)
  if soon == nil then return soon_why, false end
  local real, _ = Fs.absolute(request.path)
  local open = if real ~= nil then covered(soon, real) else nil end
  local function gives(held?: string): boolean
    return held ~= nil and request.letters ~= "" and request.letters:find("[^" .. held .. "]") == nil
  end
  if gives(open) then return nil, real ~= nil and gives(covered(now, real)) end
  -- A grant below another takes its place there, so it gives what that one gave too.
  local wanted, why = AgentGrant.wanted(request.path, request.letters .. (open or ""), here, r.io.env("HOME"))
  if wanted == nil then return tostring(why), false end
  local grant = wanted.path .. ":" .. wanted.letters
  local refused_before = openings.refused[grant]
  if refused_before ~= nil then
    return refused_before .. " Do not ask again before the user writes", false
  end
  if openings.refusals >= MOST_REFUSED then
    return "too many requests were refused: ask for no path before the user writes", false
  end
  if #openings.opened + #granted >= MOST_GRANTED then
    return "this run opened " .. tostring(MOST_GRANTED) .. " paths, and opens no more", false
  end
  -- What a start with it would refuse is refused before anyone is asked.
  local more: mut {string} = {}
  for _, each in ipairs(granted) do
    more[#more + 1] = each
  end
  more[#more + 1] = grant
  local config, config_why = config_of(r, with_grants(got, more), here)
  if config == nil then return config_why, false end
  local held_to, held_why = tools_policy(here, config)
  if held_to == nil then return tostring(held_why), false end
  local function yes(): string?, boolean
    granted[#granted + 1] = grant
    return nil, false
  end
  local function no(said: string): string?, boolean
    openings.refused[grant] = said
    openings.refusals = openings.refusals + 1
    return said, false
  end
  local function person(left?: string): string?, boolean
    if asker == nil then
      return no("nobody is there to ask: tell the user, who can start the session with --grant " .. grant .. "." ..
          (if judged ~= nil and left == AgentGrant.WRITTEN then ' Auto mode may open it to read ("r"), not to write.' else "" end))
    end
    local said = asker:once("the agent wants to " .. wanted.does,
      "Open it until this chat ends? What the agent left running then ends.", left)
    if said == nil then return "stopped", false end
    if said then return yes() end
    return no("the user did not allow it.")
  end
  if open ~= nil then return person("so far it is open for less") end
  if judged == nil or wanted.left ~= nil then return person(wanted.left) end
  local found = judged:judge("have the sandbox of the agent, which works in " .. Json.quote(TerminalText.escape(here, { strict_utf8 = true })) ..
      ", opened to " .. wanted.does)
  if found == nil then return "stopped", false end
  if found.answer == "ask" then return person("auto mode is not sure: " .. found.why) end
  if found.answer == "no" then return no("auto mode refused: " .. found.why) end
  return yes()
end

--- Runs `argv`, a session's command line, again in a child held to the
--- session's own policy: its exit code, or nil where the session runs
--- here (held already, or on macOS, which has no nest). Its standard
--- streams are relayed where a child that nests may not hold them (a
--- terminal, a file open for writing alone), and SIGHUP, SIGINT and SIGTERM are
--- passed on ([`cosmic.sandbox.held_run`]). Where the session cannot be held it runs
--- unheld for --sandbox off and an MCP server that runs unsandboxed or is reached at a socket
--- (saying why for the server), and is refused otherwise: so too where the
--- tools' policy or the MCP config fails to be read, as the run would read
--- it anew and go on unheld if it then could.
local function held(r: Run, got: Flags.Parsed, argv: {string}): integer?
  local from = r.from
  if r.io.env("COSMIC_AGENT_HELD") == "1" or Sandbox.on_macos() then return nil end
  local here = cwd(r)
  local name = argv[2] or "agent"
  local config, config_why = config_of(r, got, here)
  if config == nil then
    r.complain(name .. ": " .. config_why)
    return bare.refused
  end
  local tools, tools_why = tools_policy(here, config)
  if tools == nil then
    r.complain(name .. ": " .. tostring(tools_why))
    return bare.refused
  end
  if tools == false then return nil end
  local servers, servers_why = mcp_servers(r, got)
  if servers == nil then
    r.complain(name .. ": " .. servers_why)
    return bare.undone
  end
  local words, media = with_real_names(r, argv, here, tools)
  local holding = session_policy(r, got, here, tools, config, servers, media)
  local held_to = holding.policy
  if held_to == nil then
    if holding.unheld then
      r.complain("the session runs unheld: " .. holding.why)
      return nil
    end
    r.complain("the session's sandbox: " .. holding.why)
    return bare.undone
  end
  local program, missing = Proc.executable()
  if program == nil then
    r.complain("the session's sandbox: this program: " .. tostring(missing))
    return bare.undone
  end
  -- A kept key is in no environment ([`with_kept`]).
  local handed, hand_why = Auth.hand(r.io.env)
  if handed == nil then
    r.complain("the session's sandbox: " .. tostring(hand_why))
    return bare.undone
  end
  local start: Child.Options = { policy = held_to, cwd = here, fds = handed.fds, timeout_ns = Child.FOREVER }
  local ended: Child.Result? = nil
  local trouble: Failure? = nil
  local command = { program, table.unpack(words) }
  if answers(r, got) then
    -- Asked here and not in the session, which is held so that it cannot reach a host by itself.
    local openings: Openings = if from ~= nil then from.openings else
      { asker = if asks(r, got) then Ask.new() else nil end, judged = nil, first = argv, opened = {}, refused = {}, refusals = 0, said = 0 } end
    local asker = openings.asker
    local pipes, pipes_why = Auto.pipes(if from ~= nil then from.auto else judges(got) end)
    if pipes == nil then
      handed.release()
      r.complain("the session's sandbox: " .. tostring(pipes_why))
      return bare.undone
    end
    local last: Auto.Talk? = nil
    local function talk_now(): (Auto.Talk) | (nil, Failure)
      local talk, why = talk_of(r, got, pipes.said().id, last)
      last = talk
      if talk == nil then return nil, why end
      return talk
    end
    local judged = openings.judged or Auto.new(talk_now, pipes.note, asker)
    judged:moves(talk_now, pipes.note)
    openings.judged = judged
    local fds: mut {integer: integer} = {}
    for number, fd in pairs(handed.fds) do
      fds[number] = fd
    end
    for number, fd in pairs(pipes.fds) do
      fds[number] = fd
    end
    local granted: mut {string} = {}
    Poll.run(function()
      -- Each waits in a task of its own, so that one that the session gave up takes its question back.
      local waits: mut {integer: Poll.Task} = {}
      -- The paths are decided on one after the other.
      local one = Poll.lock("requests for paths wait in tasks")
      local function serve_request(request: Auto.Request)
        local path = request.question == ""
        if path and not one:acquire() then return end
        local _ <close> = Defer.new(function()
          if path then one:release() end
        end)
        local talk, _ = talk_now()
        local wrote = if talk ~= nil then Judge.said(talk.messages) else openings.said end
        if wrote ~= openings.said then
          openings.said, openings.refused, openings.refusals = wrote, {}, 0
        end
        local refused, already = granting(r, got, here, request, granted, openings, if pipes.said().auto then judged else nil end)
        pipes.answer(request.n, refused, already)
      end
      local requests = if opens(r, got) then Poll.spawn(function()
        while pipes.wait() do
          local said = pipes.said()
          while #said.requests > 0 do
            local request = table.remove(said.requests, 1)!
            waits[request.n] = Poll.spawn(function() serve_request(request) end)
          end
          while #said.cancelled > 0 do
            local task = waits[table.remove(said.cancelled, 1)!]
            if task ~= nil then task:cancel() end
          end
        end
      end) else nil end
      ended, trouble = HeldRun.run(command, { ...start, fds = fds,
        ask_connect = function(host: string, port: integer): Child.Approval?
          if pipes.said().auto then return judged:decide(host, port) end
          return if asker ~= nil then asker:decide(host, port) else nil end
        end },
        if asker == nil then nil else { open = function(): string? return asker:open() end,
          answer = function(line: string): boolean return asker:answer(line) end } end)
      if requests ~= nil then
        requests:cancel()
        local _, _ = requests:join()
        for _, task in pairs(waits) do
          task:cancel()
        end
      end
    end)
    local said = pipes.said()
    if from ~= nil then from.started = said.id ~= nil end
    pipes.release()
    local id = said.id
    local done = ended
    if done ~= nil and done.code == AGAIN and #granted > 0 and id ~= nil then
      handed.release()
      for _, grant in ipairs(granted) do
        openings.opened[#openings.opened + 1] = grant
      end
      r.again = { argv = opened_line(openings, r.io.err), granted = granted, id = id, auto = said.auto, openings = openings, started = false }
      return bare.ok
    end
  else
    ended, trouble = HeldRun.run(command, start)
  end
  handed.release()
  local result = ended
  if result == nil then
    local said = tostring(trouble)
    -- A wait that failed is of a session that started: not a refusal of its sandbox.
    if said:find("held run: wait", 1, true) == 1 then
      r.complain("the session: " .. said)
      return bare.undone
    end
    r.complain("the session's sandbox: " .. said)
    return bare.undone
  end
  local code = result.code or (128 + (result.signal or 0))
  -- The session wrote into a pipe, and ends by SIGPIPE or well: the loss is known here alone.
  if result.lost_output ~= nil then
    r.complain(result.lost_output)
    if code == 0 or result.signal == sys.SIGPIPE then return bare.undone end
  end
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
  local bind = got.values["--bind"]
  if bind ~= nil and bind:find("^[%x.:]+$") == nil then
    r.complain("serve: --bind takes a numeric address (0.0.0.0, 127.0.0.1, ::), not '" .. bind .. "'")
    return bare.refused
  end
  local program, missing = Proc.executable()
  if program == nil then
    r.complain("serve: this program: " .. tostring(missing))
    return bare.undone
  end
  local command: mut {string} = { program, "agent", "rpc" }
  local i = 3
  while i <= #argv do
    local word = argv[i] or ""
    i = i + 1
    if word == "--port" or word == "--bind" then
      i = i + 1
    elseif word:sub(1, 7) ~= "--port=" and word:sub(1, 7) ~= "--bind=" then
      command[#command + 1] = word
    end
  end
  return require("cmd.cosmic.agent_serve").main(command, port, r.complain, nil, bind)
end

--- Holds the lock of the marks in `locks`, which a run has while it makes
--- a mark or ends what marks left there find: one that another run is
--- ending, or has made and not yet locked, is not passed over or ended.
--- The descriptor to close; nil and why where the lock cannot be had.
local function marks_guard(locks: string): integer?, string
  local path = locks .. "/marks.lock"
  local guard, why = sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x180)
  if guard == nil then return nil, path .. ": " .. tostring(why) end
  local waited, wait_why = sys.flock(guard, "exclusive", 30000)
  if waited then return guard, "" end
  local _, _ = sys.close(guard)
  return nil, path .. ": " .. tostring(wait_why)
end

--- Ends what the marks in `locks` that no live run holds find: a run
--- keeps a file there of its mark's name, locked while it lives, and that
--- of one that was killed, or whose end failed, stays. Lines saying what
--- was ended; nil and why where a mark's processes could not be ended, or
--- the marks' lock not had.
local function end_left_marks(locks: string): {string}?, string
  local guard, guard_why = marks_guard(locks)
  if guard == nil then return nil, guard_why end
  local said: mut {string} = {}
  local names, _ = Fs.list(locks)
  for _, mark in ipairs(names or {}) do
    local path = locks .. "/" .. mark
    local fd: integer? = nil
    if Sandbox.is_mark(mark) then
      local opened, _ = sys.open(path, sys.O_RDWR)
      fd = opened
    end
    if fd ~= nil then
      local alone, _ = sys.flock(fd, "exclusive", 0)
      if alone then
        local ended, why = Sandbox.end_marked(mark)
        if ended == nil then
          local _, _ = sys.close(fd)
          local _, _ = sys.close(guard)
          return nil, "the processes an earlier run left could not all be ended: " .. tostring(why) ..
            "; restart the machine, or end the processes started under the sandbox"
        end
        if ended > 0 then
          said[#said + 1] = "ended " .. String.counted(ended, "process", "processes") ..
            " an earlier run left running"
        end
        local _, _ = Fs.remove(path)
      end
      local _, _ = sys.close(fd)
    end
  end
  local _, _ = sys.close(guard)
  return said, ""
end

--- A run's mark, the file of its name, and the descriptor that holds the
--- file locked.
local record Marked
  mark: string
  file: string
  lock: integer
end

--- A new mark for this run and its locked file in `locks`; nil and why
--- where none can be made.
local function new_mark(locks: string): Marked?, string
  local mark, why = Sandbox.mark()
  if mark == nil then return nil, tostring(why) end
  local guard, guard_why = marks_guard(locks)
  if guard == nil then return nil, guard_why end
  local file = locks .. "/" .. mark
  local fd, open_why = sys.open(file, sys.O_RDWR | sys.O_CREAT | sys.O_EXCL, 0x180)
  local locked, why_not = false, tostring(open_why)
  if fd ~= nil then
    local alone, lock_why = sys.flock(fd, "exclusive", 0)
    locked, why_not = alone, tostring(lock_why)
  end
  local _, _ = sys.close(guard)
  if fd ~= nil and locked then return { mark = mark, file = file, lock = fd }, "" end
  if fd ~= nil then
    local _, _ = sys.close(fd)
    local _, _ = Fs.remove(file)
  end
  return nil, file .. ": " .. why_not
end

--- Marks a run on macOS, whose commands and MCP servers may leave processes, as no namespace ends them. What a command
--- under --sandbox off leaves stays, as does what a server the mark does not find ([`AgentMcp.unmarked`]) leaves. Where
--- the mark cannot be had, or what an earlier run left cannot be ended, the run says so: false where it then may not go
--- on, as one under --sandbox `mode` "write" may not; else what is left is held as it was.
local function mark_run(r: Run, mode: string): boolean
  if not Sandbox.on_macos() then return true end
  local why = ""
  local data, data_why = Fs.data_dir("cosmic", { environment = r.environment })
  if data == nil then
    why = "no data directory: " .. tostring(data_why)
  else
    local locks = data .. "/agent"
    local made, made_why = Fs.mkdirs(locks, 0x1c0)
    if not made then
      why = locks .. ": " .. tostring(made_why)
    else
      local said, left_why = end_left_marks(locks)
      for _, line in ipairs(said or {}) do
        r.complain(line)
      end
      if said == nil then
        r.complain(left_why)
        if mode == "write" then return false end
      end
      local marked, mark_why = new_mark(locks)
      if marked ~= nil then
        r.mark, r.mark_file, r.mark_lock = marked.mark, marked.file, marked.lock
        return true
      end
      why = mark_why
    end
  end
  if mode == "write" then
    r.complain("no run starts under --sandbox write, as nothing would end a process that it leaves behind: " .. why)
    return false
  end
  r.complain("a process that the sandbox held and that is left behind is not ended with the run: " .. why)
  return true
end

--- The line a person types at the terminal `fd`, which does not show it; nil where they leave with Ctrl-C or Ctrl-D.
local function unseen(fd: integer): string?
  local before, _ = sys.tcgetattr(fd)
  if before == nil then return nil end
  local raw, _ = sys.tcraw(fd)
  if not raw then return nil end
  local line = ""
  local left: boolean? = nil
  while left == nil do
    local chunk, _, errno = sys.read(fd, 4096)
    if chunk == "" or (chunk == nil and errno ~= sys.EINTR) then left = true end
    for c in (chunk or ""):gmatch(".") do
      if c == "\r" or c == "\n" then
        left = false
        break
      elseif c == "\3" or c == "\4" then
        left = true
        break
      elseif c == "\127" or c == "\8" then
        line = line:sub(1, -2)
      elseif c > "\31" then
        line = line .. c
      end
    end
  end
  local _, _ = sys.tcsetattr(fd, before)
  return if left == true then nil else line end
end

--- `cosmic agent key github`: signs in by the code of the GitHub App whose client id is `given`, or of the one signed in by
--- before, and keeps the sign-in in the file `path`.
local function github_key(r: Run, path: string, given?: string): integer
  local kept, why = Keys.read(path)
  if kept == nil then
    r.complain("key: " .. tostring(why))
    return bare.undone
  end
  local client = given or GithubSignIn.client(kept[Keys.GITHUB] or "")
  if client == nil or not GithubSignIn.is_client(client) then
    r.complain("key: name the GitHub App to sign in by, with its client id: cosmic agent key github --app Iv23li... " ..
        "(an App of yours, from https://github.com/settings/apps, with device flow on, and Contents and Pull requests to write)")
    return bare.refused
  end
  local got, refused = GithubSignIn.ask(client, { timeout_ns = Clock.seconds(30) }, function(code: string, url: string)
    r.io.err("Open " .. url .. " and enter the code " .. code .. "\nThis waits until you have. Ctrl-C ends it.")
  end)
  if got == nil then
    r.complain("key: " .. tostring(refused) .. "; nothing is kept")
    return bare.undone
  end
  local saved, unsaved = Keys.keep(path, Keys.GITHUB, got)
  if saved == nil then
    r.complain("key: " .. tostring(unsaved))
    return bare.undone
  end
  return bare.written(r.complain, r.io.out("Signed in, kept in " .. path .. ". Agents push branches and open pull requests as you, " ..
      "where the App is installed. The agent's sandboxed tools cannot read it.\n"))
end

--- `cosmic agent key [provider]`: keeps a provider's key ([`Keys`]), forgets it, or with no provider says which are set.
local function key(r: Run, got: Flags.Parsed): integer
  local path = Keys.path(r.io.env)
  if path == nil then
    r.complain("key: HOME is not set")
    return bare.undone
  end
  local provider = got.words[1]
  if provider == nil then
    if got.set["--clear"] == true then
      r.complain("key: --clear needs one of " .. table.concat(Keys.PROVIDERS, ", ") .. ", github")
      return bare.refused
    end
    local kept, why = Keys.read(path)
    if kept == nil then
      r.complain("key: " .. tostring(why))
      return bare.undone
    end
    local lines: mut {string} = {}
    for _, name in ipairs(Keys.PROVIDERS) do
      local variable = assert(Keys.VARIABLES[name])
      lines[#lines + 1] = KeyWords.row(name, if (r.io.env(variable) or "") ~= "" then "set by " .. variable
        elseif kept[name] ~= nil then "kept in " .. path else "" end)
    end
    lines[#lines + 1] = KeyWords.row(Keys.GITHUB, if (r.io.env("GITHUB_TOKEN") or "") ~= "" then "set by GITHUB_TOKEN"
      elseif (r.io.env("GITHUB_APP_CLIENT_ID") or "") ~= "" then "set by GITHUB_APP_CLIENT_ID"
      elseif kept[Keys.GITHUB] ~= nil then "signed in, kept in " .. path else "" end)
    return bare.written(r.complain, r.io.out(table.concat(lines)))
  end
  local variable = Keys.VARIABLES[provider]
  if provider == Keys.GITHUB and #got.words == 1 and got.set["--clear"] ~= true then
    return github_key(r, path, got.values["--app"])
  end
  if got.values["--app"] ~= nil then
    r.complain("key: --app names the GitHub App of `key github`")
    return bare.refused
  end
  if variable == nil or #got.words > 1 then
    r.complain(KeyWords.WANTS)
    return bare.refused
  end
  local given: string? = nil
  if got.set["--clear"] ~= true then
    -- What trades the code of a sign-in for a key: OpenRouter's alone.
    local pkce: Oauth.Pkce? = nil
    if r.io.tty() then
      if provider == "openrouter" then
        local made, why = Oauth.pkce()
        if made == nil then
          r.complain("key: " .. tostring(why))
          return bare.undone
        end
        pkce = made
        r.io.err(KeyWords.question(provider, OpenRouterSignIn.url(made.challenge, "cosmic agent")))
      else
        r.io.err(KeyWords.question(provider))
      end
      given = unseen(Fs.stdin.fd)
    else
      given = r.io.read_line("")
    end
    if given == nil then
      r.complain(KeyWords.NONE_GIVEN)
      return bare.undone
    end
    local trimmed = String.trim(given)
    if pkce ~= nil and trimmed ~= "" then
      local traded, why = OpenRouterSignIn.key(trimmed, pkce.verifier, { timeout_ns = Clock.seconds(30) })
      if traded == nil then
        r.complain(KeyWords.refused(tostring(why)))
        return bare.undone
      end
      trimmed = traded
    end
    given = trimmed
    local fault = Keys.fault(provider, trimmed)
    if fault ~= nil then
      r.complain(KeyWords.refused(fault))
      return bare.undone
    end
  end
  local kept, why = Keys.keep(path, provider, given)
  if kept == nil then
    r.complain("key: " .. tostring(why))
    return bare.undone
  end
  local said = if given == nil then KeyWords.FORGOTTEN else KeyWords.kept(provider, path) end
  return bare.written(r.complain, r.io.out(said))
end

--- The models of OpenRouter ([`OpenRouter.models`]), or nil and why they cannot be had.
local function openrouter_models(r: Run): {string}?, string
  local why = "the list could not be read"
  local names = OpenRouter.models(function(path: string): string?
    -- With no key: the list is the same for all.
    local url = OpenRouter.base_url(r.io.env) .. path
    local how: Http.OpenOptions = { method = "GET", timeout_ns = Clock.seconds(30), connect_timeout_ns = Clock.seconds(10) }
    local send = r.io.send
    local status: integer? = nil
    local body: Stream.Reader? = nil
    local refused: Failure? = nil
    if send ~= nil then
      local reply, send_why = send(url, how)
      if reply ~= nil then status, body = reply.status, reply.body else refused = send_why end
    else
      local reply, open_why = Http.open(url, how)
      if reply ~= nil then status, body = reply.status, reply else refused = open_why end
    end
    if status == nil or body == nil then
      why = tostring(refused)
      return nil
    end
    local text, read_why = Stream.read_all(body)
    local _, _ = body:close()
    if status ~= 200 then
      why = "HTTP " .. tostring(status)
      return nil
    end
    if text == nil then why = tostring(read_why) end
    return text
  end)
  if names == nil then return nil, why end
  return names, ""
end

--- `cosmic agent model [name]`: chooses the model of fresh sessions ([`Choice`]), forgets it, or with no name lists those
--- there are.
local function model(r: Run, got: Flags.Parsed): integer
  local path = Choice.path(r.io.env)
  if path == nil then
    r.complain("model: HOME is not set")
    return bare.undone
  end
  local name = got.words[1]
  local clear, json = got.set["--clear"] == true, got.set["--json"] == true
  if #got.words > 1 or (clear and (name ~= nil or json)) or (name ~= nil and json) then
    r.complain("model: takes one name, or --clear, or --json; " .. Flags.usage(Verb, "cosmic agent", { "model" }))
    return bare.refused
  end
  if clear then
    local gone, why = Choice.keep(path)
    if gone == nil then
      r.complain("model: " .. tostring(why))
      return bare.undone
    end
    return bare.written(r.complain, r.io.out("Forgotten: a fresh session asks the first provider whose key is set.\n"))
  end
  local signed = signed_in(r)
  if #signed == 0 then
    r.complain("model: there is no key for a model: cosmic agent key keeps one")
    return bare.undone
  end
  local on, stop: Backend?, Stop? = nil, nil
  if name ~= nil then on, stop = backend(r, naming_model(r, got, name)) end
  local unread = ""
  local rows: {Model.Row} = {}
  -- Of OpenRouter alone the names are not known here.
  if on == nil or on.provider.name == "openrouter" then
    rows = Model.rows(signed, function(): {string}?
      local names, why = openrouter_models(r)
      if names == nil then
        unread = why
        r.complain("model: the models of OpenRouter: " .. why)
      end
      return names
    end)
  end
  if name == nil then
    on = backend(r, got)
    local now = if on ~= nil then on.model else "" end
    local lines: mut {string} = {}
    local all: mut {Model.Row} = {}
    if on ~= nil and not Model.names(rows, now, on.provider.name) then
      -- One that is chosen by its full name, or that the list does not hold.
      all[1] = { name = now, model = now, provider = on.provider.name }
    end
    for _, row in ipairs(rows) do
      all[#all + 1] = row
    end
    for _, row in ipairs(all) do
      local fresh = on ~= nil and row.model == now and row.provider == on.provider.name
      lines[#lines + 1] = if json then assert(Json.encode({ name = row.name, model = row.model, provider = row.provider, fresh = fresh })) .. "\n"
        else (if fresh then "* " else "  " end) .. row.name .. (if row.model ~= row.name then "  " .. row.model else "" end) ..
          "  " .. row.provider .. "\n" end
    end
    return bare.written(r.complain, r.io.out(table.concat(lines)))
  end
  if on == nil or (on.provider.name == "openrouter" and unread == "" and not Model.has(rows, name)) then
    local like = Model.like(rows, name)
    if like == "" and stop ~= nil then
      r.complain("model: " .. stop.why)
      return stop.code
    end
    r.complain("model: there is no model " .. bare.shown(name) ..
        (if like ~= "" then "; do you mean " .. like .. "?" else " that takes tools: cosmic agent model lists them" end))
    return bare.refused
  end
  local kept, why = Choice.keep(path, name)
  if kept == nil then
    r.complain("model: " .. tostring(why))
    return bare.undone
  end
  return bare.written(r.complain, r.io.out("Fresh sessions ask " .. on.model .. ", by " .. on.provider.name .. ". One that is there goes on " ..
      "with its own model, until --model or /model names another." .. (if Choice.fits(name, r.io.env) then "" else
        " But COSMIC_AGENT_PROVIDER names another provider, whose own model is asked while it is set." end) .. "\n"))
end

--- `cosmic agent outgoing`: reads the repository of the working directory for a push that the agent makes, in the
--- sandbox of its commands ([`Tools.reads`]). Standard input is what is asked, as JSON; the answer is a line of JSON, and
--- after it the pack, where one is asked for.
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
  local repo, open_why = Git.open(cwd(r), { plain = true })
  if repo == nil then return failed(open_why) end
  local found, why = AgentGithub.read(repo, { head = Json.string_of(asked["head"]), old = Json.string_of(asked["old"]),
    haves = haves, tells = asked["tells"] == true, packs = asked["packs"] == true })
  if found == nil then return failed(why) end
  local answer, encode_why = Json.encode({ head = found.head, default = found.default or Json.null, given = found.given or Json.null,
    unread = found.unread or Json.null })
  if answer == nil then return failed(encode_why) end
  return bare.written(r.complain, r.io.out(answer .. "\n" .. (found.pack or "")))
end

local SUBCOMMANDS <const>: {string: function(Run, Flags.Parsed): integer} = {
  ask = ask, chat = chat, resume = resume, rpc = rpc, sessions = sessions, show = show, prompt = prompt, policy = policy,
  worker = worker, outgoing = outgoing, key = key, model = model,
}

--- A token of the sign-in to GitHub that is kept in the file `path`: a new one where it ends soon, which is kept there first,
--- as what makes the next is in it.
local function github_token(path: string): (string) | (nil, Failure)
  -- With no lock where nothing is to be written: the directory may be read-only.
  local now, _ = Keys.read(path)
  local lasting = GithubSignIn.lasting(if now ~= nil then now[Keys.GITHUB] or "" else "" end)
  if lasting ~= nil then return lasting end
  local token = ""
  local kept, why = Keys.change(path, Keys.GITHUB, function(before: string): (string) | (nil, Failure)
    local got, refused = GithubSignIn.fresh(before, { timeout_ns = Clock.seconds(10) })
    if got == nil then return nil, refused end
    token = got.token
    return got.kept
  end)
  if kept == nil then return nil, why end
  return token
end

--- `io` with the keys that `cosmic agent key` keeps in what its `env` reads, where that has no credential of their
--- provider. The process's environment is not given them, so that nothing it starts inherits one, under `--sandbox off`
--- too.
local function with_kept(io: verb.Io, complain: function(line: string)): verb.Io
  if io.env("COSMIC_AGENT_HELD") == "1" then
    -- A run held already was handed them ([`Auth.take`]).
    local handed: mut {string: string} = {}
    for provider in (io.env(KEPT) or ""):gmatch("%a+") do
      local name = Keys.VARIABLES[provider] or ""
      local value = Env.get(name)
      if value ~= nil then
        handed[name] = value
        assert(Env.set(name, nil))
      end
    end
    return { ...io, env = function(name: string): string? return handed[name] or io.env(name) end }
  end
  local path = Keys.path(io.env)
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
      if name == KEPT then return table.concat(names, " ") end
      return unset[name] or io.env(name)
    end }
  end
  names[#names + 1] = Keys.GITHUB
  -- Asked of GitHub once a run needs it, as its token may have ended.
  local asked = false
  local token: string? = nil
  local function github(): string?
    if asked then return token end
    asked = true
    local got, refused = github_token(path)
    if got == nil then
      complain(tostring(refused) .. "; this run goes on without GitHub (cosmic agent key github signs in again)")
    end
    token = got
    return got
  end
  return { ...io, env = function(name: string): string?
    if name == KEPT then return table.concat(names, " ") end
    if name == "GITHUB_TOKEN" then return github() end
    return unset[name] or io.env(name)
  end }
end

--- `io` with the model that `cosmic agent model` keeps as what its `env` reads of [`CHOSEN`], and nil where there is none.
local function with_chosen(io: verb.Io, complain: function(line: string)): verb.Io
  local choice: string? = nil
  if io.env("COSMIC_AGENT_HELD") == "1" then
    -- The starter read it, and its file is out of reach here.
    choice = io.env(CHOSEN)
  else
    local path = Choice.path(io.env)
    if path == nil then return io end
    local read, why = Choice.read(path)
    if read == nil then
      complain("the chosen model: " .. tostring(why) .. "; cosmic agent model --clear forgets it")
    elseif read is string then
      choice = read
    end
  end
  if choice == "" then choice = nil end
  return { ...io, env = function(name: string): string?
    if name == CHOSEN then return choice end
    return io.env(name)
  end }
end

--- Runs the subcommand Flags.dispatch read (`read`), as [`verb.run`] says.
local function run_read(read: verb_spec.Read, io?: verb.Io, from?: Again, nexts?: mut {Again}): integer
  local given = io or standard
  local complain = bare.complainer("agent", given.err)
  -- The process's own run takes the secrets another agent handed it, and
  -- moves its own out of the memory another process reads of its
  -- environment (D077: on macOS any process of the user that no sandbox
  -- holds reads it through KERN_PROCARGS2), before anything starts.
  if io == nil then
    local taken, take_why = Auth.take()
    if taken == nil then
      complain("the credentials: " .. tostring(take_why))
      return bare.undone
    end
  end
  local sub = assert(read.path[1], "Flags.dispatch refuses a line that names no subcommand")
  if io == nil then Auth.hide_secrets() end
  local to = if SESSIONS[sub] == true or sub == "prompt" or sub == "policy" or sub == "model" then with_kept(given, complain) else given end
  if SESSIONS[sub] == true or (sub == "model" and read.line.set["--clear"] ~= true) then
    to = with_chosen(to, complain)
  end
  local parsed, argv = read.line, read.argv
  -- An unset shell variable gives these an empty value, which names nothing or, for --grant, the working directory.
  for _, option in ipairs({ "--audio", "--connect", "--grant", "--image", "--mcp", "--run-text" }) do
    for _, value in ipairs(parsed.all[option] or {}) do
      if value == "" then
        complain(sub .. ": " .. option .. ": an empty value; " .. Flags.usage(Verb, "cosmic agent", { sub }))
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
  local going = if to.env("COSMIC_AGENT_HELD") == "1" then to.env(GOES_ON) else nil end
  if going ~= nil and going ~= "" then
    r.again_id = math.tointeger(tonumber(going:match("^%d+") or ""))
    r.auto = going:find(" on", 1, true) ~= nil
  end
  if sub == "serve" then return serve(r, parsed, argv) end
  -- Before anything is read, whether or not a sandbox holds this run: an earlier one's commands may have left a link.
  -- A session held already was judged as it started, and may not see there whose a link is.
  local judged = (SESSIONS[sub] == true or sub == "prompt") and to.env("COSMIC_AGENT_HELD") ~= "1"
  local planted = if judged then planted_file(r, parsed, cwd(r)) else "" end
  if planted ~= "" then
    complain(sub .. ": " .. planted)
    return bare.refused
  end
  -- A session held already was told as it started, and `policy` lists them.
  if SESSIONS[sub] == true and to.env("COSMIC_AGENT_HELD") ~= "1" and from == nil then
    for _, line in ipairs(left_out(r, parsed)) do
      complain(line)
    end
  end
  if SESSIONS[sub] == true and to.env("COSMIC_AGENT_HELD") ~= "1" and
      not mark_run(r, parsed.values["--sandbox"] or "write") then
    return bare.undone
  end
  -- What the mark finds is ended even where the run raises.
  local ran, code = pcall(function(): integer
    if SESSIONS[sub] == true and io == nil then
      local held_code = held(r, parsed, argv)
      if held_code ~= nil then return held_code end
    end
    local go = assert(SUBCOMMANDS[sub])
    if SESSIONS[sub] ~= true or not (answers(r, parsed) or (to.env(JUDGE_AT) or "") ~= "") then
      return go(r, parsed)
    end
    -- In a run of its own, where the relay of the session's commands is served until their worker ends.
    local ended: integer = bare.undone
    Poll.run(function() ended = go(r, parsed) end)
    return ended
  end)
  local mark, mark_file = r.mark, r.mark_file
  if mark ~= nil and mark_file ~= nil then
    local ended, end_why = Sandbox.end_marked(mark)
    if ended == nil then
      complain("the processes the run left could not all be ended: " .. tostring(end_why) .. "; the next run ends them first")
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

--- [`run_read`], and again for as long as its session is to be started again with one more path open.
local function run_all(read: verb_spec.Read, io?: verb.Io): integer
  local nexts: mut {Again} = {}
  local code = run_read(read, io, nil, nexts)
  while true do
    local from = table.remove(nexts, 1)
    if from == nil then return code end
    code = verb_spec.run("agent", Verb, from.argv, function(next_read: verb_spec.Read): integer
      return run_read(next_read, io, from, nexts)
    end, function(_: string) end, (io or standard).err)
    if #from.granted > 0 and not from.started and (code == bare.undone or code == bare.refused) then
      local without = table.concat(from.granted, ", ");
      (io or standard).err("cosmic: agent: the session does not start with " .. without .. ": it goes on without")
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
        from.openings.refused[grant] = "the sandbox did not start with it, or with what was opened beside it."
      end
      nexts[1] = { ...from, argv = opened_line(from.openings, (io or standard).err), granted = {}, started = false }
    end
  end
end

--- `cosmic agent <subcommand> ...`: runs it and returns the exit code:
--- 0 ok, 1 a turn that was stopped or spent its budget, 2 a command line
--- it refuses, 5 a request that failed, a session it cannot start or
--- output that was lost. `argv` is the command line, `agent` at slot 1.
--- `io` is where it reads and writes; the process's own when nil.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("agent", Verb, argv, function(read: verb_spec.Read): integer
    return run_all(read, io)
  end, function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `agent` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no
--- tree, so it is never stale-checked.
verb.spec = {
  name = "agent",
  guide = "more quick tools",
  tests = { "cmd.cosmic.agent_test", "cmd.cosmic.agent_ask_test", "cmd.cosmic.agent_grant_test", "cmd.cosmic.agent_held_test", "cmd.cosmic.agent_mark_test", "cmd.cosmic.agent_serve_test" },
  parsed = function(read: verb_spec.Read): integer return run_all(read) end,
  bare = true,
  exits = "`agent` prints the model's words or its events, and nothing after; it exits 0 when it did what was asked, 1 when a turn was stopped or spent its budget, or there is no session to show, 2 when it refuses its command line, 5 when a request failed, a file or the sessions database could not be read, a session could not start, or what it prints could not be written.",
  passthrough = "its output is the model's words, so its exit status is the verdict (cmd/cosmic/agent_test.tl)",
}

return verb
