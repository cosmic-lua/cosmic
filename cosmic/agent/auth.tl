--- @public
--- How `cosmic agent` signs its requests, in the order the SDKs look:
--- ANTHROPIC_API_KEY, else ANTHROPIC_AUTH_TOKEN, else Workload Identity
--- Federation, whose identity token (a JWT from the workload's identity
--- provider) is exchanged at /v1/oauth/token for a short-lived access
--- token, and exchanged again before that one expires.
---
--- cosmic agent calls the Claude API, signed with the first of these that
--- is set:
---
---     ANTHROPIC_API_KEY      an API key, sent as x-api-key
---     ANTHROPIC_AUTH_TOKEN   an OAuth token, sent as a bearer token
---     federation             Workload Identity Federation, below
---
--- Federation exchanges an identity token from the workload's identity
--- provider (a JWT) at /v1/oauth/token for a short-lived access token,
--- and exchanges again two minutes before that one expires. It needs:
---
---     ANTHROPIC_FEDERATION_RULE_ID    the rule (fdrl_...)
---     ANTHROPIC_ORGANIZATION_ID       the organization's UUID
---     ANTHROPIC_IDENTITY_TOKEN_FILE   the JWT's file, read at each exchange,
---       or ANTHROPIC_IDENTITY_TOKEN   the JWT itself
---     ANTHROPIC_WORKSPACE_ID          the workspace (wrkspc_...), where the
---                                     rule has more than one
---     ANTHROPIC_SERVICE_ACCOUNT_ID    the service account (svac_...), optional
---
--- ANTHROPIC_BASE_URL, where set, replaces https://api.anthropic.com.
---
--- --model opus (the default) is claude-opus-5-6, --model sonnet is
--- claude-sonnet-5-6, and --model haiku is claude-haiku-5-5: the latest
--- of each. --effort is low for haiku and medium for the rest, unless it
--- says another.
--- Thinking is adaptive, and a refusal falls back to another model on
--- the server.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Oauth = require("cosmic.oauth")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

local record Auth
  --- Sends one request: Http.request's shape, so a test can stand in.
  type Send = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
  --- The headers that sign the next request, or nil and why.
  type Sign = function(): ({string: string}) | (nil, Failure)
  --- The clock, in nanoseconds. A test stands in for it.
  mut now_ns: function(): integer
  --- The variables that hold a secret of the agent's: the API's
  --- credentials, the keys of OpenAI, OpenRouter and Google, and GitHub's token.
  SECRETS: {string}

  --- What [`Auth.hand`] hands a child: its environment without the secrets, and the descriptor that holds them.
  record Handed
    --- The child's whole environment ([`Child.Options`] `env`): this process's, without the secrets.
    env: {string: string}
    --- The child's descriptors ([`Child.Options`] `fds`).
    fds: {integer: integer}
    --- Closes this process's own end, once the child has started or failed to.
    release: function()
  end
  --- The variable that names the descriptor a child reads its secrets from.
  KEYS_VARIABLE: string
  --- That descriptor, in the child.
  KEYS_FD: integer
end

Auth.KEYS_VARIABLE = "COSMIC_AGENT_KEYS_FD"
Auth.KEYS_FD = 200

Auth.SECRETS = { "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_IDENTITY_TOKEN", "OPENAI_API_KEY",
  "OPENROUTER_API_KEY", "GEMINI_API_KEY", "GITHUB_TOKEN" }

Auth.now_ns = Clock.now_ns

-- An access token is exchanged again this long before it expires.
local MARGIN_NS <const> = Clock.minutes(2)

--- An access token, and when it expires (nanoseconds).
local record Held
  token: string
  until_ns: integer
end

--- Exchanges the identity token for an access token, or nil and why.
local function exchange(env: function(string): string?, base: string, send: Auth.Send): (Held) | (nil, Failure)
  local jwt = env("ANTHROPIC_IDENTITY_TOKEN")
  local file = env("ANTHROPIC_IDENTITY_TOKEN_FILE")
  if file ~= nil and file ~= "" then
    -- Read again at each exchange: a projected token turns over on disk.
    local read, why = Fs.read(file)
    if read == nil then return nil, Failure.within(why, "ANTHROPIC_IDENTITY_TOKEN_FILE") end
    jwt = read:match("^%s*(.-)%s*$")
  end
  local body: mut {string: Json.Value} = {
    grant_type = "urn:ietf:params:oauth:grant-type:jwt-bearer",
    assertion = jwt or "",
    federation_rule_id = env("ANTHROPIC_FEDERATION_RULE_ID") or "",
    organization_id = env("ANTHROPIC_ORGANIZATION_ID") or "",
  }
  local account, workspace = env("ANTHROPIC_SERVICE_ACCOUNT_ID"), env("ANTHROPIC_WORKSPACE_ID")
  if account ~= nil and account ~= "" then body["service_account_id"] = account end
  if workspace ~= nil and workspace ~= "" then body["workspace_id"] = workspace end
  local text, why = Json.encode(body)
  if text == nil then return nil, why end
  local started = Auth.now_ns()
  local got, send_why = send("POST", base .. "/v1/oauth/token", { headers = { ["content-type"] = "application/json" },
    body = text, timeout_ns = Clock.seconds(60), retry = { attempts = 3, statuses = { 429, 500, 502, 503, 529 } } })
  if got == nil then return nil, Failure.within(send_why, "federation") end
  if got.status ~= 200 then
    return nil, Failure.new("federation: HTTP " .. tostring(got.status) .. ": " .. got.body)
  end
  local made, bad = Oauth.tokens(got)
  if made == nil then return nil, Failure.within(bad, "federation") end
  return { token = made.access_token, until_ns = started + Clock.seconds(made.expires_in_seconds or 3600) }
end

--- What signs every request with `headers`.
local function fixed(headers: {string: string}): Auth.Sign
  return function(): ({string: string}) | (nil, Failure)
    return headers
  end
end

--- What signs requests with the key in `variable`, sent alone in `header`, or with none as a bearer token; nil and why
--- where `env` reads none. `docs` is the module that says more.
function Auth.keyed(env: function(string): string?, variable: string, docs: string, header?: string): (Auth.Sign) | (nil, Failure)
  local key = env(variable)
  if key == nil or key == "" then
    return nil, Failure.new("no credential: set " .. variable .. " (cosmic docs " .. docs .. ")")
  end
  return fixed(if header ~= nil then { [header] = key } else { authorization = "Bearer " .. key } end)
end

--- The headers of a JSON request that `signed`, what a [`Auth.Sign`] gave, signs: a table of its own.
function Auth.headers(signed: {string: string}): mut {string: string}
  local out: mut {string: string} = { ["content-type"] = "application/json" }
  for name, value in pairs(signed) do
    out[name] = value
  end
  return out
end

--- An API's root: what `env` reads for `variable`, less any slash at its end, else `root`.
function Auth.root(env: function(string): string?, variable: string, root: string): string
  local set = env(variable)
  return if set ~= nil and set ~= "" then (set:gsub("/+$", "")) else root end
end

--- What signs requests, from the environment `env` reads: nil and why
--- where it holds no credential. `send` makes federation's exchange.
function Auth.from(env: function(string): string?, base: string, send?: Auth.Send): (Auth.Sign) | (nil, Failure)
  local key = env("ANTHROPIC_API_KEY")
  if key ~= nil and key ~= "" then
    return fixed({ ["x-api-key"] = key })
  end
  local token = env("ANTHROPIC_AUTH_TOKEN")
  if token ~= nil and token ~= "" then
    return fixed({ authorization = "Bearer " .. token, ["anthropic-beta"] = "oauth-2025-04-20" })
  end
  local rule, org = env("ANTHROPIC_FEDERATION_RULE_ID"), env("ANTHROPIC_ORGANIZATION_ID")
  local jwt, file = env("ANTHROPIC_IDENTITY_TOKEN"), env("ANTHROPIC_IDENTITY_TOKEN_FILE")
  if rule == nil or rule == "" or org == nil or org == "" or ((jwt == nil or jwt == "") and (file == nil or file == "")) then
    return nil, Failure.new("no credential: set ANTHROPIC_API_KEY, ANTHROPIC_AUTH_TOKEN, or federation's variables " ..
        "(cosmic docs cosmic.agent.auth)")
  end
  local go: Auth.Send = send or Http.request
  local held: Held? = nil
  return function(): ({string: string}) | (nil, Failure)
    local now = held
    if now == nil or Auth.now_ns() >= now.until_ns - MARGIN_NS then
      local got, why = exchange(env, base, go)
      if got == nil then return nil, why end
      held, now = got, got
    end
    return { authorization = "Bearer " .. now.token }
  end
end

--- Moves each of [`Auth.SECRETS`] that is set out of the memory this
--- process started with ([`Env.hide`]): on macOS any process of its user
--- that no sandbox holds reads that memory (KERN_PROCARGS2). The
--- agent and the children it hands them to still read them; a tool's
--- policy hands none.
function Auth.hide_secrets()
  for _, name in ipairs(Auth.SECRETS) do
    local _ = Env.hide(name)
  end
end

--- Hands each of [`Auth.SECRETS`] that is set to a child that calls [`Auth.take`], by a descriptor and not by its
--- environment, so that no secret is ever in the memory the child starts with: the child's own [`Auth.hide_secrets`]
--- moves one only once its code runs. Nil and why where they do not fit a pipe, which takes them whole before
--- the child is there to read them. `read`, where given, reads the secrets in the environment's place.
---
---     local handed = assert(Auth.hand())
---     local child = Child.start(argv, { env = handed.env, fds = handed.fds, timeout_ns = Child.FOREVER })
---     handed.release()
function Auth.hand(read?: function(string): string?): (Auth.Handed) | (nil, Failure)
  local env = Env.all()
  -- `NAME=value` and a NUL each, as an environment is written: a value is any bytes but a NUL.
  local parts: mut {string} = {}
  for _, name in ipairs(Auth.SECRETS) do
    local value = if read ~= nil then read(name) else env[name] end
    if value ~= nil then parts[#parts + 1] = name .. "=" .. value .. "\0" end
    env[name] = nil
  end
  local text = table.concat(parts)
  env[Auth.KEYS_VARIABLE] = tostring(Auth.KEYS_FD)
  local ends, why = sys.pipe()
  if ends == nil then return nil, Failure.new("the credentials: " .. tostring(why)) end
  local put: integer? = nil
  local put_why = "they are " .. String.counted(#text, "byte") .. ", more than a pipe holds"
  local ready, ready_why = sys.set_nonblocking(ends.writer, true)
  if ready then
    local count, write_why, errno = sys.write(ends.writer, text)
    put = count
    if count == nil and errno ~= sys.EAGAIN then put_why = write_why end
  else
    put_why = tostring(ready_why)
  end
  local _, _ = sys.close(ends.writer)
  if put ~= #text then
    local _, _ = sys.close(ends.reader)
    return nil, Failure.new("the credentials: " .. put_why)
  end
  return { env = env, fds = { [Auth.KEYS_FD] = ends.reader }, release = function()
    local _, _ = sys.close(ends.reader)
  end }
end

--- Sets the variables of [`Auth.SECRETS`] that the process which started this one handed it ([`Auth.hand`]), and
--- closes the descriptor they came by. Nothing where it handed none; nil and why where they cannot be read.
function Auth.take(): (true) | (nil, Failure)
  local named = Env.get(Auth.KEYS_VARIABLE)
  if named == nil then return true end
  local _, _ = Env.set(Auth.KEYS_VARIABLE, nil)
  local fd = math.tointeger(tonumber(named))
  if fd == nil or fd < 3 then
    return nil, Failure.new(Auth.KEYS_VARIABLE .. " names no descriptor: " .. named)
  end
  local parts: mut {string} = {}
  while true do
    local chunk, why, errno = sys.read(fd, 65536)
    if chunk == nil and errno ~= sys.EINTR then
      return nil, Failure.new(Auth.KEYS_VARIABLE .. "=" .. named .. ": " .. tostring(why))
    end
    if chunk == "" then break end
    if chunk ~= nil then parts[#parts + 1] = chunk end
  end
  local _, _ = sys.close(fd)
  local secrets: mut {string: string} = {}
  for name, value in table.concat(parts):gmatch("([^=%z]+)=([^%z]*)%z") do
    secrets[name] = value
  end
  for _, name in ipairs(Auth.SECRETS) do
    local value = secrets[name]
    if value ~= nil then
      local set, why = Env.set(name, value)
      if not set then return nil, why end
    end
  end
  return true
end

return Auth
