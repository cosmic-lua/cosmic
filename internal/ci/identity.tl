--- `cosmic-ci identity-run -- EXECUTABLE [ARG...]` runs a command with a Claude access token kept in a file, for
--- agent-eval.yml. No Claude key is stored: `identity-run` trades the job's GitHub OIDC token for an access token
--- using workload identity federation (cosmic.agent.auth), and passes the token file path in
--- ANTHROPIC_AUTH_TOKEN_FILE.
---
--- `identity-run` performs the trade instead of the command because a GitHub token can be traded only once, and an
--- eval runs from a new process each time. An access token lives at most twice the remaining time of its 5-minute
--- GitHub token, so `identity-run` writes a new access token every 3 minutes from a new GitHub token, trying each
--- sign-in 3 times.
---
--- The command runs without the variables that mint GitHub tokens for any audience (ACTIONS_ID_TOKEN_REQUEST_*). The
--- token file lives in a new directory under the temporary directory, not RUNNER_TEMP. The agent's sandbox lets a
--- model's program read the parent of a `bin` on PATH, and RUNNER_TEMP/bin is on PATH. SIGHUP, SIGINT or SIGTERM (a
--- cancelled job) ends the command's process group, and `identity-run` exits with the shell status for a command
--- ended by that signal.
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
  --- Waits up to `ns` for the command to end. Returns its exit status, nil and Poll.TIMEOUT if it is still running,
  --- or nil and an error message on failure.
  wait: function(ns: integer): integer?, string
  --- Ends the command if it is still running.
  close: function()
end

--- The HTTP GET response fields used by this module. This module defines its own record because the pinned release
--- and the tree name the library's response type differently.
local record Answer
  status: integer
  body: string
end

local record Identity
  type Answer = Answer
  type Started = Started
  --- The calls into the host, so a test can replace them.
  record Host
    --- Sends an HTTP GET to `url` with `headers` and returns the status and body, or nil and an error message if the
    --- request fails.
    get: function(url: string, headers: {string:string}): Identity.Answer?, string
    --- Trades the GitHub token `jwt` for an access token using the federation named in `env`. Returns nil and an
    --- error message on failure.
    trade: function(env: {string:string}, jwt: string): string?, string
    --- Creates a new directory readable only by this user and returns its path, or nil and an error message on
    --- failure.
    fresh: function(): string?, string
    --- Removes the directory `dir` and what it holds.
    discard: function(dir: string)
    --- Starts `argv` with `env` as its entire environment. Returns a handle, or nil and an error message on failure.
    start: function(argv: {string}, env: {string:string}): Started?, string
    --- Returns the monotonic clock in nanoseconds.
    now: function(): integer
    --- Waits `ns`.
    sleep: function(ns: integer)
    --- Returns the signal number caught since the run began, or 0 if none was caught.
    cancelled: function(): integer
    --- Writes `line` and a newline to standard output.
    say: function(line: string)
    --- Writes `line` and a newline to standard error.
    warn: function(line: string)
  end
  --- Mints a GitHub OIDC token, trades it, and writes the access token to `file`, trying up to 3 times. Returns true
  --- on success, or false and the error message from the last attempt.
  sign_in: function(env: {string:string}, host: Host, file: string): boolean, string
  --- Runs `argv` with a fresh access token kept in a file. Returns the command's exit status, 128 plus the signal
  --- number if a signal ended it, or 1 if it could not start.
  run: function(argv: {string}, env: {string:string}, host: Host): integer
  --- Runs `cosmic-ci identity-run` in the process's environment and returns its exit status.
  command: function(argv: {string}): integer
end

--- Interval between access token refreshes. A token lives about 10 minutes, so a request started on it has 7 minutes
--- left.
local REFRESH_NS <const> = Clock.minutes(3)

--- Delay before retrying a failed refresh.
local AGAIN_NS <const> = Clock.seconds(20)

--- Duration of each wait for the command between checks for a signal.
local SLICE_NS <const> = Clock.seconds(1)

--- Maximum sign-in attempts and the delay between attempts.
local TRIES <const> = 3
local RETRY_NS <const> = Clock.seconds(5)

local AUDIENCE <const> = "https://api.anthropic.com"

--- Environment variables for minting a GitHub token, set when a job has `id-token: write`. Neither variable is passed
--- to the command.
local URL <const> = "ACTIONS_ID_TOKEN_REQUEST_URL"
local BEARER <const> = "ACTIONS_ID_TOKEN_REQUEST_TOKEN"

--- Performs one sign-in attempt.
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
  -- Put the mask on its own line regardless of what the command wrote: GitHub does not recognize a mask within a
  -- line.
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

--- Waits for the command, writing a fresh token every REFRESH_NS, and returns its exit status.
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

--- Sends one HTTP GET over the network.
local function fetched(url: string, headers: {string:string}): Identity.Answer?, string
  -- `classical`: GitHub's API offered no hybrid ML-KEM key exchange (2026-12-08).
  local got, why = Http.get(url, { headers = headers, timeout_ns = Clock.seconds(10), classical = true })
  if got == nil then return nil, tostring(why) end
  return { status = got.status, body = got.body }, ""
end

--- Trades `jwt` using the agent's own sign-in, which returns the access token as a request header.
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

--- Starts `argv` on this host in the checkout (`cosmic-ci` itself runs in a staged copy of the driver), finding the
--- program on PATH as a shell does.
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
      -- Return errors as strings, matching the pinned release's handle.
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
