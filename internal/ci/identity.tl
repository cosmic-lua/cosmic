--- `cosmic-ci identity-run -- EXECUTABLE [ARG...]`: runs a command with
--- a Claude access token kept in a file, for agent-eval.yml. No Claude
--- key is stored: this trades the job's GitHub OIDC token for the access
--- token by workload identity federation (cosmic.agent.auth), and the
--- command finds the token's file in ANTHROPIC_AUTH_TOKEN_FILE.
---
--- The trade is made here, and not by the command, because a GitHub token
--- may be traded once, and an eval asks from a new process each time. An
--- access token lives at most twice what is left of the 5 minutes of the
--- GitHub token it was traded for, so this writes a new one every 3
--- minutes, from a new GitHub token, trying each sign-in 3 times.
---
--- The command runs without the variables that mint GitHub tokens for any
--- audience (ACTIONS_ID_TOKEN_REQUEST_*). The file is in a new directory
--- under the temporary directory, not RUNNER_TEMP: the agent's sandbox
--- lets a model's program read the parent of a `bin` on PATH, and
--- RUNNER_TEMP/bin is on it. A SIGHUP, SIGINT or SIGTERM (the job
--- cancelled) ends the command's process group, and this exits as a shell does for a
--- command the signal ended.
local Auth = require("cosmic.agent.auth")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Signal = require("cosmic.signal")

--- A started command.
local record Started
  --- Waits up to `ns` for it to end: its exit status, or nil and
  --- Poll.TIMEOUT where it still runs, or nil and why.
  wait: function(ns: integer): integer?, string
  --- Ends it, where it still runs.
  close: function()
end

--- What a GET answered, as far as it is read here: a record of this module's own, since the pinned release and the tree
--- each name the library's reply otherwise.
local record Answer
  status: integer
  body: string
end

local record Identity
  type Answer = Answer
  type Started = Started
  --- The calls into the host, so a test can replace them.
  record Host
    --- One GET of `url` with `headers`: the status and the body, or nil and why.
    get: function(url: string, headers: {string:string}): Identity.Answer?, string
    --- Trades the GitHub token `jwt` for an access token by the federation `env` names, or nil and why.
    trade: function(env: {string:string}, jwt: string): string?, string
    --- A new directory only this user may read, or nil and why.
    fresh: function(): string?, string
    --- Removes the directory `dir` and what it holds.
    discard: function(dir: string)
    --- Starts `argv` with `env` as its whole environment, or nil and why.
    start: function(argv: {string}, env: {string:string}): Started?, string
    --- The monotonic clock, in nanoseconds.
    now: function(): integer
    --- Waits `ns`.
    sleep: function(ns: integer)
    --- The signal caught since this began, 0 for none.
    cancelled: function(): integer
    --- Writes `line` and a newline to standard output.
    say: function(line: string)
    --- Writes `line` and a newline to standard error.
    warn: function(line: string)
  end
  --- Mints a GitHub OIDC token, trades it and writes the access token to
  --- `file`, trying 3 times: true, or false and why the last try failed.
  sign_in: function(env: {string:string}, host: Host, file: string): boolean, string
  --- Runs `argv` with a fresh access token kept in a file: its
  --- exit status, 128 and the signal's number where a signal ended it, or
  --- 1 where it could not start.
  run: function(argv: {string}, env: {string:string}, host: Host): integer
  --- `cosmic-ci identity-run`, in the process's environment.
  command: function(argv: {string}): integer
end

--- How often a new access token is written: one lives about 10 minutes, so an ask started on it has 7 left.
local REFRESH_NS <const> = Clock.minutes(3)

--- How soon a refresh that failed is made again.
local AGAIN_NS <const> = Clock.seconds(20)

--- How long one wait for the command lasts, between looks for a signal.
local SLICE_NS <const> = Clock.seconds(1)

--- How many times a sign-in is tried, and the wait between tries.
local TRIES <const> = 3
local RETRY_NS <const> = Clock.seconds(5)

local AUDIENCE <const> = "https://api.anthropic.com"

--- What mints a GitHub token, which a job has where it holds `id-token: write`: the command is given neither.
local URL <const> = "ACTIONS_ID_TOKEN_REQUEST_URL"
local BEARER <const> = "ACTIONS_ID_TOKEN_REQUEST_TOKEN"

--- One try of a sign-in.
local function sign_in_once(env: {string:string}, host: Identity.Host, file: string): boolean, string
  local url = (env[URL] or "") .. "&audience=" .. AUDIENCE
  local response, trouble = host.get(url, { Authorization = "bearer " .. (env[BEARER] or "") })
  if response == nil then return false, trouble end
  if response.status ~= 200 then return false, "HTTP " .. tostring(response.status) end
  local answer, unread = Json.decode_object(response.body)
  if answer == nil then return false, "the response is not a JSON object: " .. tostring(unread) end
  local token = answer["value"]
  if not token is string or token == "" then return false, "the response has no token" end
  local access, untraded = host.trade(env, token)
  if access == nil then return false, untraded end
  -- On a line of its own, whatever the command has written: GitHub reads no mask within a line.
  host.say("\n::add-mask::" .. access)
  -- Fs.write goes through a temporary file and a rename: the command never reads half a token.
  local wrote, why = Fs.write(file, access, 0x180)
  if not wrote then return false, tostring(why) end
  return true, ""
end

function Identity.sign_in(env: {string:string}, host: Identity.Host, file: string): boolean, string
  local trouble = ""
  for try = 1, TRIES do
    if try > 1 then host.sleep(RETRY_NS) end
    local ok, why = sign_in_once(env, host, file)
    if ok then return true, "" end
    trouble = why
  end
  return false, trouble
end

--- Waits for the command, writing a fresh token every REFRESH_NS: its exit status.
local function supervise(env: {string:string}, host: Identity.Host, file: string, started: Started): integer
  local due = host.now() + REFRESH_NS
  while true do
    local caught = host.cancelled()
    if caught ~= 0 then
      host.warn("identity-run: ended by signal " .. tostring(caught))
      return 128 + caught
    end
    local status, waited = started.wait(SLICE_NS)
    if status ~= nil then return status end
    if waited ~= Poll.TIMEOUT then
      host.warn("identity-run: waiting for the command failed: " .. waited)
      return 1
    end
    if host.now() >= due then
      local again, refused = Identity.sign_in(env, host, file)
      due = host.now() + (if again then REFRESH_NS else AGAIN_NS end)
      if not again then
        host.warn("identity-run: could not refresh the access token: " .. refused)
      end
    end
  end
end

function Identity.run(argv: {string}, env: {string:string}, host: Identity.Host): integer
  for _, name in ipairs({ URL, BEARER }) do
    if (env[name] or "") == "" then
      host.warn("identity-run: " .. name .. " is not set: the job needs id-token: write")
      return 1
    end
  end
  local dir, unmade = host.fresh()
  if dir == nil then
    host.warn("identity-run: " .. unmade)
    return 1
  end
  local file = dir .. "/token"
  local signed, trouble = Identity.sign_in(env, host, file)
  if not signed then
    host.discard(dir)
    host.warn("identity-run: could not sign in: " .. trouble)
    return 1
  end
  local given: mut {string:string} = {}
  for name, value in pairs(env) do
    given[name] = value
  end
  given[URL] = nil
  given[BEARER] = nil
  given["ANTHROPIC_AUTH_TOKEN_FILE"] = file
  local started, failed = host.start(argv, given)
  local status = 1
  if started == nil then
    host.warn("identity-run: could not start " .. tostring(argv[1]) .. ": " .. failed)
  else
    status = supervise(env, host, file, started)
    started.close()
  end
  host.discard(dir)
  return status
end

--- One GET over the network.
local function fetched(url: string, headers: {string:string}): Identity.Answer?, string
  -- `classical`: GitHub's API offered no hybrid ML-KEM key exchange (2026-12-08).
  local got, why = Http.get(url, { headers = headers, timeout_ns = Clock.seconds(10), classical = true })
  if got == nil then return nil, tostring(why) end
  return { status = got.status, body = got.body }, ""
end

--- The trade, by the agent's own sign-in, which says it as the header of a request.
local function traded(env: {string:string}, jwt: string): string?, string
  local sign, why = Auth.from(function(name: string): string?
    if name == "ANTHROPIC_IDENTITY_TOKEN" then return jwt end
    if name == "ANTHROPIC_IDENTITY_TOKEN_FILE" or name == "ANTHROPIC_API_KEY" or name == "ANTHROPIC_AUTH_TOKEN" then
      return nil
    end
    return env[name]
  end, env["ANTHROPIC_BASE_URL"] or AUDIENCE)
  if sign == nil then return nil, tostring(why) end
  local headers, refused = sign()
  if headers == nil then return nil, tostring(refused) end
  local token = (headers["authorization"] or ""):match("^Bearer (.+)$")
  if token == nil then return nil, "the trade gave no bearer token" end
  return token, ""
end

--- Starts `argv` on this host, in the checkout (`cosmic-ci` itself runs in a staged copy of the driver): its program is
--- found on PATH, as a shell finds it.
local function begin(argv: {string}, env: {string:string}): Started?, string
  local path, missing = Proc.find(argv[1] or "")
  if path == nil then return nil, tostring(missing) end
  local whole: mut {string} = { path }
  for i, word in ipairs(argv) do
    if i > 1 then whole[#whole + 1] = word end
  end
  -- The job's own timeout is the limit.
  local handle, trouble = Child.start(whole, { env = env, cwd = env["GITHUB_WORKSPACE"], timeout_ns = Child.FOREVER })
  if handle == nil then return nil, tostring(trouble) end
  return {
    wait = function(ns: integer): integer?, string
      -- In words, as the pinned release's handle returns them too.
      local done, waited = Child.wait_any({ handle }, ns)
      if done == nil then return nil, tostring(waited) end
      local result, why = done:wait()
      if result == nil then return nil, tostring(why) end
      return Child.shell_status(result), ""
    end,
    close = function()
      local _, _ = handle:close()
    end,
  }, ""
end

function Identity.command(argv: {string}): integer
  if argv[1] == nil then
    local _, _ = Descriptor.put(Descriptor.stderr, "usage: cosmic-ci identity-run -- EXECUTABLE [ARG...]\n")
    return 2
  end
  local guard <close> = assert(Signal.guard())
  local status = Identity.run(argv, Env.all(), {
    get = fetched,
    trade = traded,
    fresh = function(): string?, string
      local dir, why = Fs.mkdtemp("claude-token")
      if dir == nil then return nil, tostring(why) end
      return dir, ""
    end,
    discard = function(dir: string)
      local _, _ = Fs.remove_tree(dir)
    end,
    start = begin,
    now = Clock.monotonic_ns,
    sleep = function(ns: integer)
      local _, _ = Clock.sleep(ns)
    end,
    cancelled = function(): integer
      return guard:cancelled()
    end,
    say = function(line: string)
      local _, _ = Descriptor.put(Descriptor.stdout, line .. "\n")
    end,
    warn = function(line: string)
      local _, _ = Descriptor.put(Descriptor.stderr, line .. "\n")
    end,
  })
  -- Released, not closed: the signal, if one came, is in the status.
  local _, _ = guard:release()
  return status
end

return Identity
