--- GitHub's REST API, as much of it as a program that pushes a branch
--- and opens a pull request needs. A token is one of two kinds: a
--- fine-grained personal token the caller holds, or a GitHub App's
--- installation token, which [`Github.installation_token`] makes and
--- narrows to one repository.
---
---     local repo = assert(Github.repository("https://github.com/owner/name.git"))
---     local opts = { timeout_ns = Clock.seconds(30) }
---     local token = assert(Github.installation_token(app, repo, nil, opts))
---     -- push the branch to repo.url with Github.push_headers(token.token)
---     local pull = assert(Github.create_pull(token.token, repo, {
---       title = "Add the feature", head = "agent/feature", base = "main",
---     }, opts))
---     print(pull.url)
---
--- No error names a token: what GitHub answers is shown, and what was
--- sent is not; a transport error that holds one has it cut out.
--- @public

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Jose = require("cosmic.jose")
local Json = require("cosmic.json")
local Key = require("cosmic.key")

local record Github
  --- What sends a request: [`Http.request`] is one.
  type Request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Body) | (nil, Failure)

  --- What each call that reaches GitHub takes.
  record Options
    --- How long each request may take.
    timeout_ns: integer
    --- The API's root, an `https://` URL: `https://api.github.com` when
    --- nil.
    api?: string
    --- Sends a request: [`Http.request`] when nil. A test hands its own.
    request?: Request
  end

  --- A repository on github.com.
  record Repository
    --- The user or organization: `owner`.
    owner: string
    --- The repository's name, without `.git`.
    name: string
    --- Its HTTPS URL, to push to: `https://github.com/owner/name.git`.
    url: string
  end

  --- A GitHub App, as its settings page names it.
  record App
    --- The App's client ID (`Iv23...`) or its numeric App ID.
    id: string
    --- The App's private key, RSA, as GitHub makes it: [`Key.read`]
    --- reads the PEM GitHub gives.
    key: Key.Secret
  end

  --- An installation token and when it stops working.
  record Token
    --- The token, for [`Github.push_headers`] and [`Github.create_pull`].
    token: string
    --- As GitHub writes it: `2026-11-28T20:00:00Z`.
    expires_at: string
  end

  --- A pull request to open.
  record NewPull
    --- Its title.
    title: string
    --- The branch with the changes, on the same repository: `agent/x`.
    head: string
    --- The branch to merge into: `main`.
    base: string
    --- Its description, in Markdown.
    body?: string
    --- Whether it opens as a draft (false).
    draft?: boolean
  end

  --- A pull request GitHub opened.
  record Pull
    --- Its number: 1 for `#1`.
    number: integer
    --- Its page: `https://github.com/owner/name/pull/1`.
    url: string
  end
end

local API <const> = "https://api.github.com"

local function refuse(why: string): nil, Failure
  return nil, Failure.new("github: " .. why)
end

--- The repository `url` names: `https://github.com/owner/name`, with or
--- without `.git` or a trailing slash. A URL with credentials in it, or
--- on another host, is refused.
-- TODO: read SSH remotes and GitHub Enterprise hosts once an agent
-- pushes to one.
function Github.repository(url: string): (Github.Repository) | (nil, Failure)
  if url:find("@", 1, true) ~= nil then
    return refuse("a repository URL with credentials in it; send them as a token")
  end
  local owner, name = url:match("^https://github%.com/([%w%-]+)/([%w%-_.]+)/*$")
  if owner == nil or name == nil then return refuse("not a github.com repository URL: " .. url) end
  name = (name:gsub("%.git$", ""))
  if name == "" or name == "." or name == ".." then
    return refuse("not a github.com repository URL: " .. url)
  end
  return { owner = owner, name = name, url = "https://github.com/" .. owner .. "/" .. name .. ".git" }
end

--- The headers a git push to github.com sends with `token`.
function Github.push_headers(token: string): {string:string}
  return { Authorization = "Basic " .. Codec.base64("x-access-token:" .. token) }
end

--- A JWT (RS256) that proves the App to GitHub for nine minutes from
--- `now` (Unix seconds; the clock's when nil), within GitHub's ten. It
--- is backdated a minute, as GitHub asks, for a clock that runs behind
--- GitHub's. A key that is not RSA is refused: GitHub takes no other.
function Github.app_jwt(app: Github.App, now?: integer): (string) | (nil, Failure)
  if app.key.alg ~= "rsa" then
    return refuse("a GitHub App's key is RSA, and this one is " .. app.key.alg)
  end
  local at = now or Clock.now_ns() // Clock.seconds(1)
  return Jose.sign(app.key, { iat = at - 60, exp = at + 540, iss = app.id }, { typ = "JWT" })
end

--- What GitHub said of a request it refused: its `message` and each of
--- its `errors`.
local function said(response: Http.Body): string
  local object = Json.decode_object(response.body)
  if object == nil then return "status " .. tostring(response.status) end
  local parts: mut {string} = { tostring(Json.string_of(object["message"]) or "no message") }
  for _, e in ipairs(Json.array_of(object["errors"]) or {}) do
    local object_e = Json.object_of(e) or {}
    local message = Json.string_of(e) or Json.string_of(object_e["message"])
    if message ~= nil then
      parts[#parts + 1] = message
    else
      -- A validation error without a message: {"resource", "field", "code"}.
      local fields: mut {string} = {}
      for _, name in ipairs({ "resource", "field", "code" }) do
        local v = Json.string_of(object_e[name])
        if v ~= nil then fields[#fields + 1] = name .. " " .. v end
      end
      if #fields > 0 then parts[#parts + 1] = table.concat(fields, ", ") end
    end
  end
  return "status " .. tostring(response.status) .. ", " .. table.concat(parts, ": ")
end

--- `text` with each `secret` in it cut out.
local function scrub(text: string, secret: string): string
  local parts: mut {string} = {}
  local from = 1
  while true do
    local at, to = text:find(secret, from, true)
    if at == nil or to == nil then break end
    parts[#parts + 1] = text:sub(from, at - 1) .. "<token>"
    from = to + 1
  end
  parts[#parts + 1] = text:sub(from)
  return table.concat(parts)
end

local function call(method: string, path: string, authorization: string, body: Json.Value?, want: integer,
                    opts: Github.Options): ({string: Json.Value}) | (nil, Failure)
  local send: Github.Request = opts.request or Http.request
  local headers: mut {string:string} = {
    Authorization = authorization,
    Accept = "application/vnd.github+json",
    ["X-GitHub-Api-Version"] = "2022-11-28",
    ["User-Agent"] = "cosmic",
  }
  local text: string? = nil
  if body ~= nil then
    local encoded, etrouble = Json.encode(body)
    if encoded == nil then return nil, etrouble end
    text = encoded
    headers["Content-Type"] = "application/json"
  end
  local how: Http.RequestOptions = { headers = headers, timeout_ns = opts.timeout_ns, body = text, follow = false }
  local root = ((opts.api or API):gsub("/+$", ""))
  local response, trouble = send(method, root .. path, how)
  if response == nil then
    local secret = authorization:match("^%S+ (.+)$") or authorization
    return refuse(method .. " " .. path .. ": " .. scrub(tostring(trouble), secret))
  end
  if response.status ~= want then return refuse(method .. " " .. path .. ": " .. said(response)) end
  local object = Json.decode_object(response.body)
  if object == nil then
    return refuse(method .. " " .. path .. ": the reply is not a JSON object")
  end
  return object
end

--- An installation token of `app` for `repo` alone, with `permissions`
--- (by default `contents` and `pull_requests` to write, what a push and
--- a pull request need). The App must be installed on the repository.
function Github.installation_token(app: Github.App, repo: Github.Repository, permissions?: {string:string},
                                   opts: Github.Options): (Github.Token) | (nil, Failure)
  local jwt, jtrouble = Github.app_jwt(app)
  if jwt == nil then return nil, jtrouble end
  local bearer = "Bearer " .. jwt
  local found, ftrouble = call("GET", "/repos/" .. repo.owner .. "/" .. repo.name .. "/installation", bearer, nil,
    200, opts)
  if found == nil then return nil, ftrouble end
  local id = Json.integer_of(found["id"])
  if id == nil then
    return refuse("the installation of " .. repo.owner .. "/" .. repo.name .. " has no id")
  end
  local grant: mut {string: Json.Value} = {}
  for k, v in pairs(permissions or { contents = "write", pull_requests = "write" }) do
    grant[k] = v
  end
  local made, mtrouble = call("POST", "/app/installations/" .. tostring(id) .. "/access_tokens", bearer, {
    repositories = Json.array({ repo.name }), permissions = grant,
  }, 201, opts)
  if made == nil then return nil, mtrouble end
  local token, expires_at = Json.string_of(made["token"]), Json.string_of(made["expires_at"])
  if token == nil or expires_at == nil then
    return refuse("the installation token reply has no token")
  end
  return { token = token, expires_at = expires_at }
end

--- Opens the pull request `pull` on `repo`, with `token` (fine-grained
--- or an installation's). GitHub refuses one whose head already has an
--- open pull request; the error says so.
function Github.create_pull(token: string, repo: Github.Repository, pull: Github.NewPull,
                            opts: Github.Options): (Github.Pull) | (nil, Failure)
  local request: mut {string: Json.Value} = { title = pull.title, head = pull.head, base = pull.base,
    draft = pull.draft == true }
  if pull.body ~= nil then request["body"] = pull.body end
  local made, trouble = call("POST", "/repos/" .. repo.owner .. "/" .. repo.name .. "/pulls", "Bearer " .. token,
    request, 201, opts)
  if made == nil then return nil, trouble end
  local number, url = Json.integer_of(made["number"]), Json.string_of(made["html_url"])
  if number == nil or url == nil then
    return refuse("the pull request reply has no number or html_url")
  end
  return { number = number, url = url }
end

return Github
