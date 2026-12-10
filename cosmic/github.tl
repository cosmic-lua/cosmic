--- GitHub's REST API, as much of it as a program needs that pushes a
--- branch, opens a pull request, reads how it stands and comments on it.
--- A token is one of two kinds: a fine-grained personal token the
--- caller holds, or a GitHub App's installation token, which
--- [`Github.installation_token`] makes and narrows to one repository.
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

  --- A repository on github.com or a GitHub Enterprise host.
  record Repository
    --- The user or organization: `owner`.
    owner: string
    --- The repository's name, without `.git`.
    name: string
    --- Its HTTPS URL, to push to: `https://github.com/owner/name.git`.
    url: string
    --- The host it is on: `github.com`, or an Enterprise host.
    host: string
    --- Its host's API root: `https://api.github.com`, or
    --- `https://<host>/api/v3` on an Enterprise host. A call on it goes
    --- there unless [`cosmic.github.Options.api`] says otherwise.
    api: string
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

  --- A comment on an issue or a pull request's conversation.
  record Comment
    --- GitHub's id of it.
    id: integer
    --- Who wrote it: a login, `octocat`, or `app[bot]`; empty when
    --- GitHub names no one.
    author: string
    --- Its text, in Markdown.
    body: string
    --- When it was written, as GitHub writes it: `2026-11-28T20:00:00Z`.
    created_at: string
    --- Its place on the page.
    url: string
  end

  --- One check run on a commit: a CI job.
  record Check
    --- Its name: `test`.
    name: string
    --- `queued`, `in_progress` or `completed`.
    status: string
    --- Once completed: `success`, `failure`, `neutral`, `cancelled`,
    --- `skipped`, `timed_out` or `action_required`.
    conclusion?: string
  end

  --- How a pull request stands.
  record PullState
    --- Its number: 1 for `#1`.
    number: integer
    --- Its title.
    title: string
    --- `open` or `closed`.
    state: string
    --- Whether it is a draft.
    draft: boolean
    --- Whether it was merged.
    merged: boolean
    --- Whether it merges without a conflict; nil while GitHub works it out.
    mergeable?: boolean
    --- The branch with the changes.
    head: string
    --- The commit that branch is at.
    head_sha: string
    --- The branch it merges into.
    base: string
    --- Its page: `https://github.com/owner/name/pull/1`.
    url: string
    --- The check runs on its head commit, the first 100; nil when their
    --- request failed, as it does for a token without `checks: read`.
    checks?: {Check}
    --- Why `checks` is nil.
    checks_why?: string
  end
end

local API <const> = "https://api.github.com"

local refuse <const> = Failure.refuser("github")

--- The repository `url` names: `https://github.com/owner/name`, with or
--- without `.git` or a trailing slash, or an SSH remote of it,
--- `git@github.com:owner/name.git` or `ssh://git@github.com/owner/name`
--- (its `url` is the HTTPS one, which a push takes). A host named in
--- `enterprise` (`git.example.com`) is a GitHub Enterprise host, read
--- the same way. A URL with credentials in it, or on another host, is
--- refused.
function Github.repository(url: string, enterprise?: {string}): (Github.Repository) | (nil, Failure)
  -- An SSH remote's one `@` follows its user, git; any other is
  -- credentials, which no error names.
  local _, ats = url:gsub("@", "")
  if ats > 1 or (ats == 1 and url:find("^git@") == nil and url:find("^ssh://git@") == nil) then
    return refuse("a repository URL with credentials in it; send them as a token")
  end
  local host, path = url:match("^https://([^/@]+)/(.*)$")
  if host == nil then
    host, path = url:match("^ssh://git@([^/@:]+)/(.*)$")
  end
  if host == nil then
    host, path = url:match("^git@([^/@:]+):(.*)$")
  end
  if host ~= nil then host = host:lower() end
  -- A query or a fragment may hold a token: the message leaves them out.
  local shown = (url:gsub("[?#].*$", ""))
  local known = host == "github.com"
  for _, name in ipairs(enterprise or {}) do
    if host ~= nil and host:lower() == name:lower() then known = true end
  end
  local where = if enterprise ~= nil and #enterprise > 0 then "GitHub" else "github.com" end
  if host == nil or path == nil or not known then
    return refuse("not a " .. where .. " repository URL: " .. shown)
  end
  local owner, name = path:match("^([%w%-]+)/([%w%-_.]+)/*$")
  if owner == nil or name == nil then
    return refuse("not a " .. where .. " repository URL: " .. shown)
  end
  name = (name:gsub("%.git$", ""))
  if name == "" or name == "." or name == ".." then
    return refuse("not a " .. where .. " repository URL: " .. shown)
  end
  local api = if host == "github.com" then API else "https://" .. host .. "/api/v3" end
  return { owner = owner, name = name, url = "https://" .. host .. "/" .. owner .. "/" .. name .. ".git", host = host, api = api }
end

--- `opts` with the API root of `repo`'s host, unless it names its own.
local function on_host(opts: Github.Options, repo: Github.Repository): Github.Options
  if opts.api ~= nil or repo.api == API then return opts end
  return { timeout_ns = opts.timeout_ns, api = repo.api, request = opts.request }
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

local function repo_path(repo: Github.Repository): string
  return "/repos/" .. repo.owner .. "/" .. repo.name
end

--- What GitHub returned for `method` on `path`, any JSON value, or a
--- failure when its status is not `want`.
local function call_value(method: string, path: string, authorization: string, body: Json.Value?, want: integer,
                          opts: Github.Options): (Json.Value) | (nil, Failure)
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
  local value, bad = Json.decode(response.body)
  if value == nil then
    return refuse(method .. " " .. path .. ": the reply is not JSON: " .. tostring(bad))
  end
  return value
end

local function call(method: string, path: string, authorization: string, body: Json.Value?, want: integer,
                    opts: Github.Options): ({string: Json.Value}) | (nil, Failure)
  local value, trouble = call_value(method, path, authorization, body, want, opts)
  if value == nil then return nil, trouble end
  local object = Json.object_of(value)
  if object == nil then
    return refuse(method .. " " .. path .. ": the reply is not a JSON object")
  end
  return object
end

--- An installation token of `app` for `repo` alone, with `permissions`
--- (by default `contents` and `pull_requests` to write, what a push and
--- a pull request need). The App must be installed on the repository.
function Github.installation_token(app: Github.App, repo: Github.Repository, permissions?: {string:string},
                                   given: Github.Options): (Github.Token) | (nil, Failure)
  local opts = on_host(given, repo)
  local jwt, jtrouble = Github.app_jwt(app)
  if jwt == nil then return nil, jtrouble end
  local bearer = "Bearer " .. jwt
  local found, ftrouble = call("GET", repo_path(repo) .. "/installation", bearer, nil, 200, opts)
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
                            given: Github.Options): (Github.Pull) | (nil, Failure)
  local opts = on_host(given, repo)
  local request: mut {string: Json.Value} = { title = pull.title, head = pull.head, base = pull.base,
    draft = pull.draft == true }
  if pull.body ~= nil then request["body"] = pull.body end
  local made, trouble = call("POST", repo_path(repo) .. "/pulls", "Bearer " .. token, request, 201, opts)
  if made == nil then return nil, trouble end
  local number, url = Json.integer_of(made["number"]), Json.string_of(made["html_url"])
  if number == nil or url == nil then
    return refuse("the pull request reply has no number or html_url")
  end
  return { number = number, url = url }
end

--- A comment GitHub sent, or nil where it lacks a field.
local function comment_of(value: Json.Value): Github.Comment?
  local object = Json.object_of(value)
  if object == nil then return nil end
  local user = Json.object_of(object["user"]) or {}
  local id, body = Json.integer_of(object["id"]), Json.string_of(object["body"])
  local at, url = Json.string_of(object["created_at"]), Json.string_of(object["html_url"])
  if id == nil or body == nil or at == nil or url == nil then return nil end
  return { id = id, author = Json.string_of(user["login"]) or "", body = body, created_at = at, url = url }
end

--- Adds a comment with `body` to the conversation of issue or pull
--- request `number` of `repo`, and returns it as GitHub stored it.
function Github.comment(token: string, repo: Github.Repository, number: integer, body: string,
                        given: Github.Options): (Github.Comment) | (nil, Failure)
  local opts = on_host(given, repo)
  local made, trouble = call("POST", repo_path(repo) .. "/issues/" .. tostring(number) .. "/comments",
    "Bearer " .. token, { body = body }, 201, opts)
  if made == nil then return nil, trouble end
  local comment = comment_of(made)
  if comment == nil then
    return refuse("the comment reply lacks id, body, created_at or html_url")
  end
  return comment
end

--- The comments on the conversation of issue or pull request `number`
--- of `repo`, oldest first: the first 100.
-- TODO: follow the Link header past 100 once a caller needs a long conversation whole.
function Github.comments(token: string, repo: Github.Repository, number: integer,
                         given: Github.Options): ({Github.Comment}) | (nil, Failure)
  local opts = on_host(given, repo)
  local got, trouble = call_value("GET", repo_path(repo) .. "/issues/" .. tostring(number) .. "/comments?per_page=100",
    "Bearer " .. token, nil, 200, opts)
  if got == nil then return nil, trouble end
  local listed = Json.array_of(got)
  if listed == nil then return refuse("the comments reply is not a list") end
  local out: mut {Github.Comment} = {}
  for _, value in ipairs(listed) do
    local comment = comment_of(value)
    if comment == nil then return refuse("a comment lacks id, body, created_at or html_url") end
    out[#out + 1] = comment
  end
  return out
end

--- How pull request `number` of `repo` stands, and the check runs on
--- its head commit. It fails only when the pull request cannot be read.
function Github.pull_state(token: string, repo: Github.Repository, number: integer,
                           given: Github.Options): (Github.PullState) | (nil, Failure)
  local opts = on_host(given, repo)
  local got, trouble = call("GET", repo_path(repo) .. "/pulls/" .. tostring(number), "Bearer " .. token, nil, 200, opts)
  if got == nil then return nil, trouble end
  local head = Json.object_of(got["head"]) or {}
  local base = Json.object_of(got["base"]) or {}
  local title, state, url = Json.string_of(got["title"]), Json.string_of(got["state"]), Json.string_of(got["html_url"])
  local head_ref, head_sha, base_ref = Json.string_of(head["ref"]), Json.string_of(head["sha"]),
    Json.string_of(base["ref"])
  if title == nil or state == nil or url == nil or head_ref == nil or head_sha == nil or base_ref == nil then
    return refuse("the pull request reply lacks title, state, html_url, head or base")
  end
  local runs, rtrouble = call("GET", repo_path(repo) .. "/commits/" .. head_sha .. "/check-runs?per_page=100",
    "Bearer " .. token, nil, 200, opts)
  local checks: mut {Github.Check}? = nil
  local listed = if runs ~= nil then Json.array_of(runs["check_runs"]) else nil end
  if runs ~= nil and listed == nil then
    rtrouble = Failure.new("the check runs reply lacks check_runs")
  end
  if listed ~= nil then
    local found: mut {Github.Check} = {}
    for _, value in ipairs(listed) do
      local run = Json.object_of(value) or {}
      local name, status = Json.string_of(run["name"]), Json.string_of(run["status"])
      if name ~= nil and status ~= nil then
        found[#found + 1] = { name = name, status = status, conclusion = Json.string_of(run["conclusion"]) }
      end
    end
    checks = found
  end
  return {
    number = number, title = title, state = state, url = url, head = head_ref, head_sha = head_sha, base = base_ref,
    draft = Json.boolean_of(got["draft"]) == true, merged = Json.boolean_of(got["merged"]) == true,
    mergeable = Json.boolean_of(got["mergeable"]), checks = checks,
    checks_why = if checks == nil then tostring(rtrouble) else nil end,
  }
end

return Github
