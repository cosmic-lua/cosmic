--- GitHub's REST API, as much of it as a program needs that pushes a
--- branch, opens a pull request, reads how it stands and comments on it,
--- or reads, makes and publishes a repository's releases and their
--- assets.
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
--- A release's asset is fetched by its API URL with the token, and the
--- redirect GitHub answers with is followed to its blob store without it:
---
---     local release = assert(Github.latest_release(token, repo, opts))
---     for _, asset in ipairs(release.assets) do
---       if asset.name == "tool" then
---         assert(Github.download_asset(token, repo, asset, "o/tool", opts, sums["tool"]))
---       end
---     end
---
--- A release is published as a draft first, its assets uploaded to it,
--- and then made public, so no one sees it half made:
---
---     local draft = assert(Github.create_release(token, repo, { tag = "v1.2.0", target = commit, draft = true }, opts))
---     assert(Github.upload_asset(token, repo, draft, "tool", assert(Fs.read("o/tool")), opts))
---     assert(Github.publish_release(token, repo, draft, opts))
---
--- No error names a token: what GitHub answers is shown, and what was
--- sent is not; a transport error that holds one has it cut out. A read
--- of a public repository may take `""` for the token: it is sent with no
--- Authorization, against GitHub's lower limit of requests for those.
--- @public

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Jose = require("cosmic.jose")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Url = require("cosmic.url")

local record Github
  --- What sends a request: [`Http.request`] is one.
  type Request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Body) | (nil, Failure)
  --- What downloads a file: [`Http.download`] is one.
  type Download = function(url: string, path: string, opts: Http.DownloadOptions): (true) | (nil, Failure)

  --- What each call that reaches GitHub takes.
  record Options
    --- How long each request may take.
    timeout_ns: integer
    --- The API's root, an `https://` URL: `https://api.github.com` when
    --- nil.
    api?: string
    --- Sends a request: [`Http.request`] when nil. A test hands its own.
    request?: Request
    --- Downloads an asset: [`Http.download`] when nil. A test hands its own.
    download?: Download
    --- Whether each request takes a classical key exchange too
    --- ([`Http.Options.classical`]): true when nil, since GitHub's hosts
    --- offer no hybrid ML-KEM one, so the token and what is read rest on a
    --- classical key exchange. This holds for every call of this module.
    --- False fails at api.github.com until it offers one.
    classical?: boolean
    --- The most bytes of an API reply read, past which the call fails:
    --- 8 MiB when nil. A page of 100 long comments or check runs, or a
    --- large blob, may need more. An asset's bytes take their own.
    max_bytes?: integer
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

  --- One file of a release.
  record Asset
    --- GitHub's id of it.
    id: integer
    --- Its file name: `cosmic`, `SHA256SUMS`.
    name: string
    --- Its address on the API. [`Github.download_asset`] asks for the
    --- one its id makes on the repository's API, not this.
    api_url: string
    --- Where a browser downloads it:
    --- `https://github.com/owner/name/releases/download/<tag>/<name>`.
    download_url: string
    --- Its size in bytes.
    size: integer
    --- `uploaded`, or `open` for an upload that has not finished, which
    --- [`Github.download_asset`] refuses.
    state: string
    --- Its media type, as it was uploaded: `application/octet-stream`.
    content_type: string
  end

  --- A release of a repository.
  record Release
    --- GitHub's id of it.
    id: integer
    --- The tag it is of: `v1.2.0`.
    tag: string
    --- Its title; empty when it has none.
    name: string
    --- Whether it is a draft, which only a token that may push sees.
    draft: boolean
    --- Whether it is marked a prerelease.
    prerelease: boolean
    --- The branch or commit GitHub makes the tag at when the tag does not
    --- exist yet (`target_commitish`); empty when GitHub names none.
    target: string
    --- When it was published, as GitHub writes it:
    --- `2026-11-28T20:00:00Z`; nil for a draft.
    published_at?: string
    --- Its page: `https://github.com/owner/name/releases/tag/v1.2.0`;
    --- empty when GitHub names none.
    url: string
    --- Where its assets are uploaded, as a template GitHub gives:
    --- `https://uploads.github.com/repos/owner/name/releases/1/assets{?name,label}`;
    --- empty when GitHub names none.
    upload_url: string
    --- Its files, as GitHub lists them with it.
    assets: {Asset}
  end

  --- A release to make.
  record NewRelease
    --- The tag it is of: `v1.2.0`. GitHub makes it at `target` when it
    --- does not exist yet.
    tag: string
    --- The branch or commit to make the tag at; the default branch when nil.
    target?: string
    --- Its title; the tag when nil.
    name?: string
    --- Its description, in Markdown.
    body?: string
    --- Whether it is made as a draft (false), seen only by those who may
    --- push, until [`Github.publish_release`].
    draft?: boolean
    --- Whether it is marked a prerelease (false).
    prerelease?: boolean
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
  return { timeout_ns = opts.timeout_ns, api = repo.api, request = opts.request, download = opts.download,
    classical = opts.classical, max_bytes = opts.max_bytes }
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

--- The headers of a request to the API with `authorization` (none when
--- nil), asking for `accept`.
local function api_headers(authorization: string?, accept: string): mut {string:string}
  local headers: mut {string:string} = {
    Accept = accept,
    ["X-GitHub-Api-Version"] = "2022-11-28",
    ["User-Agent"] = "cosmic",
  }
  if authorization ~= nil then headers["Authorization"] = authorization end
  return headers
end

--- The Authorization of a request with `token`: none for `""`.
local function bearer(token: string): string?
  if token == "" then return nil end
  return "Bearer " .. token
end

--- `why`, a transport's error, with `authorization`'s credential cut out.
local function scrubbed(why: Failure, authorization: string?): string
  if authorization == nil then return tostring(why) end
  local secret = authorization:match("^%S+ (.+)$") or authorization
  return scrub(tostring(why), secret)
end

--- A refusal of `label` (`GET /repos/o/n`) for `response`'s status,
--- its code that status, so a caller can tell a 404 from a 403.
local function refused(label: string, response: Http.Body): (nil, Failure)
  return nil, Failure.coded("github: " .. label .. ": " .. said(response), response.status)
end

--- The most bytes of an API reply read where `Options.max_bytes` is nil.
local API_MOST <const> = 8 * 1024 * 1024

-- TODO: take strict post-quantum TLS with GitHub by default once api.github.com and its asset hosts offer a hybrid
-- ML-KEM key exchange.
--- How GitHub answered `method` on `url`, with `text` as the body of
--- type `content_type`: any status. Never follows a redirect, so the
--- token goes to `url`'s origin alone. `label` names it in an error.
local function send_bytes(method: string, url: string, label: string, authorization: string?, text: string?,
                          content_type: string, opts: Github.Options): (Http.Body) | (nil, Failure)
  local request: Github.Request = opts.request or Http.request
  local headers: mut {string:string} = api_headers(authorization, "application/vnd.github+json")
  if text ~= nil then headers["Content-Type"] = content_type end
  local how: Http.RequestOptions = { headers = headers, timeout_ns = opts.timeout_ns, body = text, follow = false,
    classical = opts.classical ~= false, max_bytes = opts.max_bytes or API_MOST }
  local response, trouble = request(method, url, how)
  if response == nil then
    return refuse(method .. " " .. label .. ": " .. scrubbed(assert(trouble), authorization))
  end
  return response
end

--- How GitHub answered `method` on `path` under the API's root, with
--- `body` as JSON: any status. Never follows a redirect.
local function send(method: string, path: string, authorization: string?, body: Json.Value?,
                    opts: Github.Options): (Http.Body) | (nil, Failure)
  local text: string? = nil
  if body ~= nil then
    local encoded, etrouble = Json.encode(body)
    if encoded == nil then return nil, etrouble end
    text = encoded
  end
  local root = ((opts.api or API):gsub("/+$", ""))
  return send_bytes(method, root .. path, path, authorization, text, "application/json", opts)
end

--- What GitHub returned for `method` on `path`, any JSON value, or a
--- failure when its status is not `want`.
local function call_value(method: string, path: string, authorization: string?, body: Json.Value?, want: integer,
                          opts: Github.Options): (Json.Value) | (nil, Failure)
  local response, trouble = send(method, path, authorization, body, opts)
  if response == nil then return nil, trouble end
  if response.status ~= want then return refused(method .. " " .. path, response) end
  local value, bad = Json.decode(response.body)
  if value == nil then
    return refuse(method .. " " .. path .. ": the reply is not JSON: " .. tostring(bad))
  end
  return value
end

local function call(method: string, path: string, authorization: string?, body: Json.Value?, want: integer,
                    opts: Github.Options): ({string: Json.Value}) | (nil, Failure)
  if want == 204 then
    local response, trouble = send(method, path, authorization, body, opts)
    if response == nil then return nil, trouble end
    if response.status ~= 204 then return refused(method .. " " .. path, response) end
    return {}
  end
  local value, trouble = call_value(method, path, authorization, body, want, opts)
  if value == nil then return nil, trouble end
  local object = Json.object_of(value)
  if object == nil then
    return refuse(method .. " " .. path .. ": the reply is not a JSON object")
  end
  return object
end

--- Whether `path` has a `.` or `..` segment before its query, which
--- curl takes out, so that it would reach another path than it names.
local function dotted(path: string): boolean
  local before_query = path:match("^[^?#]*") or ""
  for segment in (before_query .. "/"):gmatch("([^/]*)/") do
    local plain = segment:lower():gsub("%%2e", ".")
    if plain == "." or plain == ".." then return true end
  end
  return false
end

--- Sends `method` to `path` under the API's root (`/user`) with `token`
--- (none for `""`): the reply's JSON object, `{}` where `want` is 204.
--- A status but `want` (200) fails, the failure's `code` the status. A
--- path that does not start with `/`, or has a `.` or `..` segment, fails.
function Github.api(method: string, path: string, token: string, opts: Github.Options,
                    want?: integer): ({string: Json.Value}) | (nil, Failure)
  if path:sub(1, 1) ~= "/" or dotted(path) then
    return refuse("a path under the API's root, not " .. path)
  end
  return call(method, path, bearer(token), nil, want or 200, opts)
end

--- An installation token of `app` for `repo` alone, with `permissions`
--- (by default `contents` and `pull_requests` to write, what a push and
--- a pull request need). The App must be installed on the repository.
function Github.installation_token(app: Github.App, repo: Github.Repository, permissions?: {string:string},
                                   given: Github.Options): (Github.Token) | (nil, Failure)
  local opts = on_host(given, repo)
  local jwt, jtrouble = Github.app_jwt(app)
  if jwt == nil then return nil, jtrouble end
  local as_app = "Bearer " .. jwt
  local found, ftrouble = call("GET", repo_path(repo) .. "/installation", as_app, nil, 200, opts)
  if found == nil then return nil, ftrouble end
  local id = Json.integer_of(found["id"])
  if id == nil then
    return refuse("the installation of " .. repo.owner .. "/" .. repo.name .. " has no id")
  end
  local grant: mut {string: Json.Value} = {}
  for k, v in pairs(permissions or { contents = "write", pull_requests = "write" }) do
    grant[k] = v
  end
  local made, mtrouble = call("POST", "/app/installations/" .. tostring(id) .. "/access_tokens", as_app, {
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

--- What GitHub answered for a GET of `path` of `repo` (relative to it:
--- `git/matching-refs/tags`, `commits?sha=main`), with `token`: any
--- JSON value. A status but 200 fails, the failure's `code` the status,
--- and so does a reply past `max_bytes` (8 MiB): a large blob needs more.
function Github.get(token: string, repo: Github.Repository, path: string,
                    given: Github.Options): (Json.Value) | (nil, Failure)
  if path:sub(1, 1) == "/" or dotted(path) then
    return refuse("a path under the repository, not " .. path)
  end
  return call_value("GET", repo_path(repo) .. "/" .. path, bearer(token), nil, 200, on_host(given, repo))
end

--- The asset GitHub sent, or nil and the field it lacks.
local function asset_of(value: Json.Value): Github.Asset?, string
  local object = Json.object_of(value)
  if object == nil then return nil, "an asset is not an object" end
  local id, name = Json.integer_of(object["id"]), Json.string_of(object["name"])
  if id == nil or name == nil then return nil, "an asset lacks id or name" end
  return { id = id, name = name, api_url = Json.string_of(object["url"]) or "",
    download_url = Json.string_of(object["browser_download_url"]) or "", size = Json.integer_of(object["size"]) or 0,
    state = Json.string_of(object["state"]) or "", content_type = Json.string_of(object["content_type"]) or "" }, ""
end

--- The release GitHub sent, or nil and the field it lacks.
local function release_of(value: Json.Value): Github.Release?, string
  local object = Json.object_of(value)
  if object == nil then return nil, "the release reply is not an object" end
  local id, tag, listed = Json.integer_of(object["id"]), Json.string_of(object["tag_name"]),
    Json.array_of(object["assets"])
  if id == nil or tag == nil or listed == nil then
    return nil, "the release reply lacks id, tag_name or assets"
  end
  local assets: mut {Github.Asset} = {}
  for _, one in ipairs(listed) do
    local asset, why = asset_of(one)
    if asset == nil then return nil, why end
    assets[#assets + 1] = asset
  end
  return {
    id = id, tag = tag, name = Json.string_of(object["name"]) or "",
    draft = Json.boolean_of(object["draft"]) == true, prerelease = Json.boolean_of(object["prerelease"]) == true,
    target = Json.string_of(object["target_commitish"]) or "", published_at = Json.string_of(object["published_at"]),
    url = Json.string_of(object["html_url"]) or "", upload_url = Json.string_of(object["upload_url"]) or "",
    assets = assets,
  }, ""
end

--- The release `path` of `repo` names, or false where GitHub answers 404.
local function release_at(token: string, repo: Github.Repository, path: string,
                          opts: Github.Options): (Github.Release | false) | (nil, Failure)
  local label = "GET " .. repo_path(repo) .. path
  local response, trouble = send("GET", repo_path(repo) .. path, bearer(token), nil, opts)
  if response == nil then return nil, trouble end
  if response.status == 404 then return false end
  if response.status ~= 200 then return refused(label, response) end
  local value, bad = Json.decode(response.body)
  if value == nil then return refuse(label .. ": the reply is not JSON: " .. tostring(bad)) end
  local release, why = release_of(value)
  if release == nil then return refuse(label .. ": " .. why) end
  return release
end

--- The latest release of `repo`: the newest published one that is not
--- a prerelease or a draft, unless one was made the latest by hand. A
--- repository with none fails, its `code` 404.
function Github.latest_release(token: string, repo: Github.Repository,
                               given: Github.Options): (Github.Release) | (nil, Failure)
  local found, trouble = release_at(token, repo, "/releases/latest", on_host(given, repo))
  if found == nil then return nil, trouble end
  if found == false then
    return nil, Failure.coded("github: " .. repo.owner .. "/" .. repo.name .. " has no latest release", 404)
  end
  return found
end

--- The release of `tag` on `repo`, or false where it has none. A draft
--- is not found by its tag: GitHub answers 404 for one, as for a tag
--- with no release. An empty tag, `.` or `..` is refused.
function Github.release_by_tag(token: string, repo: Github.Repository, tag: string,
                               given: Github.Options): (Github.Release | false) | (nil, Failure)
  if tag == "" or tag == "." or tag == ".." then return refuse("not a tag: '" .. tag .. "'") end
  return release_at(token, repo, "/releases/tags/" .. Url.escape(tag), on_host(given, repo))
end

--- The API's URL of `asset` of `repo`, made from its id: never the URL
--- the reply named, so the token goes to the API's own origin alone.
local function asset_url(repo: Github.Repository, asset: Github.Asset, opts: Github.Options): string
  local root = ((opts.api or API):gsub("/+$", ""))
  return root .. repo_path(repo) .. "/releases/assets/" .. tostring(asset.id)
end

--- The options of asking for an asset's bytes with `authorization`: the
--- API's one redirect followed, to https only. [`Http`] drops the
--- Authorization on a redirect to another origin, which GitHub's blob
--- store is, so the token never reaches it.
local function asking_bytes(authorization: string?, opts: Github.Options): Http.RequestOptions
  return { headers = api_headers(authorization, "application/octet-stream"), timeout_ns = opts.timeout_ns,
    follow = true, max_redirects = 1, redirect_protocols = { "https" }, classical = opts.classical ~= false }
end

--- Downloads `asset` of `repo` to `path`, with `token` (`""` for a
--- public repository's). It is asked for at its API URL, made from its
--- id, with the token; GitHub's redirect to its blob store is followed
--- once, to https only, without the token. The file appears whole at
--- `path` or not at all ([`Http.download`]), its SHA-256 checked against
--- `sha256` (hex) where it is given: a mismatch fails, of kind
--- "mismatch". A status but 2xx fails, its `code` the status.
function Github.download_asset(token: string, repo: Github.Repository, asset: Github.Asset, path: string,
                               given: Github.Options, sha256?: string): (true) | (nil, Failure)
  if asset.state == "open" then
    return refuse(asset.name .. ": its upload has not finished")
  end
  local opts = on_host(given, repo)
  local authorization = bearer(token)
  local how = asking_bytes(authorization, opts)
  local download_opts: Http.DownloadOptions = { headers = how.headers, timeout_ns = how.timeout_ns, follow = how.follow,
    max_redirects = how.max_redirects, redirect_protocols = how.redirect_protocols, classical = how.classical,
    digests = if sha256 ~= nil then { ["sha256"] = sha256 } else nil end }
  local download: Github.Download = opts.download or Http.download
  local url = asset_url(repo, asset, opts)
  local done, trouble = download(url, path, download_opts)
  if done then return true end
  local failure = assert(trouble)
  if failure.kind == "mismatch" then
    return nil, Failure.mismatch("github: " .. asset.name .. ": " .. failure.message, path)
  end
  local label = "GET " .. repo_path(repo) .. "/releases/assets/" .. tostring(asset.id) .. " (" .. asset.name .. ")"
  local status = failure.code
  if failure.kind == "library" and status ~= nil then
    return nil, Failure.coded("github: " .. label .. ": HTTP " .. tostring(status), status)
  end
  return refuse(label .. ": " .. scrubbed(failure, authorization))
end

--- The most bytes [`Github.asset_bytes`] reads when not told: 1 MiB.
local SMALL <const> = 1024 * 1024

--- The bytes of `asset` of `repo`, a small one (checksums, a
--- signature), asked for as [`Github.download_asset`] asks: at most
--- `max_bytes` of them (1 MiB by default), past which it fails.
function Github.asset_bytes(token: string, repo: Github.Repository, asset: Github.Asset,
                            given: Github.Options, max_bytes?: integer): (string) | (nil, Failure)
  local opts = on_host(given, repo)
  local authorization = bearer(token)
  local how = asking_bytes(authorization, opts)
  local request: Github.Request = opts.request or Http.request
  local label = "GET " .. repo_path(repo) .. "/releases/assets/" .. tostring(asset.id) .. " (" .. asset.name .. ")"
  local response, trouble = request("GET", asset_url(repo, asset, opts), { ...how, max_bytes = max_bytes or SMALL })
  if response == nil then
    return refuse(label .. ": " .. scrubbed(assert(trouble), authorization))
  end
  if response.status ~= 200 then return refused(label, response) end
  return response.body
end

--- Makes the release `new` on `repo`. GitHub refuses a tag that already
--- has a release (422); the error says so.
function Github.create_release(token: string, repo: Github.Repository, new: Github.NewRelease,
                               given: Github.Options): (Github.Release) | (nil, Failure)
  if new.tag == "" then return refuse("a release needs a tag") end
  local request: mut {string: Json.Value} = { tag_name = new.tag, draft = new.draft == true,
    prerelease = new.prerelease == true }
  if new.target ~= nil then request["target_commitish"] = new.target end
  if new.name ~= nil then request["name"] = new.name end
  if new.body ~= nil then request["body"] = new.body end
  local path = repo_path(repo) .. "/releases"
  local made, trouble = call_value("POST", path, bearer(token), request, 201, on_host(given, repo))
  if made == nil then return nil, trouble end
  local release, why = release_of(made)
  if release == nil then return refuse("POST " .. path .. ": " .. why) end
  return release
end

--- Publishes the draft `release` of `repo`: it is a draft no longer,
--- and GitHub makes its tag where it does not exist yet. Returns it as
--- GitHub holds it now.
function Github.publish_release(token: string, repo: Github.Repository, release: Github.Release,
                                given: Github.Options): (Github.Release) | (nil, Failure)
  local path = repo_path(repo) .. "/releases/" .. tostring(release.id)
  local made, trouble = call_value("PATCH", path, bearer(token), { draft = false }, 200, on_host(given, repo))
  if made == nil then return nil, trouble end
  local published, why = release_of(made)
  if published == nil then return refuse("PATCH " .. path .. ": " .. why) end
  return published
end

--- Where the API at `root` takes a release's uploads: on an Enterprise
--- host (a root ending `/api/v3`) `/api/uploads` on the same host, else
--- the `api.` host's `uploads.` sibling (`https://uploads.github.com`,
--- the same port and path), else the API's own root. A root with user
--- info is refused: its host is not plain to see.
local function uploads_root(root: string): (string) | (nil, Failure)
  local parts, bad = Url.parse(root)
  if parts == nil then return refuse("the API's root is no URL: " .. tostring(bad)) end
  if parts.userinfo ~= nil or parts.query ~= nil or parts.fragment ~= nil then
    return refuse("the API's root holds user info, a query or a fragment")
  end
  local enterprise = root:match("^(.*)/api/v3$")
  if enterprise ~= nil then return enterprise .. "/api/uploads" end
  if parts.host:sub(1, 4) ~= "api." then return root end
  local host = "uploads." .. parts.host:sub(5)
  local port = if parts.port ~= nil then ":" .. tostring(parts.port) else "" end
  return parts.scheme .. "://" .. host .. port .. parts.path
end

--- Uploads `bytes` as the asset `name` of `release` on `repo`, of type
--- `content_type` (`application/octet-stream` when nil), and returns it
--- as GitHub stored it. The URL is made from the release's id on the
--- upload host of the repository's API, never from the release's
--- `upload_url`, so the token goes to GitHub's own upload host alone. A
--- name the release holds already fails, with GitHub's 422 as its code:
--- [`Github.delete_asset`] the old one first to replace it. GitHub
--- renames a name it will not hold (a space, say) as it stores it. The
--- upload takes `opts.timeout_ns` as every request does, so a large
--- asset needs one to match.
function Github.upload_asset(token: string, repo: Github.Repository, release: Github.Release, name: string,
                             bytes: string, given: Github.Options, content_type?: string): (Github.Asset) | (nil, Failure)
  if name == "" then return refuse("an asset needs a name") end
  local opts = on_host(given, repo)
  local root = ((opts.api or API):gsub("/+$", ""))
  local path = repo_path(repo) .. "/releases/" .. tostring(release.id) .. "/assets"
  local uploads, utrouble = uploads_root(root)
  if uploads == nil then return nil, utrouble end
  local url = uploads .. path .. "?name=" .. Url.escape(name)
  local label = path .. " (" .. name .. ")"
  local response, trouble = send_bytes("POST", url, label, bearer(token), bytes,
    content_type or "application/octet-stream", opts)
  if response == nil then return nil, trouble end
  if response.status ~= 201 then
    local failed, why = refused("POST " .. label, response)
    if response.status == 422 and response.body:find("already_exists", 1, true) ~= nil then
      return failed, Failure.within(assert(why), "the release holds an asset named " .. name)
    end
    return failed, why
  end
  local value, bad = Json.decode(response.body)
  if value == nil then
    return refuse("POST " .. label .. ": the reply is not JSON: " .. tostring(bad))
  end
  local asset, why = asset_of(value)
  if asset == nil then return refuse("POST " .. label .. ": " .. why) end
  return asset
end

--- Deletes `asset` from its release on `repo`.
function Github.delete_asset(token: string, repo: Github.Repository, asset: Github.Asset,
                             given: Github.Options): (true) | (nil, Failure)
  local path = repo_path(repo) .. "/releases/assets/" .. tostring(asset.id)
  local response, trouble = send("DELETE", path, bearer(token), nil, on_host(given, repo))
  if response == nil then return nil, trouble end
  if response.status ~= 204 then
    return refused("DELETE " .. path .. " (" .. asset.name .. ")", response)
  end
  return true
end

return Github
