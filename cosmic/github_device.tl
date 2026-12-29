--- GitHub's device flow for a program that acts as the person running it. The program shows a code, the person enters
--- it at github.com/login/device, and the program gets a user access token for a GitHub App or OAuth App.
--- [`Oauth.device_code`] has the flow for any other service. No client
--- secret is needed, so a client id can ship in the program. An expiring App token lasts 8 hours and its refresh
--- token lasts 6 months. Refreshing a device-flow token also takes no secret.
---
---     local opts = { timeout_ns = Clock.seconds(30) }
---     local code = assert(GithubDevice.start(client_id, opts))
---     print("enter " .. code.user_code .. " at " .. code.verification_uri)
---     local token = assert(GithubDevice.wait(client_id, code, opts))
---
--- No error includes a token or code. Errors show what GitHub returns, never what was sent.
--- @public

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Github = require("cosmic.github")
local Json = require("cosmic.json")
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
end

--- Where the device flow's endpoints are.
local WEB <const> = "https://github.com"
local TOKEN <const> = "/login/oauth/access_token"

local refuse <const> = Failure.refuser("github")

-- TODO: take strict post-quantum TLS here by default once github.com and api.github.com offer a hybrid ML-KEM key
-- exchange.
--- Returns the address of `path` on github.com (or `opts.web` in tests), and how to post there for `client_id`.
local function to_web(path: string, client_id: string, opts: GithubDevice.Options): string, Oauth.PostOptions
  return ((opts.web or WEB):gsub("/+$", "")) .. path, { client_id = client_id, timeout_ns = opts.timeout_ns,
    request = opts.request, classical = opts.classical ~= false }
end

local function now_s(): integer
  return Clock.now_ns() // Clock.seconds(1)
end

--- Returns `made` as a [`GithubDevice.Token`], granted at `now` (Unix seconds).
local function token_of(made: Oauth.Tokens, now: integer): GithubDevice.Token
  local expires, refresh_expires = made.expires_in_seconds, made.refresh_expires_in_seconds
  return {
    token = made.access_token,
    refresh = made.refresh_token,
    expires_at = if expires ~= nil then now + expires else nil end,
    refresh_expires_at = if refresh_expires ~= nil then now + refresh_expires else nil end,
  }
end

--- Starts the device flow for `client_id` and returns the codes to show and wait with.
function GithubDevice.start(client_id: string, opts: GithubDevice.Options): (Oauth.DeviceCode) | (nil, Failure)
  local url, how = to_web("/login/device/code", client_id, opts)
  return Oauth.device_code(url, {}, how)
end

--- Waits until the person has entered `code`, and returns the token. Fails, and calls `goes_on`, as
--- [`Oauth.device_tokens`] does.
function GithubDevice.wait(client_id: string, code: Oauth.DeviceCode, opts: GithubDevice.Options,
                           goes_on?: function(): (true) | (nil, Failure)): (GithubDevice.Token) | (nil, Failure)
  local url, how = to_web(TOKEN, client_id, opts)
  local made, why = Oauth.device_tokens(url, code, how, goes_on)
  if made == nil then return nil, why end
  return token_of(made, now_s())
end

--- Exchanges `refresh` for a new token. A refresh token is single-use, so keep the new one.
function GithubDevice.refresh(client_id: string, refresh: string, opts: GithubDevice.Options, now?: integer):
    (GithubDevice.Token) | (nil, Failure)
  local url, how = to_web(TOKEN, client_id, opts)
  local got, why = Oauth.post(url, { { name = "grant_type", value = "refresh_token" }, { name = "refresh_token", value = refresh } }, how)
  if got == nil then return nil, why end
  -- The code alone: GitHub's description may quote the refresh token.
  local err = Oauth.error_of(got)
  if err ~= nil then return refuse("the refresh: " .. Oauth.refusal(err)) end
  local made, bad = Oauth.tokens(got)
  if made == nil then return nil, bad end
  return token_of(made, now or now_s())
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
