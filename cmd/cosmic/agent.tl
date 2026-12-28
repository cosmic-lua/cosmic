--- `cosmic agent` is a small coding agent modeled after pi. It talks to Claude through the Messages API with one
--- tool, run, which checks and runs snippets in the cosmic environment. Snippets run in a sandbox; they read, write
--- and edit files, run programs allowed by --commands, and query kept state. The agent starts `cosmic agent worker`
--- ([`cmd.cosmic.agent_worker`]) to run snippets. [`cosmic.agent`] runs the loop; this module parses the command
--- line, opens the sessions database, and writes the model's output.
---
--- `cosmic agent ask [prompt...]` runs one prompt to completion, using the given words or all of standard input.
--- `chat` reads one prompt per line in a single conversation until `/exit` or end of standard input. `resume`
--- finishes an unfinished turn. `rpc` runs one session for another program, and `serve` shows a session as a web
--- page.
---
--- ask, chat, rpc and serve start a new session by default. `--continue` resumes the newest session in the working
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
--- On Linux, ask, chat, resume and rpc run the session itself in a sandbox. The agent restarts itself inside a session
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
--- `ask --json` and `rpc` print events instead, one JSON object per line, each emitted after its state is saved
--- (except deltas):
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
--- Like `cosmic json`, it prints no summary: standard output holds only the model's output or events. Exit codes: 0
--- on success, 1 when an ask or resume turn is stopped or exhausts its budget, 2 on invalid arguments, and 5 when a
--- turn fails, a session cannot start (no credential or no such session), or output is lost. chat and rpc continue
--- past a failed turn and report the reason on standard error or in the end event. Errors go to standard error as
--- `cosmic: agent: ...`. Its `spec` (cmd/cosmic/verb_spec.tl) is `bare`.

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
local Ip = require("cosmic.net.ip")
local Judge = require("cosmic.agent.judge")
local KeyWords = require("cmd.cosmic.agent_key_words")
local Keys = require("cosmic.agent.keys")
local Gemini = require("cosmic.agent.gemini")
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
local Terminal = require("cosmic.terminal")
local TerminalText = require("cosmic.terminal_text")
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

  --- Signal hold for one turn.
  record Hold
    --- The signal caught since the hold began, or 0.
    caught: function(): integer
    --- Ends the hold, without acting on what it caught.
    release: function()
  end

  --- Where `run` reads and writes; replaced in tests.
  record Io is bare.Io
    --- Reads the next line from standard input, showing `prompt` first if standard input is a terminal. Returns nil
    --- at end of input.
    read_line: function(prompt: string): string?
    --- Waits at most `ns` nanoseconds for a whole line or end of input on standard input. Returns whether one arrived
    --- for [`read_line`] to read. When nil, [`read_line`] is used alone without waiting.
    wait?: function(ns: integer): boolean
    --- Returns the current time as [`Clock.now_ns`] does. Defaults to [`Clock.now_ns`] when nil.
    now?: function(): integer
    --- Reads all of standard input ([`Flags.read`] of "-"), or returns nil and an error message if reading fails.
    read_all: function(): string?, string
    --- Returns the next whole line typed while the model works, without waiting, or nil if no whole line is ready
    --- yet.
    typed: function(): string?
    --- Holds SIGHUP, SIGINT and SIGTERM while a turn runs ([`Signal.guard`]).
    hold: function(): verb.Hold
    --- Whether a person types into standard input.
    tty: function(): boolean
    --- The environment variable `name`.
    env: function(name: string): string?
    --- Opens the API's requests. Defaults to [`Http.open`] when nil.
    send?: Agent.Send
    --- Starts the run's worker. When nil, defaults to [`Worker.new`] running `cosmic agent worker` from this
    --- program's own file.
    worker?: function(): Worker.Set
  end
end

-- Unread bytes from standard input: `pending` followed by the chunks in `unended`. While `unended` is non-empty,
-- neither `pending` nor any chunk in `unended` contains a newline. This joins multi-megabyte lines (such as an rpc
-- prompt with images) once instead of on every chunk.
local pending = ""
local unended: mut {string} = {}

--- Joins `unended` to `pending`.
local function join_pending()
  if #unended == 0 then return end
  pending = pending .. table.concat(unended)
  unended = {}
end

-- Total time a turn waits for the rest of a partial line. Each byte received earns back a microsecond, so an upload
-- of 1 MB a second or faster is read to its end, while a stalled or trickling client delays a turn by about half a
-- second per line. A single call also reads for at most that long, so signals and a tool asking meanwhile are
-- handled.
local LINE_WAIT_NS <const> = Clock.ms(500)
local BYTE_EARNS_NS <const> = 1000
-- Remaining LINE_WAIT_NS budget for the current partial line.
local line_wait_ns = LINE_WAIT_NS

--- Waits for and reads the next chunk from standard input. Returns false at end of input.
local function take_chunk(): boolean
  local chunk, _ = Fs.stdin:read(64 * 1024)
  if chunk == nil or chunk == false then return false end
  unended[#unended + 1] = chunk
  line_wait_ns = math.min(LINE_WAIT_NS, line_wait_ns + #chunk * BYTE_EARNS_NS)
  if chunk:find("\n", 1, true) ~= nil then join_pending() end
  return true
end

--- Removes and returns the leading whole line from `pending`, or returns nil if `pending` has no newline.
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
    -- Lets other tasks in a chat that asks continue while waiting.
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
    -- Return true at end of input so read_line sees it.
    if not take_chunk() then return true end
  end
  return true
end

--- Reads a partial line to its end while data keeps arriving (LINE_WAIT_NS). A pipe holds 64 KiB, so a multi-megabyte
--- line would otherwise need one turn step per chunk, leaving an abort behind it unread. The wait blocks the thread
--- without yielding to other tasks: tool calls also poll here, and if one chunk woke two tasks, the second would
--- block in its read.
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
      -- Ctrl-C stops only the current turn. SIGTERM is re-delivered when the guard closes, ending the run once the
      -- turn is kept.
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

--- Writes `line` followed by a newline to standard output. A failed write does not stop the turn because tools may be
--- running; the run's exit status reports it ([`logger.verdict`]).
local function say(io: verb.Io, line: string)
  local _, _ = io.out(line .. "\n")
end

--- Returns a line writer using [`say`] on `io`, for [`Show`].
local function liner(io: verb.Io): function(line: string)
  return function(line: string) say(io, line) end
end

--- Formats `n` tokens in short form: 950, 12.3k, 1.2M.
local function tokens(n: integer): string
  if n < 1000 then return tostring(n) end
  if n < 1000000 then return string.format("%.1fk", n / 1000) end
  return string.format("%.1fM", n / 1000000)
end

--- Returns the build identifier sent with each request: the prefix of this binary's SHA-256 (printed in full by
--- `cosmic --version`), or "" if it cannot be read.
local function build(): string
  local path, _ = Proc.executable()
  if path == nil then return "" end
  local digest, _ = Hash.hex_file("sha256", path)
  return if digest ~= nil then digest:sub(1, 12) else "" end
end

--- Path requests for a session across all starts of one run.
local record Openings
  --- Prompts the user; nil when nobody is at the terminal.
  asker?: Ask.Asker
  --- The judge, with what it refused so far.
  mut judged?: Auto.Judged
  --- The initial command line and the grants opened since then.
  first: {string}
  mut opened: mut {string}
  --- Refusal reasons by grant since the user's last message, and the count of those requests.
  mut refused: mut {string: string}
  mut refusals: integer
  --- Number of user messages at that point.
  mut said: integer
end

--- State for restarting a held session after it is granted a path.
local record Again
  --- The previous command line with an added `--grant` for each new path.
  argv: {string}
  --- New grants for when the session does not start with them, or empty when it continues without them.
  granted: {string}
  --- The session.
  id: integer
  --- Whether auto mode is on.
  auto: boolean
  openings: Openings
  --- Whether the session has reported its id.
  mut started: boolean
end

--- Exit status a held session returns to request a restart after being granted a path. Only its starter sees this
--- status.
local AGAIN <const> = 86

--- One run of the verb: its I/O and environment values.
local record Run
  io: verb.Io
  complain: function(line: string)
  --- Environment variables read by Fs.data_dir and Fs.cache_dir.
  environment: {string: string}
  --- Whether it is the `chat` subcommand.
  chats: boolean
  --- Whether the session can restart with an additional granted path ([`cmd.cosmic.agent_grant`]). False if the
  --- session still reads from a pipe, which the next start would not receive.
  opens: boolean
  --- Restart state passed in when the starter restarts a session.
  from?: Again
  --- Restart state to use after the session is granted a path.
  mut again?: Again
  --- Session ID to resume in a restarted session.
  mut again_id?: integer
  --- On macOS, a marker placed in each policy ([`Sandbox.mark`]) to identify processes started by the run's commands
  --- and sandboxed MCP servers so they can be terminated when the run ends.
  mut mark?: string
  --- Lock file named after `mark` and the descriptor holding it locked while the run is active, so other runs can
  --- tell a live mark from a stale one.
  mut mark_file?: string
  mut mark_lock?: integer
  --- Prompts a chat asks directly when its session runs unheld ([`Ask`]).
  mut asker?: Ask.Asker
  --- Whether auto mode is on after `/auto` sets it; nil when only `--auto` controls it.
  mut auto?: boolean
  --- Tells the starter of a held session that auto mode is on or off.
  mut tell_auto?: function(on: boolean)
  --- Channel for a held session to communicate with its starter.
  mut starter?: Auto.Held
  --- Returns the judge's decisions since the last call.
  mut notes?: function(): {Auto.Note}
  --- The session itself when it runs unheld, once created.
  mut judged?: Agent.Session
end

--- Returns whether the run is a chat that asks about refused hosts ([`Ask`]): a chat on a terminal whose tools are
--- sandboxed without full network access.
local function asks(r: Run, got: Flags.Parsed): boolean
  return r.chats and r.io.tty() and got.values["--sandbox"] ~= "off" and got.set["--network"] ~= true
end

--- Returns whether a judge decides in the user's place if a command may connect to an ungranted host ([`Auto`]).
local function judges(got: Flags.Parsed): boolean
  return got.set["--auto"] == true
end

--- Returns whether auto mode is currently on (`/auto` toggles it in a chat).
local function auto_on(r: Run, got: Flags.Parsed): boolean
  local said = r.auto
  return if said ~= nil then said else judges(got) end
end

--- Returns whether a user, a judge, or both decide on hosts refused to a command.
local function answers(r: Run, got: Flags.Parsed): boolean
  return asks(r, got) or judges(got)
end

--- Returns whether a snippet may request a path grant: someone can decide and the session can restart.
local function opens(r: Run, got: Flags.Parsed): boolean
  return r.opens and answers(r, got) and got.values["--sandbox"] ~= "off"
end

--- The working directory.
local function cwd(r: Run): string
  local here, _ = Fs.absolute(".")
  return here or r.io.env("PWD") or "."
end

--- Returns the path to the sessions database, or nil and a failure.
local function store_path(r: Run): (string) | (nil, Failure)
  local dir, why = Fs.data_dir("cosmic", { environment = r.environment })
  if dir == nil then return nil, Failure.within(why, "no data directory") end
  return dir .. "/agent/sessions.db"
end

--- Opens and returns the sessions database, or nil and a failure.
local function store(r: Run): (Sqlite.Handle) | (nil, Failure)
  local path, why = store_path(r)
  if path == nil then return nil, why end
  return Sessions.open(path)
end

--- Returns the module paths allowed by `--modules` ([`Worker.Options`] `modules`): nil when omitted, or {} for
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
          return nil, "--modules: " .. trimmed .. " is not a directory; each item must be cosmic, a directory, or none alone"
        end
      end
      out[#out + 1] = trimmed
    end
  end
  if none and #out > 0 then
    return nil, "--modules: none loads no code and must be used alone; remove it or the other items"
  end
  return out, ""
end

--- Returns the persistent home directory for commands under the agent's cache, which [`Fs.cache_dir`] creates and
--- restricts to its owner. Returns nil if no cache directory is available.
local function sandbox_home(r: Run): string?
  local dir, _ = Fs.cache_dir("agent", { environment = r.environment })
  if dir == nil then return nil end
  return dir .. "/home"
end

--- Returns the user's cosmic cache directory whether or not it exists, or nil if none can be determined.
local function cosmic_cache(r: Run): string?
  local cache, _ = Fs.cache_dir("agent", { environment = r.environment, make = false })
  return if cache ~= nil then Fs.dirname(cache) else nil end
end

--- Returns the default MCP config path: `$XDG_CONFIG_HOME/cosmic/mcp.json`, or `$HOME/.config/cosmic/mcp.json`
--- otherwise.
local function mcp_config(r: Run): string
  local base = r.io.env("XDG_CONFIG_HOME") or ""
  if base:sub(1, 1) ~= "/" then base = (r.io.env("HOME") or "") .. "/.config" end
  return base .. "/cosmic/mcp.json"
end

--- Returns the MCP servers from `got`'s `--mcp` file, or from the default config if it exists, or an empty list.
--- Returns nil and an error message on failure.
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

--- Environment variable passed to a held session listing providers using a stored key instead of a user-set one.
local KEPT <const> = "COSMIC_AGENT_KEPT"

--- Environment variable passed to a held session naming the model chosen with `cosmic agent model` ([`with_chosen`]).
local CHOSEN <const> = "COSMIC_AGENT_CHOSEN"

--- Environment variable telling a held session it was restarted, carrying its id and whether auto mode is on.
local GOES_ON <const> = "COSMIC_AGENT_GOES_ON"

--- Returns the value for GOES_ON, or "" for a session's first start.
local function goes_on(r: Run): string
  local from = r.from
  return if from == nil then "" else tostring(from.id) .. (if from.auto then " on" else " off" end) end
end

--- Resolves `path` even when only a prefix exists: resolves its nearest existing ancestor to its real path and
--- appends the remaining components as written, so symlinks along the way (such as macOS's /var) are resolved.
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

--- Returns paths that tools cannot access, even through PATH or grants: cosmic's data and cache directories, the
--- default and `named` MCP config directories, the stored keys file, and secret files named by the environment.
local function kept_out(r: Run, named?: string): {string}
  local out: mut {string} = {}
  local data, _ = Fs.data_dir("cosmic", { environment = r.environment, make = false })
  if data ~= nil then out[#out + 1] = data end
  local cache = cosmic_cache(r)
  if cache ~= nil then out[#out + 1] = cache end
  -- Block both the default and --mcp config directories and their symlink targets: a tool that could write the config
  -- would control what the next session starts and with what permissions.
  local configs: mut {string} = { mcp_config(r) }
  if named ~= nil then configs[#configs + 1] = named end
  for _, config in ipairs(configs) do
    local absolute = if config:sub(1, 1) == "/" then config else cwd(r) .. "/" .. config end
    out[#out + 1] = Fs.dirname(absolute)
    local real, _ = Fs.absolute(absolute)
    if real ~= nil then out[#out + 1] = Fs.dirname(real) end
  end
  -- The stored keys file sits beside the default config and may also be a symlink elsewhere.
  local keys = Keys.path(r.io.env)
  local real_keys, _ = Fs.absolute(keys or "")
  if keys ~= nil and real_keys ~= nil then out[#out + 1] = real_keys end
  -- Block secret files named by the environment so no requested grant can open them. Files inside the working
  -- directory are already accessible to tools.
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

--- Parses a --grant `text` with `~` expanded to HOME and the path made absolute without following symlinks.
--- [`Policy.of`] resolves symlinks and rejects planted ones.
local function grant_of(r: Run, text: string, here: string): Sandbox.Path
  local given = Sandbox.split_grant(text)
  local named = given.path
  if named == "~" or named:sub(1, 2) == "~/" then
    named = (r.io.env("HOME") or "") .. named:sub(2)
  end
  return { path = if named:sub(1, 1) == "/" then named else here .. "/" .. named end, letters = given.letters }
end

--- Returns the git committer for `here` from the environment, repository config, or user config (which tools cannot
--- read), or nil if none is found. Rejects values that cannot be stored in an environment variable or are too long
--- for a person's name and address.
local function committer(here: string): Git.Person?
  local person, _ = Git.author(here)
  if person == nil or #person.name + #person.email > 1000 or (person.name .. person.email):find("%c") ~= nil then
    return nil
  end
  return person
end

--- Builds the tool policy config for `here` from `got`, or returns nil and an error message.
local function config_of(r: Run, got: Flags.Parsed, here: string): Policy.Config?, string
  local grants: mut {Sandbox.Path} = {}
  for _, given_grant in ipairs(got.all["--grant"] or {}) do
    local given = grant_of(r, given_grant, here)
    if given.letters:match("^[rwxc]+$") == nil then
      return nil, "--grant " .. given_grant .. ": letters must be from rwxc"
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
    return nil, "--network, --connect and --grant configure the sandbox, which --sandbox off disables"
  end
  if judges(got) and (got.values["--sandbox"] == "off" or got.set["--network"] == true) then
    return nil, "--auto judges hosts that the sandbox refuses, but " ..
      (if got.set["--network"] == true then "--network" else "--sandbox off" end) .. " refuses none; omit one of them"
  end
  local executable, _ = Proc.executable()
  return { mode = got.values["--sandbox"] or "write", home = sandbox_home(r), seed = cosmic_cache(r),
    path = r.io.env("PATH"), user_home = r.io.env("HOME"), kept_out = kept_out(r, got.values["--mcp"]),
    network = got.set["--network"] == true, connect = connect, grants = grants,
    asks = answers(r, got), person = committer(here),
    cert_file = r.io.env("SSL_CERT_FILE"), executable = executable, mark = r.mark }, ""
end

--- Returns the tool policy for `here`, false for --sandbox off, or nil and a failure.
local function tools_policy(here: string, config: Policy.Config): (Sandbox.Policy | false) | (nil, Failure)
  if config.mode == "off" then return false end
  return Policy.of(here, config)
end

--- Returns the tool policy for `here` from `got`, false for --sandbox off, or nil and a failure.
local function policy_of(r: Run, got: Flags.Parsed, here: string): (Sandbox.Policy | false) | (nil, Failure)
  local config, why = config_of(r, got, here)
  if config == nil then return nil, Failure.new(why) end
  return tools_policy(here, config)
end

--- Returns an error message if a file named by `got` or the environment for the agent to read is unsafe to open
--- because a command may have planted a symlink to it, or "" otherwise. Excludes certificates ([`session_policy`]).
local function planted_file(r: Run, got: Flags.Parsed, here: string): string
  local named: {{string}} = { { "--run-text", got.values["--run-text"] or "" },
    if got.values["--mcp"] ~= nil then { "--mcp", got.values["--mcp"] or "" } else { "the MCP config", mcp_config(r) } end,
    { "GITHUB_APP_KEY_FILE", r.io.env("GITHUB_APP_KEY_FILE") or "" },
    -- Read only when no key is given ([`Auth.from`]).
    { "ANTHROPIC_IDENTITY_TOKEN_FILE", if (r.io.env("ANTHROPIC_API_KEY") or "") == "" and
        (r.io.env("ANTHROPIC_AUTH_TOKEN") or "") == "" then r.io.env("ANTHROPIC_IDENTITY_TOKEN_FILE") or "" else "" end } }
  local config, _ = config_of(r, got, here)
  -- An invalid config is reported where the policy is built.
  if config == nil then return "" end
  for _, entry in ipairs(named) do
    local what, file = entry[1] or "", entry[2] or ""
    if file ~= "" then
      local real, why = Policy.reach(here, config, file)
      -- A missing file is reported where it is read.
      if real == nil and why.errno == 0 then
        return what .. " " .. file .. ": " .. why.message .. "; name its real path" ..
          (if what == "the MCP config" then " with --mcp" else "" end)
      end
    end
  end
  return ""
end

--- Returns what the environment names that the tools of `got` do not receive, one line each ([`Policy.left_out`]).
local function left_out(r: Run, got: Flags.Parsed): {string}
  local config, _ = config_of(r, got, cwd(r))
  -- A refused config is reported where the policy is made.
  return if config ~= nil then Policy.left_out(cwd(r), config) else {} end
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

--- A session and its lock descriptor ([`hold_session`]), or nil if no lock was held.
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

--- Why a session does not start and its exit status: 2 for a refused command line, or 5 for a failure outside the
--- command line (no credential, a session in use).
local record Stop
  why: string
  code: integer
end

--- Returns the providers that have a credential, in selection order: those set in the environment first, then those
--- whose key `cosmic agent key` saved ([`with_kept`]).
local function signed_in(r: Run): {string}
  local signed: {string: boolean} = { anthropic = Auth.from(r.io.env, "") ~= nil, openai = OpenAI.sign(r.io.env) ~= nil,
    gemini = Gemini.sign(r.io.env) ~= nil, openrouter = OpenRouter.sign(r.io.env) ~= nil }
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

--- Returns `got` adjusted to continue a session with `model`, ignoring what the command line named and setting the
--- provider implied by `model` when known. When openai is named with another API root, a model may have any name, so
--- the provider stays unchanged.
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

--- Returns `got` with --model set to `name` and the provider set to the one `name` implies, when known.
local function naming_model(r: Run, got: Flags.Parsed, name: string): Flags.Parsed
  local values: mut {string: string} = {}
  for option, value in pairs(with_model(r, got, name).values) do
    values[option] = value
  end
  values["--model"] = name
  return { ...got, values = values }
end

--- Returns the backend named by `got`, or nil and a reason if none can be resolved. The provider comes from
--- --provider, then COSMIC_AGENT_PROVIDER, then the provider implied by the model name (`kept`, the session's last
--- model, when --model is omitted, or the model chosen with `cosmic agent model` for a fresh session), then the first
--- provider with a credential.
local function backend(r: Run, got: Flags.Parsed, kept?: string): (Backend) | (nil, Stop)
  local named = got.values["--provider"] or r.io.env("COSMIC_AGENT_PROVIDER")
  if named == "" then named = nil end
  local asked = got.values["--model"]
  local chose = ""
  local choice = if asked == nil and kept == nil then r.io.env(CHOSEN) else nil end
  -- A named provider that does not match the choice ignores the choice.
  if choice ~= nil and Choice.fits(choice, r.io.env, named) then
    asked, chose = choice, "; you chose " .. choice .. ", and cosmic agent model NAME chooses another"
  end
  local name = asked or kept
  if named ~= nil and named ~= "anthropic" and named ~= "openai" and named ~= "gemini" and named ~= "openrouter" then
    return nil, { why = "--provider must be anthropic, openai, gemini or openrouter", code = bare.refused }
  end
  local of = if name ~= nil then Choice.provider(name) else nil end
  -- Behind another root, OpenAI's API may serve models by any name.
  local elsewhere = named == "openai" and (r.io.env("OPENAI_BASE_URL") or "") ~= ""
  if asked == nil and kept ~= nil and named ~= nil and of ~= nil and of ~= named and not elsewhere then
    return nil, { why = "the session's model " .. kept .. " belongs to --provider " .. of .. "; use that provider, or choose another " ..
        "with --model", code = bare.refused }
  end
  if asked == nil and kept ~= nil and named == nil and of == nil then
    return nil, { why = "the session's model " .. kept .. " has no known provider; specify it with --provider",
      code = bare.refused }
  end
  local chosen = named or of or (if name == nil then signed_in(r)[1] else nil end) or "anthropic"
  if chosen == "openai" then
    local wanted = name or "sol"
    local base = OpenAI.base_url(r.io.env)
    local sign, sign_why = OpenAI.sign(r.io.env)
    if sign == nil then return nil, { why = tostring(sign_why) .. chose, code = bare.undone } end
    return { provider = OpenAI.provider, model = OpenAI.MODELS[wanted] or wanted, sign = sign, base = base }
  elseif chosen == "gemini" then
    local wanted = name or Gemini.MODEL
    local base = Gemini.base_url(r.io.env)
    local sign, sign_why = Gemini.sign(r.io.env)
    if sign == nil then return nil, { why = tostring(sign_why) .. chose, code = bare.undone } end
    return { provider = Gemini.provider, model = Gemini.MODELS[wanted] or wanted, sign = sign, base = base }
  elseif chosen == "openrouter" then
    local wanted = name or OpenRouter.MODEL
    if wanted:find("/", 1, true) == nil then
      return nil, { why = "--model " .. wanted .. " is not an OpenRouter model; use vendor/name, such as " ..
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
          " (for OpenAI: astra, sol, terra, luna, or gpt-...; for Gemini: carbon, neon, helium, lite, or gemini-...; for OpenRouter: vendor/name)" .. chose, code = bare.refused }
    end
  end
  local base = r.io.env("ANTHROPIC_BASE_URL") or "https://api.anthropic.com"
  local sign, sign_why = Auth.from(r.io.env, base)
  if sign == nil then
    return nil, { why = tostring(sign_why) .. "; or OPENAI_API_KEY, GEMINI_API_KEY or OPENROUTER_API_KEY; or keep a key with cosmic agent key" .. chose,
      code = bare.undone }
  end
  return { provider = Anthropic.provider, model = assert(model), sign = sign, base = base }
end

--- Returns the tools offered to the model: the stock tools, with the run tool's text taken from the file named by
--- `--run-text` if `got` gives one. Returns nil and an error if the file cannot be read or is empty.
local function tools_of(got: Flags.Parsed): {Tools.Tool}?, string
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
local function judge_on(on: Backend): Judge.Options
  return { provider = on.provider, model = assert(Judge.MODELS[on.provider.name]), sign = on.sign, base_url = on.base }
end

--- Returns the conversation of `s` (a session of this process on `on`) for its judge.
local function talk_in(r: Run, s: Agent.Session, on: Backend): Auto.Talk
  return { messages = s.messages, judge = { ...judge_on(on), send = r.io.send }, keep = function(request: Sessions.Request)
    local db, id = s.db, s.id
    if db == nil or id == nil then return end
    -- Recording a request's cost is best-effort and does not fail the action.
    local _, _ = Sessions.request(db, id, { ...request, build = s.build })
  end }
end

--- Returns the callback a session's worker uses to ask about a target not covered by a grant
--- ([`Child.Options.ask_connect`]), or nil if nothing is asked. A held session asks its starter; otherwise the judge
--- or the user is asked. `on` is the backend for the session's conversation.
local function ask_connect_of(r: Run, got: Flags.Parsed, on: Backend): (function(host: string, port: integer): Child.Approval?)?
  if not answers(r, got) then return nil end
  if r.io.env("COSMIC_AGENT_HELD") == "1" then
    return function(host: string, port: integer): Child.Approval?
      local said = Ask.through(host, port)
      -- The judge's approval lasts only for the current calls, so ask about each connection.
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

--- Environment variable holding the socket path where a desktop page asks a session for its judge ([`Auto.serve`]).
local JUDGE_AT <const> = "COSMIC_AGENT_JUDGE"

--- Starts a task that has session `s` on `on` judge for its desktop page, if one is present, and returns that task.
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
  local here = cwd(r)
  local fork = got.set["--fork"] == true and r.again_id == nil
  local id = r.again_id
  local given = got.values["--session"]
  if id ~= nil then
    -- On restart, keep the previous session regardless of the command line.
  elseif given ~= nil then
    local n, _ = Number.integer(given)
    if n == nil then return nil, { why = "--session takes a session's id", code = bare.refused } end
    id = n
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
  local restarts, ended = 0, true
  local forked: integer? = nil
  if id ~= nil then
    local loaded, why = Sessions.load(db, id)
    if loaded == nil then return refused(tostring(why), bare.undone) end
    held, restarts, ended = loaded.messages, loaded.restarts, loaded.ended
    -- A session continues with its last model unless another is named.
    kept_model = loaded.model
    -- A restarted session may have changed its model via `/model` since the command line named one.
    if r.again_id ~= nil then got = with_model(r, got, loaded.model) end
    if fork then forked, id, restarts = id, nil, 0 end
  end
  -- Branches pushed by this session (or its fork source) in an earlier run can be advanced by it, and new pushes are
  -- saved for later runs. Read them before inserting a new session row so a read failure leaves no row.
  local pushed: mut {string: mut {string: string}} = {}
  local pushed_by = forked or id
  if github ~= nil and pushed_by ~= nil then
    local read, read_why = Sessions.pushed(db, pushed_by)
    if read == nil then
      return refused("session " .. tostring(pushed_by) .. ": pushed branches: " .. tostring(read_why), bare.undone)
    end
    pushed = read
  end
  local chosen, unsigned = backend(r, got, kept_model)
  if chosen == nil then return refused(unsigned.why, unsigned.code) end
  for _, item in ipairs(items) do
    if item.kind == "audio" and not chosen.provider.takes_audio then
      return refused("--audio: the " .. chosen.provider.name .. " provider does not support audio; use --provider gemini, or openrouter " ..
          "with an audio-capable model")
    end
  end
  local room, room_why = Attachment.fits_session(Agent.since_clear(held), items)
  if not room then return refused(tostring(room_why), bare.undone) end
  local model, sign, base = chosen.model, chosen.sign, chosen.base
  -- Resolve the policy and MCP servers before creating a session row so a failure leaves no row.
  local policy, policy_why = policy_of(r, got, here)
  if policy == nil then return refused(tostring(policy_why)) end
  local held_to = if policy == false then nil else policy end
  local servers, servers_why = mcp_servers(r, got)
  if servers == nil then return refused(servers_why, bare.undone) end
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
    -- A fork copies the source session; this run continues in the copy and leaves the original unchanged.
    local started: integer? = nil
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
    local unfinished = if not ended then ", finishing the unfinished turn first" else "" end
    r.io.err("cosmic: agent: continuing session " .. tostring(id) .. " (" .. String.counted(#held, "message") ..
        ", " .. model .. unfinished .. ")")
  end
  if #held == 0 and r.again_id == nil and got.values["--model"] == nil and (chosen.provider.name ~= "anthropic" or #signed_in(r) > 1) then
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
  -- A held session's starter reports which instructions files it left out ([`session_policy`]).
  local skipped = if r.io.env("COSMIC_AGENT_HELD") == "1" then nil else r.complain end
  local s = Agent.new({ model = model, effort = got.values["--effort"], sign = sign, base_url = base,
    provider = chosen.provider, cwd = here, tools = tools,
    send = r.io.send, system = Prompt.build(here, Prompt.contexts(here, skipped),
      { commands = commands, loads = modules, github = if github ~= nil then github.prefix else nil end,
        requests = r.io.env("COSMIC_AGENT_HELD") == "1" and opens(r, got) }),
    sandbox = if held_to == nil then nil else { held_to } end, commands = commands, modules = modules,
    worker = if r.io.worker ~= nil then r.io.worker() else Worker.new(nil, { timeout_ns = Child.FOREVER,
      ask_connect = ask_connect_of(r, got, chosen) }) end,
    mcp = AgentMcp.new(servers, here, held_to, r.mark), github = forge_of_session, build = build(), messages = held, db = db, id = id, restarts = restarts, ended = ended, budget = budget })
  if budget ~= nil and budget.cost ~= nil and not chosen.provider.reports_cost and Agent.cost(model, {}) == nil then
    s:close()
    return refused("--budget cost: pricing is unknown for " .. model .. ", so cost cannot be tracked")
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

--- Runs `go` with a session from `got` and returns its exit status.
-- The cache keeps a request's prefix for 5 minutes from when it is sent. A warm request goes out at 4.5 minutes while
-- the user is idle, for at most `--keep-warm` minutes (60 by default). Each warm request costs 0.05x of the
-- conversation's input price, whereas a miss rewrites it at 1.25x, so an hour of warm requests costs about half as
-- much as one miss.
local WARM_EVERY <const> = Clock.seconds(270)
local WARM_FOR <const> = 60

--- Returns how long `got` says to keep the cache warm while idle, in nanoseconds (0 for never), or nil and an error
--- if the value is not a whole number of minutes.
local function warm_for(got: Flags.Parsed): integer?, string
  local given = got.values["--keep-warm"]
  if given == nil then return Clock.minutes(WARM_FOR), "" end
  if not given:match("^%d+$") then
    return nil, "--keep-warm takes whole minutes, such as 60, or 0 for never: " .. given
  end
  return Clock.minutes(assert(math.tointeger(tonumber(given)))), ""
end

--- Shows `prompt` and reads the next line from `r`, keeping `s`'s cache warm for at most `keep` nanoseconds while
--- waiting. Returns nil at the end of input. Reports each warm request to `on`.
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

--- Emits a turn's end event, omitting "error" when `trouble` is nil.
local function emit_end(r: Run, trouble?: Failure)
  if trouble == nil then
    emit(r, { type = "end", ok = true })
  else
    emit(r, { type = "end", ok = false, error = tostring(trouble) })
  end
end

--- What a turn does: an agent's `prompt` or `resume`.
local type Go = function(Agent.Session): (true) | (nil, Failure)

--- Runs `go` on `s` with `on` receiving its events while signals are held; Ctrl-C stops the turn. `poll` reads input
--- typed during the turn into `steers` and returns whether the user stopped the turn. Restores `s`'s `on`, `steering`
--- and `stopping` afterward.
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
  -- Any signal other than Ctrl-C ends the run on release, so close the worker and MCP servers first.
  local caught = held_signals.caught()
  if caught ~= 0 and caught ~= 2 then s:close() end
  held_signals.release()
  if not ok then return nil, why end
  return true
end

--- Resumes the unfinished turn of `s`.
local function resuming(s: Agent.Session): (true) | (nil, Failure)
  return s:resume()
end

--- Formats a run call's `code` as `cosmic fix` formats a Teal file for display, or returns nil if the formatter
--- refuses it. Loads the fix module on the first call so turns with no run call never load it.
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

--- Loads every value given for `flag`, using `open` for files and `parse` for standard input (`-`). Standard input
--- may be read at most once and not when already used (`taken` or by the prompt). Returns the list, whether standard
--- input is now taken, and no error code; or nil, whether standard input is taken, and the refusal exit code.
local function load_inputs<T is Some>(r: Run, got: Flags.Parsed, flag: string, wants: boolean, taken: boolean,
                                      parse: function(string): (T) | (nil, Failure),
                                      open: function(string): (T) | (nil, Failure),
                                      noun: string): {T}?, boolean, integer
  local found: mut {T} = {}
  for _, path in ipairs(got.all[flag] or {}) do
    local item: T? = nil
    local why: Failure? = nil
    if path == "-" then
      -- Standard input can be read only once, and the prompt gets it first.
      if wants or taken then
        r.complain("ask: " .. flag .. " -: standard input is already used by the prompt or another file; name a file")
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
      -- A spent turn is over: resuming finds nothing to finish, so continue with a new prompt.
      local next_step = if s.spent then
        "; continue with `cosmic agent ask --session " .. tostring(s.id or 0) .. " 'go on'` and a larger --budget" else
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
  -- Read images and audio clips before starting a session so a bad file leaves no session.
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
    -- Finish any turn left unfinished by the last run first, rather than leaving it for a later start that would not
    -- know the prompt.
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

--- Returns whether a file exists at `path`.
local function exists(path: string): boolean
  local status, _ = Fs.status(path)
  return status ~= nil and status.exists
end

--- Returns whether `line` names an existing picture or one that [`pictures_in`] will report as unreadable.
local function takes_picture(line: string): boolean
  for _, path in ipairs(Named.pictures(line)) do
    if exists(path) or path:sub(1, 1) == "/" then return true end
  end
  return false
end

--- Returns the existing pictures named in a chat `line` and reports each on standard error. A name with no matching
--- file is treated as a prompt word, except for an absolute path (as written when a file is dropped on a terminal),
--- whose read error is reported too. A damaged image is skipped because the provider would refuse it on every later
--- prompt.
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
      r.complain("chat: sending prompt without picture: " .. tostring(why))
    else
      r.io.err("cosmic: agent: attached picture " .. bare.escape(path))
      items[#items + 1] = item
    end
  end
  return items
end

--- Handles `line` when it is `/auto`, `/auto on` or `/auto off`, and returns whether it matched. For `/auto` with
--- other words, tells the user and never sends it to the model.
local function switches_auto(r: Run, got: Flags.Parsed, line: string): boolean
  local rest = line:match("^/auto$") or line:match("^/auto%s+(.*)$")
  if rest == nil then return false end
  local word = if rest == "/auto" then "" else String.trim(rest) end
  if (r.io.env(JUDGE_AT) or "") ~= "" then
    r.io.err("cosmic: agent: auto mode is controlled by the desktop here; run `cosmic desktop hosts auto on` or `cosmic desktop hosts auto off` in a terminal")
    return true
  end
  if not answers(r, got) then
    r.io.err("cosmic: agent: auto mode judges the hosts that the sandbox refuses, and this chat has none to judge")
    return true
  end
  if word ~= "on" and word ~= "off" and word ~= "" then
    r.io.err("cosmic: agent: /auto takes on, off, or no argument to toggle it")
    return true
  end
  local on = if word == "on" then true elseif word == "off" then false else not auto_on(r, got) end
  r.auto = on
  local tell = r.tell_auto
  if tell ~= nil then tell(on) end
  local unasked = "pushes, pull requests and MCP calls run without asking"
  r.io.err("cosmic: agent: auto mode is " .. (if on then "on: a small model judges each new host, path to read, push, pull request and MCP call"
    elseif asks(r, got) then "off: you are asked about each new host and path, and " .. unasked
    else "off: each new host stays closed, and " .. unasked end))
  return true
end

--- Switches `s` to model `name` for its next turn. Returns "" or the reason it cannot.
local function changes_model(r: Run, got: Flags.Parsed, s: Agent.Session, name: string): string
  local on, stop = backend(r, naming_model(r, got, name))
  if on == nil then return stop.why end
  local budget = s.budget
  if budget ~= nil and budget.cost ~= nil and not on.provider.reports_cost and Agent.cost(on.model, {}) == nil then
    return "pricing is unknown for " .. on.model .. ", so --budget cost cannot be tracked"
  end
  s.model, s.provider, s.sign, s.base_url = on.model, on.provider, on.sign, on.base
  s.effort = got.values["--effort"] or Agent.effort(on.model)
  -- The cache that is kept warm is the other model's.
  s.sent_ns = nil
  return ""
end

--- Handles `line` when it is `/model` or `/model NAME`, and returns whether it matched.
local function switches_model(r: Run, got: Flags.Parsed, s: Agent.Session, line: string): boolean
  local name = if line:match("^/model%s*$") ~= nil then "" else line:match("^/model%s+(.*)$") end
  if name == nil then return false end
  name = String.trim(name)
  if name == "" then
    r.io.err("cosmic: agent: " .. s.model .. " answers, by " .. s.provider.name ..
        " (/model NAME switches models; cosmic agent model lists them)")
    return true
  end
  local why = changes_model(r, got, s, name)
  r.io.err("cosmic: agent: " .. (if why ~= "" then "/model: " .. why else "this chat now uses " .. s.model .. ", by " .. s.provider.name end))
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
    -- Reads what the user types while the model works. /later waits for the turn to end.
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
          -- Lines typed after a queued /clear go to the fresh agent.
          if (clears and line:sub(1, 7) ~= "/later ") or line == "/exit" or line:match("^/clear%s*$") ~= nil or line:match("^/model%f[^%w]") ~= nil then
            -- Another model takes over, or the agent begins anew, once the turn has ended.
            later[#later + 1] = line
          elseif line:sub(1, 7) == "/later " then
            local rest = line:sub(8)
            later[#later + 1] = rest
          elseif takes_picture(line) then
            -- Only text lines can steer.
            r.io.err("cosmic: agent: a line with a picture waits for the turn to end")
            later[#later + 1] = line
          elseif not line:match("^%s*$") then
            steers[#steers + 1] = line
          end
        end
      end
    end
    -- Returns whether a path was opened for the next start of the session.
    local function opened(): boolean
      local pausing = s.pausing
      return pausing ~= nil and pausing()
    end
    -- Leaves the turn so the session can restart with the granted path.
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
        -- What a snippet left running may prompt between turns. A line typed earlier is not an answer to it.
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
            "; if the model does not support pictures, start a new chat because this one resends the picture with every prompt" end))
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

--- Decodes the base64 files in rpc command `c`'s `attachments` field. Returns nil and a reason if an item is not a
--- kind [`cosmic.agent.attachment`] accepts. The session decides how many attachments a prompt can take.
local function attachments_of(c: {string: Json.Value}): {Attachment.Item}?, string
  local given = c["attachments"]
  if given == nil then return {}, "" end
  local list = Json.array_of(given)
  if list == nil then return nil, "attachments must be a list of base64-encoded files" end
  local items: mut {Attachment.Item} = {}
  for i, text in ipairs(list) do
    local at = "attachment " .. tostring(i)
    if not text is string then return nil, at .. " is not a base64 string" end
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
    -- Handles commands that arrive during a turn. steer and abort act on the running turn, and the rest wait.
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
        -- A steer after a queued clear goes to the fresh agent.
        if c ~= nil and c["type"] == "steer" and not waits and text is string and c["attachments"] == nil and c["model"] == nil then
          steers[#steers + 1] = text
        elseif c ~= nil and c["type"] == "abort" then
          -- Drop commands queued before the abort, but keep any queued clear.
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
          refusal = "model must be a string naming a model"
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
        -- The prompt targets the model it names, so no other model handles it.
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

--- Writes `text` and a trailing newline to standard output, and returns the command's exit code.
local function printed(r: Run, text: string): integer
  return bare.written(r.complain, r.io.out(text .. "\n"))
end

--- How often `show --follow` looks for more.
local FOLLOWS <const> = Clock.ms(200)

--- Runs `cosmic agent show`: prints the newest kept session in this directory, or the one `--session` names, as
--- Markdown or JSON lines.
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
  -- Reports when the session is missing or gone.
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
  -- Identifies the current database file. A deleted database stays open here and receives no new writes.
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
    -- `gone` is true when the pipe's reader has gone, which ends the wait.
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
  -- The grants below apply to Host.bash. Without --commands, the worker runs no programs regardless of x grants.
  local programs = if got.set["--commands"] == true then "Host.bash runs programs allowed by the grants below (x)"
    else "none without --commands: the sandbox allows only cosmic to run, regardless of x grants below" end
  local lines: mut {string} = { "programs: " .. programs }
  for _, line in ipairs(Policy.describe(merged, sandbox_home(r))) do
    lines[#lines + 1] = line
  end
  for _, line in ipairs(left_out(r, got)) do
    -- A command may have chosen the name in this line.
    lines[#lines + 1] = TerminalText.escape(line, { strict_utf8 = true })
  end
  return printed(r, table.concat(lines, "\n"))
end

--- Runs `cosmic agent worker`, the process that executes `run` tool snippets ([`cmd.cosmic.agent_worker`]). Required
--- only here because it loads the checker.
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

--- Returns `url`'s host and port as a connect target, or nil if `url` has no host.
local function target_of(url: string): string?
  local parts, _ = Url.parse(url)
  if parts == nil or parts.host == "" then return nil end
  local port = parts.port or (if parts.scheme == "http" then 80 else 443 end)
  return Ip.authority(parts.host, port)
end

--- Environment variables set by a `connect` relay so the session can reach the network.
local RELAY_SETS <const>: {string: boolean} = {
  ALL_PROXY = true, HTTPS_PROXY = true, HTTP_PROXY = true, NODE_USE_ENV_PROXY = true, NO_PROXY = true,
  all_proxy = true, http_proxy = true, https_proxy = true, no_proxy = true,
}

--- The sandbox holding a session: either its policy, or the reason there is none and whether the session runs unheld
--- instead of being refused.
local record Holding
  policy?: Sandbox.Policy
  why: string
  unheld: boolean
end

--- Returns `argv` with each image, clip, and --grant resolved to its real path, plus the resolved image and clip
--- paths. The session's root then needs no symlinks to reach them. `-` is standard input, and the session reports
--- missing files when reading them, so both stay as given.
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
    -- Resolve only paths granted by `tools`. A link swapped since keeps its original name so the session walks and
    -- refuses it.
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

--- Builds the session's own policy ([`Policy.session`]) for `got` in `here`, with `tools` (made from `config`), MCP
--- `servers`, and real paths of images and clips in `media`. The session runs unheld if a server runs unsandboxed or
--- names a socket. It is refused if any part of the policy cannot be built.
local function session_policy(r: Run, got: Flags.Parsed, here: string, tools: Sandbox.Policy, config: Policy.Config,
                              servers: {AgentMcp.Server}, media: {string}): Holding
  local connect: mut {string} = {}
  local api = target_of(r.io.env("ANTHROPIC_BASE_URL") or "https://api.anthropic.com")
  if api ~= nil then connect[#connect + 1] = api end
  -- Include another provider's endpoint when requested or when its key is set.
  local wanted = got.values["--provider"] or r.io.env("COSMIC_AGENT_PROVIDER") or Choice.provider(got.values["--model"] or "")
  local others: {{string}} = { { "openai", OpenAI.base_url(r.io.env) }, { "gemini", Gemini.base_url(r.io.env) },
    { "openrouter", OpenRouter.base_url(r.io.env) } }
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
      return { why = "the MCP server " .. server.name .. " uses a socket, which a held session cannot be granted alone", unheld = true }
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
  -- Bind each file by its real path, not through a symlink a command may have left. Bind the identity token by its
  -- directory so a token renamed over the old one (including a projected symlink into a swapped directory) is read
  -- fresh on each exchange.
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
  -- Skip media files already under a path granted to the tools. Adding a separate read grant would make them
  -- read-only to the tools.
  for _, file in ipairs(media) do
    local granted = false
    for _, grant in ipairs(Sandbox.paths(tools)) do
      local at, _ = Fs.absolute(grant.path)
      if at ~= nil and Fs.within(file, at) then granted = true end
    end
    if not granted then reads[#reads + 1] = file end
  end
  -- Grant each instructions file by the path where it is found. The root keeps both the symlink and its target.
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

--- Returns the conversation of session `id` (held by this process) and what its judge uses. Returns `last` unchanged
--- while the session has no new messages.
local function talk_of(r: Run, got: Flags.Parsed, id?: integer, last?: Auto.Talk): (Auto.Talk) | (nil, Failure)
  if id == nil then return nil, Failure.new("the session has not reported its id") end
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

--- Limits per run: how many paths a run can open (each restarting the session), and how many refusals stop further
--- requests until the user writes.
local MOST_GRANTED <const> = 16
local MOST_REFUSED <const> = 3

--- Returns the command line to restart a session with the grants in `openings`. Skips any path that is gone and
--- reports it to `tell`.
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
      tell("cosmic: agent: continuing without " .. grant .. ", which is gone")
    end
  end
  for at = 3, #first do
    out[#out + 1] = first[at]
  end
  openings.opened = kept
  return out
end

--- Returns the permission letters that `config`'s grants already allow at `path`, or nil if none match.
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

--- Returns `got` with `more` grants added.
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

--- Decides `request` for a session held in `here`, using the judge if present and otherwise asking the user. Returns
--- nil if opened or a reason if refused, plus whether the path was already open. Appends new grants to `granted`.
local function granting(r: Run, got: Flags.Parsed, here: string, request: Auto.Request, granted: mut {string},
                        openings: Openings, judged?: Auto.Judged): string?, boolean
  local asker = openings.asker
  if request.question ~= "" then
    if asker == nil then return "nobody is there to ask", false end
    return if asker:once(request.question, "Allow it this once?", request.why) == true then nil else "the user did not allow it" end, false
  end
  local now, now_why = config_of(r, got, here)
  if now == nil then return now_why, false end
  -- Include grants approved during this session that have not taken effect yet.
  local soon, soon_why = config_of(r, with_grants(got, granted), here)
  if soon == nil then return soon_why, false end
  local real, _ = Fs.absolute(request.path)
  local open = if real ~= nil then covered(soon, real) else nil end
  local function gives(held?: string): boolean
    return held ~= nil and request.letters ~= "" and request.letters:find("[^" .. held .. "]") == nil
  end
  if gives(open) then return nil, real ~= nil and gives(covered(now, real)) end
  -- A deeper grant overrides an outer one, so include the outer grant's letters too.
  local wanted, why = AgentGrant.wanted(request.path, request.letters .. (open or ""), here, r.io.env("HOME"))
  if wanted == nil then return tostring(why), false end
  local grant = wanted.path .. ":" .. wanted.letters
  local refused_before = openings.refused[grant]
  if refused_before ~= nil then
    return refused_before .. " Do not ask again before the user writes", false
  end
  if openings.refusals >= MOST_REFUSED then
    return "too many requests were refused; do not ask for any path until the user writes", false
  end
  if #openings.opened + #granted >= MOST_GRANTED then
    return "this run opened " .. tostring(MOST_GRANTED) .. " paths, and opens no more", false
  end
  -- Refuse grants that would fail on restart before asking anyone.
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

--- Re-runs `argv` (a session's command line) in a child held to the session's own policy. Returns its exit code, or
--- nil if the session runs here (already held, or on macOS, which cannot nest sandboxes). Relays standard streams
--- when a nesting child cannot hold them (a terminal or a write-only file), and forwards SIGHUP, SIGINT and SIGTERM
--- ([`cosmic.sandbox.held_run`]). If the session cannot be held, it runs unheld for --sandbox off or an MCP server
--- that runs unsandboxed or uses a socket (reporting why for the server). Otherwise it is refused, including when the
--- tools' policy or MCP config fails to load, since an unheld run would re-read it and continue if that succeeded.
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
    -- Prompt here rather than in the session, which is held and cannot reach hosts on its own.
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
      -- Each request waits in its own task so one the session cancels withdraws its question.
      local waits: mut {integer: Poll.Task} = {}
      -- Decide path requests one at a time.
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
    -- A wait failure means the session started, so it is not a sandbox refusal.
    if said:find("held run: wait", 1, true) == 1 then
      r.complain("the session: " .. said)
      return bare.undone
    end
    r.complain("the session's sandbox: " .. said)
    return bare.undone
  end
  local code = result.code or (128 + (result.signal or 0))
  -- The session wrote to a pipe and exits cleanly or on SIGPIPE. Only this process knows output was lost.
  if result.lost_output ~= nil then
    r.complain(result.lost_output)
    if code == 0 or result.signal == sys.SIGPIPE then return bare.undone end
  end
  return code
end

--- Runs `serve`, the page for one rpc session ([`cmd.cosmic.agent_serve`]). Runs `rpc` as a child with this command
--- line minus `--port`, so it is held to the same sandbox as any rpc.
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

--- Acquires the lock for marks in `locks`. A run holds this lock while creating a mark or ending leftover marks, so
--- it does not skip a mark another run is ending or end one not yet locked. Returns the descriptor to close, or nil
--- and a reason on failure.
local function marks_guard(locks: string): integer?, string
  local path = locks .. "/marks.lock"
  local guard, why = sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x180)
  if guard == nil then return nil, path .. ": " .. tostring(why) end
  local waited, wait_why = sys.flock(guard, "exclusive", 30000)
  if waited then return guard, "" end
  local _, _ = sys.close(guard)
  return nil, path .. ": " .. tostring(wait_why)
end

--- Ends processes for marks in `locks` that no live run holds. Each run keeps a locked file named for its mark while
--- alive, so a file remains if a run is killed or fails to finish. Returns lines describing what was ended, or nil
--- and a reason if processes cannot be ended or the lock cannot be acquired.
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
          return nil, "could not end all processes from an earlier run: " .. tostring(why) ..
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

--- Creates a new mark for this run and its locked file in `locks`. Returns nil and a reason on failure.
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

--- Marks a run on macOS, where commands and MCP servers can leave processes because no namespace ends them. Processes
--- left by a command under --sandbox off or by an unmarked server ([`AgentMcp.unmarked`]) stay. Reports an error if
--- the mark cannot be created or an earlier run's processes cannot be ended. Returns false when the run cannot
--- continue (as when --sandbox `mode` is "write"). Otherwise continues and leaves remaining processes as they are.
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
    r.complain("cannot start under --sandbox write because processes left behind would not be ended: " .. why)
    return false
  end
  r.complain("sandboxed processes that are left behind are not ended with the run: " .. why)
  return true
end

--- `cosmic agent key github`: signs in to GitHub by code and saves the sign-in to `path`. Uses the GitHub App with
--- client id `given`, the one already saved in `path`, or cosmic's own.
local function github_key(r: Run, path: string, given?: string): integer
  local kept, why = Keys.read(path)
  if kept == nil then
    r.complain("key: " .. tostring(why))
    return bare.undone
  end
  local client = given or GithubSignIn.client(kept[Keys.GITHUB] or "") or GithubSignIn.CLIENT
  if not GithubSignIn.is_client(client) then
    r.complain("key: --app takes the client id of a GitHub App, such as Iv23li... " ..
        "(one of yours from https://github.com/settings/apps, with device flow enabled and write access to Contents and Pull requests)")
    return bare.refused
  end
  local got, refused = GithubSignIn.ask(client, { timeout_ns = Clock.seconds(30) }, function(code: string, url: string)
    r.io.err(KeyWords.code(code) .. url .. KeyWords.WAITS)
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
      "where the App is installed" .. (if client == GithubSignIn.CLIENT then ": " .. GithubSignIn.INSTALL else "." end) ..
      "\nThe agent's sandboxed tools cannot read it.\n"))
end

--- `cosmic agent key [provider]`: saves a provider's key ([`Keys`]), clears it, or lists which keys are set when no
--- provider is given.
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
    r.complain("key: --app is only for `key github`")
    return bare.refused
  end
  if variable == nil or #got.words > 1 then
    r.complain(KeyWords.WANTS)
    return bare.refused
  end
  local given: string? = nil
  if got.set["--clear"] ~= true then
    -- Only OpenRouter exchanges a sign-in code for a key.
    local pkce: Oauth.Pkce? = nil
    if r.io.tty() then
      if provider == "openrouter" then
        local made, why = Oauth.pkce()
        if made == nil then
          r.complain("key: " .. tostring(why))
          return bare.undone
        end
        pkce = made
      end
      local url = if pkce ~= nil then OpenRouterSignIn.url(pkce.challenge, "cosmic agent") else nil end
      given = Terminal.secret(KeyWords.question(provider, url) .. " ")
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

--- Returns OpenRouter's models ([`OpenRouter.models`]), or nil and a reason if they cannot be read.
local function openrouter_models(r: Run): {string}?, string
  local why = "the list could not be read"
  local names = OpenRouter.models(function(path: string): string?
    -- No key is sent: the list is the same for everyone.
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

--- `cosmic agent model [name]`: sets the model for new sessions ([`Choice`]), clears it, or lists available models
--- when no name is given.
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
    return bare.written(r.complain, r.io.out("Cleared: a new session uses the first provider whose key is set.\n"))
  end
  local signed = signed_in(r)
  if #signed == 0 then
    r.complain("model: no provider key is set; run cosmic agent key to add one")
    return bare.undone
  end
  local on, stop: Backend?, Stop? = nil, nil
  if name ~= nil then on, stop = backend(r, naming_model(r, got, name)) end
  local unread = ""
  local rows: {Model.Row} = {}
  -- OpenRouter is the only provider whose model names are not known locally.
  if on == nil or on.provider.name == "openrouter" then
    rows = Model.rows(signed, function(): {string}?
      local names, why = openrouter_models(r)
      if names == nil then
        unread = why
        r.complain("model: OpenRouter models: " .. why)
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
      -- A model chosen by its full name, or one not in the list.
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
        (if like ~= "" then "; do you mean " .. like .. "?" else " that supports tools; cosmic agent model lists them" end))
    return bare.refused
  end
  local kept, why = Choice.keep(path, name)
  if kept == nil then
    r.complain("model: " .. tostring(why))
    return bare.undone
  end
  return bare.written(r.complain, r.io.out("New sessions use " .. on.model .. ", by " .. on.provider.name .. ". Existing sessions keep " ..
      "their own model until --model or /model sets another." .. (if Choice.fits(name, r.io.env) then "" else
        " COSMIC_AGENT_PROVIDER sets another provider. While that variable is set, sessions use its model." end) .. "\n"))
end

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

--- Returns a GitHub token from the sign-in saved in `path`. If the token expires soon, refreshes it and saves it to
--- `path` first, because it holds the credential needed for the next refresh.
local function github_token(path: string): (string) | (nil, Failure)
  -- Read without locking when nothing needs to be written; the directory may be read-only.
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

--- Returns `io` with `env` supplying the keys saved by `cosmic agent key` for any provider without a credential in
--- `io.env`. They are not added to the process environment, so child processes do not inherit them, even under
--- `--sandbox off`.
local function with_kept(io: verb.Io, complain: function(line: string)): verb.Io
  if io.env("COSMIC_AGENT_HELD") == "1" then
    -- A run that is already held received the keys through [`Auth.take`].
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
  -- Fetched from GitHub only when a run needs it, because the token may have expired.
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

--- Returns `io` with `env` returning the model saved by `cosmic agent model` for [`CHOSEN`], or nil if none is saved.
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
      complain("the chosen model: " .. tostring(why) .. "; run cosmic agent model --clear to clear it")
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

--- Runs the subcommand parsed by Flags.dispatch (`read`), as described by [`verb.run`].
local function run_read(read: verb_spec.Read, io?: verb.Io, from?: Again, nexts?: mut {Again}): integer
  local given = io or standard
  local complain = bare.complainer("agent", given.err)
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
  -- Check before reading anything, whether or not this run is sandboxed: an earlier run's commands may have left a
  -- link. A session that is already held was checked at startup and may not be able to tell who owns a link.
  local judged = (SESSIONS[sub] == true or sub == "prompt") and to.env("COSMIC_AGENT_HELD") ~= "1"
  local planted = if judged then planted_file(r, parsed, cwd(r)) else "" end
  if planted ~= "" then
    complain(sub .. ": " .. planted)
    return bare.refused
  end
  -- A session that is already held was told at startup, and `policy` lists them.
  if SESSIONS[sub] == true and to.env("COSMIC_AGENT_HELD") ~= "1" and from == nil then
    for _, line in ipairs(left_out(r, parsed)) do
      complain(line)
    end
  end
  if SESSIONS[sub] == true and to.env("COSMIC_AGENT_HELD") ~= "1" and
      not mark_run(r, parsed.values["--sandbox"] or "write") then
    return bare.undone
  end
  -- End any marked processes even if the run raises.
  local ran, code = pcall(function(): integer
    if SESSIONS[sub] == true and io == nil then
      local held_code = held(r, parsed, argv)
      if held_code ~= nil then return held_code end
    end
    local go = assert(SUBCOMMANDS[sub])
    if SESSIONS[sub] ~= true or not (answers(r, parsed) or (to.env(JUDGE_AT) or "") ~= "") then
      return go(r, parsed)
    end
    -- Run on its own so the relay for the session's commands stays served until their worker ends.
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
      (io or standard).err("cosmic: agent: the session did not start with " .. without .. ": continuing without")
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
      nexts[1] = { ...from, argv = opened_line(from.openings, (io or standard).err), granted = {}, started = false }
    end
  end
end

--- Runs `cosmic agent <subcommand> ...` and returns the exit code: 0 on success, 1 if a turn was stopped or spent its
--- budget, 2 if the command line is refused, or 5 if a request failed, a session could not start, or output was lost.
--- `argv` is the command line with `agent` at index 1. `io` provides I/O, defaulting to the process's own when nil.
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
  exits = "`agent` prints the model's words or events and nothing after. It exits 0 on success. It exits 1 if a turn is stopped or spends its budget, or if there is no session to show. It exits 2 if it refuses the command line. It exits 5 if a request fails, a file or the sessions database cannot be read, a session cannot start, or output cannot be written.",
  passthrough = "its output is the model's words, so its exit status is the verdict (cmd/cosmic/agent_test.tl)",
}

return verb
