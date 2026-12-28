--- GitHub's device flow for a program that acts as the person running it. The program shows a code, the person enters
--- it at github.com/login/device, and the program gets a user access token for a GitHub App or OAuth App. No client
--- secret is needed, so a client id can ship in the program. An expiring App token lasts 8 hours and its refresh
--- token lasts 6 months. Refreshing a device-flow token also takes no secret.
---
---     local opts = { timeout_ns = Clock.seconds(30) }
---     local code = assert(GithubDevice.start(client_id, opts))
---     print("enter " .. code.user_code .. " at " .. code.verification_uri)
---     local token: GithubDevice.Token? = nil
---     while token == nil do
---       assert(Clock.sleep(Clock.seconds(code.interval_seconds)))
---       local got = assert(GithubDevice.poll(client_id, code.device_code, opts))
---       if got.token ~= nil then token = got.token end
---       if got.interval_seconds ~= nil then code.interval_seconds = got.interval_seconds end
---     end
---
--- No error includes a token or code. Errors show what GitHub returns, never what was sent.
--- @public

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Github = require("cosmic.github")
local Json = require("cosmic.json")
local JsonApi = require("internal.cosmic.json_api")
local Oauth = require("cosmic.oauth")

local record GithubDevice
  --- What each call takes.
  record Options
    --- How long each request may take.
    timeout_ns: integer
    --- github.com's root, for the device flow's endpoints: `https://github.com` when nil.
    web?: string
    --- The API's root: `https://api.github.com` when nil.
    api?: string
    --- Sends a request: [`Http.request`] when nil. A test hands its own.
    request?: Github.Request
    --- Whether requests to github.com and the API also allow a classical key exchange ([`Http.Options.classical`]).
    --- Defaults to true. When true, codes and tokens fall back to a classical exchange if the host offers no hybrid
    --- ML-KEM exchange. When false, requests fail against such hosts, including api.github.com.
    classical?: boolean
    --- [`GithubDevice.reach`]: add the repository to the App's installation on its owner where it is missing,
    --- which changes the person's installation. False by default: reach only reports.
    add?: boolean
  end

  --- What [`GithubDevice.start`] gives: the codes, and how often to poll.
  record Code
    --- The code the program polls with: never shown to the person.
    device_code: string
    --- The code the person enters: `WDJB-MJHT`.
    user_code: string
    --- Where the person enters it: `https://github.com/login/device`.
    verification_uri: string
    --- Seconds until both codes stop working (900).
    expires_in_seconds: integer
    --- The fewest seconds between two polls (5): longer once GitHub asks to slow down.
    mut interval_seconds: integer
  end

  --- A user access token.
  record Token
    --- The token: `ghu_...` for a GitHub App's.
    token: string
    --- The token that makes a new one: nil where the token does not expire.
    refresh?: string
    --- When the token stops working, in Unix seconds: nil where it does not.
    expires_at?: integer
    --- When the refresh token stops working, in Unix seconds.
    refresh_expires_at?: integer
  end

  --- Whether a user token reaches a repository through the App, as [`GithubDevice.reach`] finds it.
  record Reach
    --- One of: "yes" (the App is installed on the repository), "added" (added to the installation; `add` only),
    --- "account" (installed on the owner, not the repository; returned without `add` or when GitHub refuses the add),
    --- or "none" (not installed on the owner).
    state: string
    --- The installation on its owner, where there is one.
    installation?: integer
    --- Where the person fixes it on github.com: the installation's settings, or the App's install page with the owner
    --- chosen. Nil where state is "yes" or "added".
    fix?: string
  end

  --- Result of a poll: a token once the person enters the code, or nil while waiting (with a longer interval if
  --- GitHub asks to slow down).
  record Poll
    --- The token, once the person entered the code.
    token?: Token
    --- The new interval in seconds, where GitHub asked for one.
    interval_seconds?: integer
  end
end

--- Where the device flow's endpoints are.
local WEB <const> = "https://github.com"

local refuse <const> = Failure.refuser("github")

-- TODO: take strict post-quantum TLS here by default once github.com and api.github.com offer a hybrid ML-KEM key
-- exchange.
--- POSTs `body` as JSON to `path` on github.com (or `opts.web` in tests) and returns the reply regardless of status.
local function send_json(path: string, body: {string: Json.Value}, opts: GithubDevice.Options): (Http.Reply) | (nil, Failure)
  local send: Github.Request = opts.request or Http.request
  local text, etrouble = Json.encode(body)
  if text == nil then return nil, etrouble end
  local how: Http.RequestOptions = { timeout_ns = opts.timeout_ns, body = text, follow = false, classical = opts.classical ~= false,
    max_bytes = 64 * 1024, headers = {
      Accept = "application/json", ["Content-Type"] = "application/json", ["User-Agent"] = "cosmic" } }
  local root = ((opts.web or WEB):gsub("/+$", ""))
  local response, trouble = send("POST", root .. path, how)
  if response == nil then
    -- The transport's error may quote the URL, never the body: the body holds the codes.
    return refuse("POST " .. path .. ": " .. tostring(trouble))
  end
  return response
end

--- POSTs `body` as JSON to `path`, as [`send_json`] does, and reads a JSON object back from a 200.
local function post(path: string, body: {string: Json.Value}, opts: GithubDevice.Options): ({string: Json.Value}) | (nil, Failure)
  local response, why = send_json(path, body, opts)
  if response == nil then return nil, why end
  if response.status ~= 200 then
    local object = Json.decode_object(response.body)
    local said = if object ~= nil then Json.string_of(object["error"]) or Json.string_of(object["message"]) else nil end
    return refuse("POST " .. path .. ": status " .. tostring(response.status) .. (if said ~= nil then ", " .. said else "" end))
  end
  local value, bad = JsonApi.value("github", "POST " .. path, response)
  if value == nil then return nil, bad end
  return JsonApi.object("github", "POST " .. path, value)
end

--- Returns the token from a `/login/oauth/access_token` reply `got`, stamped at `now` (Unix seconds).
local function token_of(got: Http.Reply, now: integer): (GithubDevice.Token) | (nil, Failure)
  local made, why = Oauth.tokens(got)
  if made == nil then return nil, Failure.within(why, "github") end
  local expires, refresh_expires = made.expires_in_seconds, made.refresh_expires_in_seconds
  return {
    token = made.access_token,
    refresh = made.refresh_token,
    expires_at = if expires ~= nil then now + expires else nil end,
    refresh_expires_at = if refresh_expires ~= nil then now + refresh_expires else nil end,
  }
end

local function now_s(): integer
  return Clock.now_ns() // Clock.seconds(1)
end

--- Starts the device flow for `client_id` and returns the codes to show and poll with.
function GithubDevice.start(client_id: string, opts: GithubDevice.Options): (GithubDevice.Code) | (nil, Failure)
  local got, why = post("/login/device/code", { client_id = client_id }, opts)
  if got == nil then return nil, why end
  local device, user = Json.string_of(got["device_code"]), Json.string_of(got["user_code"])
  local uri = Json.string_of(got["verification_uri"])
  if device == nil or user == nil or uri == nil then
    local err = Json.string_of(got["error"])
    return refuse("the device code reply has no codes" .. (if err ~= nil then ": " .. err else "" end))
  end
  return { device_code = device, user_code = user, verification_uri = uri,
    expires_in_seconds = Json.integer_of(got["expires_in"]) or 900, interval_seconds = Json.integer_of(got["interval"]) or 5 }
end

--- Polls once to check whether the person entered the code for `device_code`. Returns a token if they did, or an
--- empty result while waiting (with a new interval if GitHub asks to slow down). Fails if the code expired, the
--- person denied it, or the App has no device flow.
function GithubDevice.poll(client_id: string, device_code: string, opts: GithubDevice.Options, now?: integer):
    (GithubDevice.Poll) | (nil, Failure)
  local got, why = send_json("/login/oauth/access_token", { client_id = client_id, device_code = device_code,
    grant_type = "urn:ietf:params:oauth:grant-type:device_code" }, opts)
  if got == nil then return nil, why end
  local err = Oauth.error_of(got)
  if err == nil then
    local token, twhy = token_of(got, now or now_s())
    if token == nil then return nil, twhy end
    return { token = token }
  end
  if err == "authorization_pending" then return {} end
  if err == "slow_down" then
    local object = Json.decode_object(got.body)
    return { interval_seconds = if object ~= nil then Json.integer_of(object["interval"]) else nil end }
  end
  if err == "expired_token" then return refuse("the code expired: start again") end
  if err == "access_denied" then return refuse("the sign-in was cancelled") end
  if err == "device_flow_disabled" then
    return refuse("the App has no device flow: enable it in its settings")
  end
  return refuse("the token reply: " .. Oauth.refusal(err))
end

--- Exchanges `refresh` for a new token. A refresh token is single-use, so keep the new one.
function GithubDevice.refresh(client_id: string, refresh: string, opts: GithubDevice.Options, now?: integer):
    (GithubDevice.Token) | (nil, Failure)
  local got, why = send_json("/login/oauth/access_token", { client_id = client_id, refresh_token = refresh,
    grant_type = "refresh_token" }, opts)
  if got == nil then return nil, why end
  -- The code alone: GitHub's description may quote the refresh token.
  local err = Oauth.error_of(got)
  if err ~= nil then return refuse("the refresh: " .. Oauth.refusal(err)) end
  return token_of(got, now or now_s())
end

--- Converts `opts` for [`Github.api`].
local function on_api(opts: GithubDevice.Options): Github.Options
  return { timeout_ns = opts.timeout_ns, api = opts.api, request = opts.request, classical = opts.classical }
end

--- Returns the login of the person `token` acts for (for example, `octocat`).
function GithubDevice.login(token: string, opts: GithubDevice.Options): (string) | (nil, Failure)
  local object, why = Github.api("GET", "/user", token, on_api(opts))
  if object == nil then return nil, why end
  local login = Json.string_of(object["login"])
  if login == nil then return refuse("GET /user: the reply has no login") end
  return login
end

--- Returns all objects from the `field` array across every page of `path` (100 per page). Fails past 10 pages,
--- because a list cut short would read as if the items past the cut did not exist.
local function pages(path: string, field: string, token: string, opts: GithubDevice.Options):
    ({{string: Json.Value}}) | (nil, Failure)
  local out: mut {{string: Json.Value}} = {}
  for page = 1, 10 do
    local got, why = Github.api("GET", path .. "?per_page=100&page=" .. tostring(page), token, on_api(opts))
    if got == nil then return nil, why end
    local list = Json.array_of(got[field]) or {}
    for _, v in ipairs(list) do
      local object = Json.object_of(v)
      if object ~= nil then out[#out + 1] = object end
    end
    if #list < 100 then return out end
  end
  return refuse("GET " .. path .. ": more than 10 pages")
end

--- Returns the github.com URL where the person picks repositories for installation `found` on `owner`.
local function settings_of(owner: string, owner_type: string?, found: integer): string
  if owner_type == "Organization" then
    return "https://github.com/organizations/" .. owner .. "/settings/installations/" .. tostring(found)
  end
  return "https://github.com/settings/installations/" .. tostring(found)
end

--- Checks whether `token` reaches `owner/name`. `token` is a user token for the App whose install page is `install`
--- (`https://github.com/apps/<slug>/installations/new`). If the App is installed on the owner but not on the
--- repository, `fix` says where the user can add it. With `opts.add`, the call adds the repository to the user's
--- installation first if GitHub allows the user (an admin of it) to do so. Without `add`, the call only reads.
function GithubDevice.reach(token: string, owner: string, name: string, install: string, opts: GithubDevice.Options):
    (GithubDevice.Reach) | (nil, Failure)
  -- Each goes into a path and a URL: only what GitHub allows in a name, so neither can climb out of its place.
  for _, part in ipairs({ owner, name }) do
    if part:match("^[%w._-]+$") == nil or part == "." or part == ".." then
      return refuse("not a repository: " .. owner .. "/" .. name)
    end
  end
  local repo, repo_why = Github.api("GET", "/repos/" .. owner .. "/" .. name, token, on_api(opts))
  if repo == nil then return nil, repo_why end
  local repo_id = Json.integer_of(repo["id"])
  local owner_object = Json.object_of(repo["owner"]) or {}
  local owner_id, owner_type = Json.integer_of(owner_object["id"]), Json.string_of(owner_object["type"])
  if repo_id == nil or owner_id == nil then return refuse("the repository reply has no id") end
  local installs, why = pages("/user/installations", "installations", token, opts)
  if installs == nil then return nil, why end
  local found: integer? = nil
  local all = false
  for _, one in ipairs(installs) do
    local account = Json.object_of(one["account"]) or {}
    if Json.integer_of(account["id"]) == owner_id then
      found = Json.integer_of(one["id"])
      all = Json.string_of(one["repository_selection"]) == "all"
    end
  end
  if found == nil then
    return { state = "none", fix = install .. "/permissions?target_id=" .. tostring(owner_id) }
  end
  if all then return { state = "yes", installation = found } end
  local repos, repos_why = pages("/user/installations/" .. tostring(found) .. "/repositories", "repositories", token, opts)
  if repos == nil then return nil, repos_why end
  for _, one in ipairs(repos) do
    if Json.integer_of(one["id"]) == repo_id then return { state = "yes", installation = found } end
  end
  if opts.add ~= true then
    return { state = "account", installation = found, fix = settings_of(owner, owner_type, found) }
  end
  local added, _ = Github.api("PUT", "/user/installations/" .. tostring(found) .. "/repositories/" .. tostring(repo_id),
    token, on_api(opts), 204)
  if added ~= nil then return { state = "added", installation = found } end
  return { state = "account", installation = found, fix = settings_of(owner, owner_type, found) }
end

--- Returns true if `token` expires within `margin` seconds of `now`. Always returns false if `token` never expires.
function GithubDevice.stale(token: GithubDevice.Token, now?: integer, margin?: integer): boolean
  if token.expires_at == nil then return false end
  return token.expires_at <= 0 or token.expires_at - (margin or 300) <= (now or now_s())
end

--- Encodes `token` as one line of JSON for storage. [`GithubDevice.decode`] reads it back.
function GithubDevice.encode(token: GithubDevice.Token): string
  local object: mut {string: Json.Value} = { token = token.token }
  if token.refresh ~= nil then object["refresh"] = token.refresh end
  if token.expires_at ~= nil then object["expires_at"] = token.expires_at end
  if token.refresh_expires_at ~= nil then
    object["refresh_expires_at"] = token.refresh_expires_at
  end
  return assert(Json.encode(object))
end

--- Decodes a token written by [`GithubDevice.encode`], or returns nil if `text` is invalid.
function GithubDevice.decode(text: string): GithubDevice.Token?
  local object = Json.decode_object(text)
  if object == nil then return nil end
  local token = Json.string_of(object["token"])
  if token == nil or token == "" then return nil end
  return { token = token, refresh = Json.string_of(object["refresh"]), expires_at = Json.integer_of(object["expires_at"]),
    refresh_expires_at = Json.integer_of(object["refresh_expires_at"]) }
end

return GithubDevice
