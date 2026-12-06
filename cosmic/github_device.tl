--- GitHub's device flow, for a program that acts as the person who runs it: it shows a code, the person enters it
--- at github.com/login/device, and the program gets a user access token of a GitHub App (or an OAuth App). No
--- client secret is needed, so a client id may ship in the program. A token of an App that expires lasts 8 hours,
--- and its refresh token, 6 months; a refresh of a token made by the device flow takes no secret either.
---
---     local opts = { timeout_ns = Clock.seconds(30) }
---     local code = assert(GithubDevice.start(client_id, opts))
---     print("enter " .. code.user_code .. " at " .. code.verification_uri)
---     local token: GithubDevice.Token
---     while token == nil do
---       Clock.sleep(Clock.seconds(code.interval))
---       local got = assert(GithubDevice.poll(client_id, code.device_code, opts))
---       if got.token ~= nil then token = got.token end
---       if got.interval ~= nil then code.interval = got.interval end
---     end
---
--- No error names a token or a code: what GitHub answers is shown, and what was sent is not.
--- @public

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local type Github = require("cosmic.github")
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
    expires_in: integer
    --- The fewest seconds between two polls (5): longer once GitHub asks to slow down.
    mut interval: integer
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
    --- "yes" (the App is installed on it), "added" (it was not, and was just added: `add` only), "account" (the App
    --- is installed on its owner, but not on it: what reach answers without `add`, or where GitHub refused the add)
    --- or "none" (not installed on its owner).
    state: string
    --- The installation on its owner, where there is one.
    installation?: integer
    --- Where the person fixes it on github.com: the installation's settings, or the App's install page with the owner
    --- chosen. Nil where state is "yes" or "added".
    fix?: string
  end

  --- What a poll gives: a token once the person entered the code, else nothing yet, with a longer interval where
  --- GitHub asked to slow down.
  record Poll
    --- The token, once the person entered the code.
    token?: Token
    --- The new interval in seconds, where GitHub asked for one.
    interval?: integer
  end
end

--- Where the device flow's endpoints are.
local WEB <const> = "https://github.com"

local refuse <const> = Failure.refuser("github")

--- POSTs `body` as JSON to `path` of github.com (or `opts.web`, for a test): the reply, whatever its status.
local function send_json(path: string, body: {string: Json.Value}, opts: GithubDevice.Options): (Http.Body) | (nil, Failure)
  local send: Github.Request = opts.request or Http.request
  local text, etrouble = Json.encode(body)
  if text == nil then return nil, etrouble end
  local how: Http.RequestOptions = { timeout_ns = opts.timeout_ns, body = text, follow = false, headers = {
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
  local object = Json.decode_object(response.body)
  if response.status ~= 200 then
    local said = if object ~= nil then Json.string_of(object["error"]) or Json.string_of(object["message"]) else nil end
    return refuse("POST " .. path .. ": status " .. tostring(response.status) .. (if said ~= nil then ", " .. said else "" end))
  end
  if object == nil then return refuse("POST " .. path .. ": the reply is not a JSON object") end
  return object
end

--- The token a reply `got` of `/login/oauth/access_token` grants, made at `now` (Unix seconds).
local function token_of(got: Http.Body, now: integer): (GithubDevice.Token) | (nil, Failure)
  local made, why = Oauth.tokens(got)
  if made == nil then return nil, Failure.within(why, "github") end
  local expires, refresh_expires = made.expires_in, made.refresh_expires_in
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

--- Starts the device flow for the App whose client id is `client_id`: the codes to show and poll with.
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
    expires_in = Json.integer_of(got["expires_in"]) or 900, interval = Json.integer_of(got["interval"]) or 5 }
end

--- Asks once whether the person entered the code of `device_code`: a token where they did, nothing yet where they
--- did not (with a new interval where GitHub asked to slow down), or why not: the code expired, the person denied
--- it, or the App has no device flow.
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
    return { interval = if object ~= nil then Json.integer_of(object["interval"]) else nil end }
  end
  if err == "expired_token" then return refuse("the code expired: start again") end
  if err == "access_denied" then return refuse("the sign-in was cancelled") end
  if err == "device_flow_disabled" then
    return refuse("the App has no device flow: enable it in its settings")
  end
  return refuse("the token reply: " .. Oauth.refusal(err))
end

--- A new token in place of the one `refresh` came with. A refresh token is used once: keep the new one.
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

--- The login of the person `token` acts for: `octocat`.
function GithubDevice.login(token: string, opts: GithubDevice.Options): (string) | (nil, Failure)
  local send: Github.Request = opts.request or Http.request
  local root = ((opts.api or "https://api.github.com"):gsub("/+$", ""))
  local response, trouble = send("GET", root .. "/user", { timeout_ns = opts.timeout_ns, follow = false, headers = {
    Authorization = "Bearer " .. token, Accept = "application/vnd.github+json", ["User-Agent"] = "cosmic" } })
  if response == nil then
    local text = tostring(trouble)
    local at, to = text:find(token, 1, true)
    if at ~= nil and to ~= nil then text = text:sub(1, at - 1) .. "<token>" .. text:sub(to + 1) end
    return refuse("GET /user: " .. text)
  end
  if response.status ~= 200 then
    return refuse("GET /user: status " .. tostring(response.status))
  end
  local object = Json.decode_object(response.body)
  local login = if object ~= nil then Json.string_of(object["login"]) else nil end
  if login == nil then return refuse("GET /user: the reply has no login") end
  return login
end

--- Sends `method` to `path` of the API with `token`: the reply's JSON object, or nil and why. `want` is the status taken (200).
local function api(method: string, path: string, token: string, opts: GithubDevice.Options, want?: integer):
    ({string: Json.Value}) | (nil, Failure)
  local send: Github.Request = opts.request or Http.request
  local root = ((opts.api or "https://api.github.com"):gsub("/+$", ""))
  local response, trouble = send(method, root .. path, { timeout_ns = opts.timeout_ns, follow = false, headers = {
    Authorization = "Bearer " .. token, Accept = "application/vnd.github+json", ["User-Agent"] = "cosmic",
    ["X-GitHub-Api-Version"] = "2022-11-28" } })
  if response == nil then
    local text = tostring(trouble)
    local at, to = text:find(token, 1, true)
    if at ~= nil and to ~= nil then text = text:sub(1, at - 1) .. "<token>" .. text:sub(to + 1) end
    return refuse(method .. " " .. path .. ": " .. text)
  end
  if response.status ~= (want or 200) then
    return refuse(method .. " " .. path .. ": status " .. tostring(response.status))
  end
  if response.status == 204 then return {} end
  local object = Json.decode_object(response.body)
  if object == nil then
    return refuse(method .. " " .. path .. ": the reply is not a JSON object")
  end
  return object
end

--- Each object of the array `field` of every page of `path` (100 a page), or a failure past 10 pages: a list cut
--- short would read as one without what was cut.
local function pages(path: string, field: string, token: string, opts: GithubDevice.Options):
    ({{string: Json.Value}}) | (nil, Failure)
  local out: mut {{string: Json.Value}} = {}
  for page = 1, 10 do
    local got, why = api("GET", path .. "?per_page=100&page=" .. tostring(page), token, opts)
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

--- Where on github.com the person picks the repositories of the installation `found` on `owner`.
local function settings_of(owner: string, owner_type: string?, found: integer): string
  if owner_type == "Organization" then
    return "https://github.com/organizations/" .. owner .. "/settings/installations/" .. tostring(found)
  end
  return "https://github.com/settings/installations/" .. tostring(found)
end

--- Whether `token`, a user token of the App whose install page is `install`
--- (`https://github.com/apps/<slug>/installations/new`), reaches `owner/name`. Where the App is installed on the
--- owner but not on the repository, `fix` says where the person adds it; with `opts.add`, it is added first where
--- GitHub lets the person (an admin of it) do so, a change to their installation. Without `add` it only reads.
function GithubDevice.reach(token: string, owner: string, name: string, install: string, opts: GithubDevice.Options):
    (GithubDevice.Reach) | (nil, Failure)
  -- Each goes into a path and a URL: only what GitHub allows in a name, so neither can climb out of its place.
  for _, part in ipairs({ owner, name }) do
    if part:match("^[%w._-]+$") == nil or part == "." or part == ".." then
      return refuse("not a repository: " .. owner .. "/" .. name)
    end
  end
  local repo, repo_why = api("GET", "/repos/" .. owner .. "/" .. name, token, opts)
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
  local added, _ = api("PUT", "/user/installations/" .. tostring(found) .. "/repositories/" .. tostring(repo_id), token,
    opts, 204)
  if added ~= nil then return { state = "added", installation = found } end
  return { state = "account", installation = found, fix = settings_of(owner, owner_type, found) }
end

--- Whether `token` stops working within `margin` seconds of `now`: one that never expires never does.
function GithubDevice.stale(token: GithubDevice.Token, now?: integer, margin?: integer): boolean
  if token.expires_at == nil then return false end
  return token.expires_at - (margin or 300) <= (now or now_s())
end

--- `token` as one line of JSON, to keep; [`GithubDevice.decode`] reads it back.
function GithubDevice.encode(token: GithubDevice.Token): string
  local object: mut {string: Json.Value} = { token = token.token }
  if token.refresh ~= nil then object["refresh"] = token.refresh end
  if token.expires_at ~= nil then object["expires_at"] = token.expires_at end
  if token.refresh_expires_at ~= nil then
    object["refresh_expires_at"] = token.refresh_expires_at
  end
  return assert(Json.encode(object))
end

--- The token [`GithubDevice.encode`] wrote, or nil where `text` is none.
function GithubDevice.decode(text: string): GithubDevice.Token?
  local object = Json.decode_object(text)
  if object == nil then return nil end
  local token = Json.string_of(object["token"])
  if token == nil or token == "" then return nil end
  return { token = token, refresh = Json.string_of(object["refresh"]), expires_at = Json.integer_of(object["expires_at"]),
    refresh_expires_at = Json.integer_of(object["refresh_expires_at"]) }
end

return GithubDevice
