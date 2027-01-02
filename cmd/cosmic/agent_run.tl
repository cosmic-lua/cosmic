--- One run of `cosmic agent` ([`AgentRun.Run`]): its options as the command line gives them, the places it keeps files
--- in, and the sandbox policy of its tools.

local Agent = require("cosmic.agent")
local Ask = require("cmd.cosmic.agent_ask")
local Auto = require("cmd.cosmic.agent_auto")
local AgentMcp = require("cosmic.agent.mcp")
local Factotum = require("cosmic.factotum.srv")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Grant = require("cosmic.relay.grant")
local Hash = require("cosmic.hash")
local Worker = require("cosmic.agent.worker")
local Git = require("cosmic.git")
local Policy = require("cosmic.agent.policy")
local Proc = require("cosmic.proc")
local Sandbox = require("cosmic.sandbox")
local Sessions = require("cosmic.agent.sessions")
local Sqlite = require("cosmic.sqlite")
local AgentTerminal = require("cmd.cosmic.agent_terminal")
local type Io = AgentTerminal.Io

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
  id: string
  --- Whether auto mode is on.
  auto: boolean
  openings: Openings
  --- Whether the session has reported its id.
  mut started: boolean
end

--- One run of the verb: its I/O and environment values.
local record Run
  io: Io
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
  mut again_id?: string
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

local record AgentRun
  type Openings = Openings
  type Again = Again
  AGAIN: integer
  type Run = Run
  KEPT: string
  CHOSEN: string
  GOES_ON: string
end

--- Writes `line` followed by a newline to standard output. A failed write does not stop the turn because tools may be
--- running; the run's exit status reports it ([`logger.verdict`]).
function AgentRun.say(io: Io, line: string)
  local _, _ = io.out(line .. "\n")
end

--- Returns a line writer using [`say`] on `io`, for [`cosmic.agent.show`].
function AgentRun.liner(io: Io): function(line: string)
  return function(line: string) AgentRun.say(io, line) end
end

--- Formats `n` tokens in short form: 950, 12.3k, 1.2M.
function AgentRun.tokens(n: integer): string
  if n < 1000 then return tostring(n) end
  if n < 1000000 then return string.format("%.1fk", n / 1000) end
  return string.format("%.1fM", n / 1000000)
end

--- Returns the build identifier sent with each request: the prefix of this binary's SHA-256 (printed in full by
--- `cosmic --version`), or "" if it cannot be read.
function AgentRun.build(): string
  local path, _ = Proc.executable()
  if path == nil then return "" end
  local digest, _ = Hash.hex_file("sha256", path)
  return if digest ~= nil then digest:sub(1, 12) else "" end
end

--- Exit status a held session returns to request a restart after being granted a path. Only its starter sees this
--- status.
AgentRun.AGAIN = 86

--- Returns whether the run is a chat that asks about refused hosts ([`Ask`]): a chat on a terminal whose tools are
--- sandboxed without full network access.
function AgentRun.asks(r: Run, got: Flags.Parsed): boolean
  return r.chats and r.io.tty() and got.values["--sandbox"] ~= "off" and got.set["--network"] ~= true
end

--- Returns whether a judge decides in the user's place if a command may connect to an ungranted host ([`Auto`]).
function AgentRun.judges(got: Flags.Parsed): boolean
  return got.set["--auto"] == true
end

--- Returns whether auto mode is currently on (`/auto` toggles it in a chat).
function AgentRun.auto_on(r: Run, got: Flags.Parsed): boolean
  local said = r.auto
  return if said ~= nil then said else AgentRun.judges(got) end
end

--- Returns whether a user, a judge, or both decide on hosts refused to a command.
function AgentRun.answers(r: Run, got: Flags.Parsed): boolean
  return AgentRun.asks(r, got) or AgentRun.judges(got)
end

--- Returns whether a snippet may request a path grant: someone can decide and the session can restart.
function AgentRun.opens(r: Run, got: Flags.Parsed): boolean
  return r.opens and AgentRun.answers(r, got) and got.values["--sandbox"] ~= "off"
end

--- The working directory.
function AgentRun.cwd(r: Run): string
  local here, _ = Fs.absolute(".")
  return here or r.io.env("PWD") or "."
end

--- Returns the path to the sessions database, or nil and a failure.
function AgentRun.store_path(r: Run): (string) | (nil, Failure)
  local dir, why = Fs.data_dir("cosmic", { environment = r.environment })
  if dir == nil then return nil, Failure.within(why, "no data directory") end
  return dir .. "/agent/sessions.db"
end

--- Opens and returns the sessions database, or nil and a failure.
function AgentRun.store(r: Run): (Sqlite.Handle) | (nil, Failure)
  local path, why = AgentRun.store_path(r)
  if path == nil then return nil, why end
  return Sessions.open(path)
end

--- Returns the module paths allowed by `--modules` ([`Worker.Options`] `modules`): nil when omitted, or {} for
--- `none`.
function AgentRun.modules_of(got: Flags.Parsed): {string}?, string
  local given = got.values["--modules"]
  if given == nil then return nil, "" end
  local out: mut {string} = {}
  local none = false
  for word in given:gmatch("[^,]+") do
    local trimmed = word:match("^%s*(.-)%s*$") or ""
    if trimmed == "none" then
      none = true
    elseif trimmed ~= "" then
      if trimmed ~= "cosmic" and Worker.named(trimmed) == nil then
        local status, _ = Fs.status(trimmed)
        if status == nil or not status.is_dir then
          return nil, "--modules: " .. trimmed .. " is not a directory; each item must be cosmic, a directory, NAME=MODULE, or none alone"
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
function AgentRun.sandbox_home(r: Run): string?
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
function AgentRun.mcp_config(r: Run): string
  local base = r.io.env("XDG_CONFIG_HOME") or ""
  if base:sub(1, 1) ~= "/" then base = (r.io.env("HOME") or "") .. "/.config" end
  return base .. "/cosmic/mcp.json"
end

--- Returns the MCP servers from `got`'s `--mcp` file, or from the default config if it exists, or an empty list.
--- Returns nil and an error message on failure.
function AgentRun.mcp_servers(r: Run, got: Flags.Parsed): {AgentMcp.Server}?, string
  local given = got.values["--mcp"]
  local path = given or AgentRun.mcp_config(r)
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
AgentRun.KEPT = "COSMIC_AGENT_KEPT"

--- Environment variable passed to a held session naming the model chosen with `cosmic agent model`
--- (cmd/cosmic/agent.tl's `with_chosen`).
AgentRun.CHOSEN = "COSMIC_AGENT_CHOSEN"

--- Environment variable telling a held session it was restarted, carrying its id and whether auto mode is on.
AgentRun.GOES_ON = "COSMIC_AGENT_GOES_ON"

--- Returns the value for GOES_ON, or "" for a session's first start.
function AgentRun.goes_on(r: Run): string
  local from = r.from
  return if from == nil then "" else from.id .. (if from.auto then " on" else " off" end) end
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
function AgentRun.kept_out(r: Run, here: string, named?: string): {string}
  local out: mut {string} = {}
  local data, _ = Fs.data_dir("cosmic", { environment = r.environment, make = false })
  if data ~= nil then out[#out + 1] = data end
  local cache = cosmic_cache(r)
  if cache ~= nil then out[#out + 1] = cache end
  -- Block both the default and --mcp config directories and their symlink targets: a tool that could write the config
  -- would control what the next session starts and with what permissions.
  local configs: mut {string} = { AgentRun.mcp_config(r) }
  if named ~= nil then configs[#configs + 1] = named end
  for _, config in ipairs(configs) do
    local absolute = if config:sub(1, 1) == "/" then config else AgentRun.cwd(r) .. "/" .. config end
    out[#out + 1] = Fs.dirname(absolute)
    local real, _ = Fs.absolute(absolute)
    if real ~= nil then out[#out + 1] = Fs.dirname(real) end
  end
  -- The stored keys file sits beside the default config and may also be a symlink elsewhere.
  local keys = Factotum.path(r.io.env)
  local real_keys, _ = Fs.absolute(keys or "")
  if keys ~= nil and real_keys ~= nil then out[#out + 1] = real_keys end
  -- Block secret files named by the environment so no requested grant can open them. Files inside the working
  -- directory are already accessible to tools.
  local own = AgentRun.cwd(r)
  for _, name in ipairs({ "GITHUB_APP_KEY_FILE", "ANTHROPIC_IDENTITY_TOKEN_FILE" }) do
    local file = r.io.env(name) or ""
    if file ~= "" then
      local real = by_real_name(if file:sub(1, 1) == "/" then file else own .. "/" .. file end)
      if not Fs.within(real, here) then out[#out + 1] = real end
    end
  end
  return out
end

--- Parses a --grant `text` with `~` expanded to HOME and the path made absolute without following symlinks.
--- [`Policy.of`] resolves symlinks and rejects planted ones.
function AgentRun.grant_of(r: Run, text: string, here: string): Sandbox.Path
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
function AgentRun.committer(here: string): Git.Person?
  local person, _ = Git.author(here)
  if person == nil or #person.name + #person.email > 1000 or (person.name .. person.email):find("%c") ~= nil then
    return nil
  end
  return person
end

--- Builds the tool policy config for `here` from `got`, or returns nil and an error message.
function AgentRun.config_of(r: Run, got: Flags.Parsed, here: string): Policy.Config?, string
  local grants: mut {Sandbox.Path} = {}
  for _, given_grant in ipairs(got.all["--grant"] or {}) do
    local given = AgentRun.grant_of(r, given_grant, here)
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
  if AgentRun.judges(got) and (got.values["--sandbox"] == "off" or got.set["--network"] == true) then
    return nil, "--auto judges hosts that the sandbox refuses, but " ..
      (if got.set["--network"] == true then "--network" else "--sandbox off" end) .. " refuses none; omit one of them"
  end
  local executable, _ = Proc.executable()
  return { mode = got.values["--sandbox"] or "write", home = AgentRun.sandbox_home(r), seed = cosmic_cache(r),
    path = r.io.env("PATH"), user_home = r.io.env("HOME"), kept_out = AgentRun.kept_out(r, here, got.values["--mcp"]),
    network = got.set["--network"] == true, connect = connect, grants = grants,
    asks = AgentRun.answers(r, got), person = AgentRun.committer(here),
    cert_file = r.io.env("SSL_CERT_FILE"), executable = executable, mark = r.mark }, ""
end

--- Returns the tool policy for `here`, false for --sandbox off, or nil and a failure.
function AgentRun.tools_policy(here: string, config: Policy.Config): (Sandbox.Policy | false) | (nil, Failure)
  if config.mode == "off" then return false end
  return Policy.of(here, config)
end

--- Returns the tool policy for `here` from `got`, false for --sandbox off, or nil and a failure.
function AgentRun.policy_of(r: Run, got: Flags.Parsed, here: string): (Sandbox.Policy | false) | (nil, Failure)
  local config, why = AgentRun.config_of(r, got, here)
  if config == nil then return nil, Failure.new(why) end
  return AgentRun.tools_policy(here, config)
end

--- Returns an error message if a file named by `got` or the environment for the agent to read is unsafe to open
--- because a command may have planted a symlink to it, or "" otherwise. Excludes certificates
--- (cmd/cosmic/agent_hold.tl's `session_policy`).
function AgentRun.planted_file(r: Run, got: Flags.Parsed, here: string, config: Policy.Config?): string
  local named: {{string}} = { { "--run-text", got.values["--run-text"] or "" },
    if got.values["--mcp"] ~= nil then { "--mcp", got.values["--mcp"] or "" } else { "the MCP config", AgentRun.mcp_config(r) } end,
    { "GITHUB_APP_KEY_FILE", r.io.env("GITHUB_APP_KEY_FILE") or "" },
    -- Read only when no key is given ([`Auth.from`]).
    { "ANTHROPIC_IDENTITY_TOKEN_FILE", if (r.io.env("ANTHROPIC_API_KEY") or "") == "" and
        (r.io.env("ANTHROPIC_AUTH_TOKEN") or "") == "" then r.io.env("ANTHROPIC_IDENTITY_TOKEN_FILE") or "" else "" end } }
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
function AgentRun.left_out(r: Run, got: Flags.Parsed): {string}
  local config, _ = AgentRun.config_of(r, got, AgentRun.cwd(r))
  -- A refused config is reported where the policy is made.
  return if config ~= nil then Policy.left_out(AgentRun.cwd(r), config) else {} end
end

return AgentRun
