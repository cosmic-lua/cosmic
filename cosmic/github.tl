--- GitHub's REST API for pushing branches, opening and commenting on pull requests, reading pull request state, and
--- managing releases and their assets. A token is either a fine-grained personal token or a GitHub App installation
--- token. [`Github.installation_token`] creates an installation token and narrows it to one repository.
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
--- Asset downloads request the API URL with the token and follow GitHub's redirect to the blob store without the
--- token:
---
---     local release = assert(Github.latest_release(token, repo, opts))
---     for _, asset in ipairs(release.assets) do
---       if asset.name == "tool" then
---         assert(Github.download_asset(token, repo, asset, "o/tool", opts, sums["tool"]))
---       end
---     end
---
--- Create a release as a draft, upload its assets, and then publish it so no one sees it half-made:
---
---     local draft = assert(Github.create_release(token, repo, { tag = "v1.2.0", target = commit, draft = true }, opts))
---     assert(Github.upload_asset(token, repo, draft, "tool", assert(Fs.read("o/tool")), opts))
---     assert(Github.publish_release(token, repo, draft, opts))
---
--- Errors never include a token. They show what GitHub returned, not what was sent, and strip any token from
--- transport errors. Reads of a public repository accept `""` as the token, sending no Authorization header against
--- GitHub's lower unauthenticated rate limit.
--- @public

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Jose = require("cosmic.jose")
local Json = require("cosmic.json")
local JsonApi = require("internal.cosmic.json_api")
local Key = require("cosmic.key")
local Url = require("cosmic.url")

local record Github
  --- What sends a request: [`Http.request`] is one.
  type Request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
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
    --- Whether to allow a classical key exchange ([`Http.Options.classical`]). Defaults to true because GitHub's
    --- hosts do not offer hybrid ML-KEM, so tokens and responses rely on a classical key exchange for every call in
    --- this module. Setting this to false fails at api.github.com until it offers hybrid ML-KEM.
    classical?: boolean
    --- Maximum bytes read from an API reply before the call fails (8 MiB when nil). A page of 100 long comments or
    --- check runs, or a large blob, may need more. Asset downloads use their own limit.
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
    --- The App's private key, RSA, as GitHub makes it: [`Key.decode`]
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
    --- The asset's API URL. [`Github.download_asset`] builds the URL from the asset's id on the repository's API
    --- instead of using this field.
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

  --- What GitHub says is wrong with a part of a GraphQL query.
  record GraphqlError
    --- Its type: `NOT_FOUND`, `FORBIDDEN`; empty if GitHub names none.
    kind: string
    --- What is wrong, in words.
    message: string
    --- The names on the way to the part, with `.` between them: `repository.pullRequest`. Empty if GitHub names none.
    path: string
  end

  --- The reply to a GraphQL query.
  record GraphqlReply
    --- The result. A part with an error is null or missing.
    data: {string: Json.Value}
    --- The errors, none if the whole query has a result.
    errors: {GraphqlError}
  end
end

local API <const> = "https://api.github.com"

local refuse <const> = Failure.refuser("github")

--- Parses `url` into a repository. Accepts `https://github.com/owner/name` (with or without `.git` or a trailing
--- slash) or an SSH remote (`git@github.com:owner/name.git` or `ssh://git@github.com/owner/name`); the returned `url`
--- is always the HTTPS URL used for pushing. Treats any host in `enterprise` (such as `git.example.com`) as a GitHub
--- Enterprise host. Fails if `url` contains credentials or uses another host.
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
  local owner, name = path:match("^([%w%-_]+)/([%w%-_.]+)/*$")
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

--- Returns the headers a git push to github.com sends with `token`.
function Github.push_headers(token: string): {string:string}
  return { Authorization = "Basic " .. Codec.base64("x-access-token:" .. token) }
end

--- Returns an RS256 JWT that authenticates `app` to GitHub for nine minutes from `now` (Unix seconds, or the current
--- time when nil), within GitHub's ten-minute limit. Backdates the token by one minute, as GitHub asks, for a clock
--- that runs behind GitHub's. Fails if the key is not RSA, since GitHub accepts no other.
function Github.app_jwt(app: Github.App, now?: integer): (string) | (nil, Failure)
  if app.key.alg ~= "rsa" then
    return refuse("a GitHub App's key is RSA, and this one is " .. app.key.alg)
  end
  local at = now or (Clock.now_ns() // Clock.seconds(1))
  return Jose.sign(app.key, { iat = at - 60, exp = at + 540, iss = app.id }, { typ = "JWT" })
end

--- What GitHub said of a request it refused: its `message` and each of
--- its `errors`.
local function said(response: Http.Reply): string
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

local function repo_path(repo: Github.Repository): string
  return "/repos/" .. repo.owner .. "/" .. repo.name
end

--- Returns a Failure for a request `label` (`GET /repos/o/n`) that GitHub refused with `response`. The failure
--- carries GitHub's error text and sets `code` to the status so a caller can tell a 404 from a 403.
function Github.refusal(label: string, response: Http.Reply): Failure
  return Failure.coded("github: " .. label .. ": " .. said(response), response.status)
end

--- Returns nil and [`Github.refusal`] for `label` and `response`.
local function refused(label: string, response: Http.Reply): (nil, Failure)
  return nil, Github.refusal(label, response)
end

--- The version of the REST API each request asks for.
local VERSION <const> = "2022-11-28"

--- The maximum bytes read from an API reply when [`Options.max_bytes`] is nil.
local API_MOST <const> = 8 * 1024 * 1024

-- TODO: take strict post-quantum TLS with GitHub by default once api.github.com and its asset hosts offer a hybrid
-- ML-KEM key exchange.
--- Sends `method` to `url` with `text` as the body of type `content_type` and `token` (omitted when `""`). Fails if
--- the status is not in `want` (any status is accepted when nil). Never follows redirects, so the token goes only to
--- `url`'s origin. `label` identifies the request in errors.
local function send_bytes(method: string, url: string, label: string, token: string, text: string?,
                          content_type: string, opts: Github.Options, want?: {integer}): (Http.Reply) | (nil, Failure)
  return JsonApi.send({
    module = "github", method = method, url = url, label = label, token = token,
    accept = "application/vnd.github+json", headers = { ["X-GitHub-Api-Version"] = VERSION },
    body = text, content_type = content_type, timeout_ns = opts.timeout_ns, request = opts.request,
    classical = opts.classical ~= false, max_bytes = opts.max_bytes or API_MOST, want = want, refused = Github.refusal,
  })
end

--- Sends `method` to `path` under the API root with `body` encoded as JSON, using [`send_bytes`].
local function send(method: string, path: string, token: string, body: Json.Value?, opts: Github.Options,
                    want?: {integer}): (Http.Reply) | (nil, Failure)
  local text: string? = nil
  if body ~= nil then
    local encoded, etrouble = Json.encode(body)
    if encoded == nil then return nil, etrouble end
    text = encoded
  end
  local root = ((opts.api or API):gsub("/+$", ""))
  return send_bytes(method, root .. path, path, token, text, "application/json", opts, want)
end

--- Sends `method` to `path` and returns the decoded JSON value (`{}` for an empty body). Fails if the status is not
--- `want`.
local function call_value(method: string, path: string, token: string, body: Json.Value?, want: integer,
                          opts: Github.Options): (Json.Value) | (nil, Failure)
  local response, trouble = send(method, path, token, body, opts, { want })
  if response == nil then return nil, trouble end
  return JsonApi.value("github", method .. " " .. path, response)
end

local function call(method: string, path: string, token: string, body: Json.Value?, want: integer,
                    opts: Github.Options): ({string: Json.Value}) | (nil, Failure)
  local value, trouble = call_value(method, path, token, body, want, opts)
  if value == nil then return nil, trouble end
  return JsonApi.object("github", method .. " " .. path, value)
end

--- Returns true if `path` has a `.` or `..` segment before its query. [`cosmic.http`] removes those segments, which
--- would send the request to a different path.
local function dotted(path: string): boolean
  local before_query = path:match("^[^?#]*") or ""
  for segment in (before_query .. "/"):gmatch("([^/]*)/") do
    local plain = segment:lower():gsub("%%2e", ".")
    if plain == "." or plain == ".." then return true end
  end
  return false
end

--- Sends `method` to `path` under the API root (`/user`) with `token` (omitted when `""`), and returns the reply's
--- JSON object (or `{}` for a 204). Any status other than `want` (200 by default) fails, with `code` set to the
--- status. Fails if `path` does not start with `/` or has a `.` or `..` segment.
function Github.api(method: string, path: string, token: string, opts: Github.Options,
                    want?: integer): ({string: Json.Value}) | (nil, Failure)
  if path:sub(1, 1) ~= "/" or dotted(path) then
    return refuse("a path under the API's root, not " .. path)
  end
  return call(method, path, token, nil, want or 200, opts)
end

--- Returns an installation token of `app` scoped to `repo` with `permissions` (by default write access to `contents`
--- and `pull_requests`, as needed for a push and a pull request). The App must be installed on the repository.
function Github.installation_token(app: Github.App, repo: Github.Repository, permissions?: {string:string},
                                   given: Github.Options): (Github.Token) | (nil, Failure)
  local opts = on_host(given, repo)
  local jwt, jtrouble = Github.app_jwt(app)
  if jwt == nil then return nil, jtrouble end
  local found, ftrouble = call("GET", repo_path(repo) .. "/installation", jwt, nil, 200, opts)
  if found == nil then return nil, ftrouble end
  local id = Json.integer_of(found["id"])
  if id == nil then
    return refuse("the installation of " .. repo.owner .. "/" .. repo.name .. " has no id")
  end
  local grant: mut {string: Json.Value} = {}
  for k, v in pairs(permissions or { contents = "write", pull_requests = "write" }) do
    grant[k] = v
  end
  local made, mtrouble = call("POST", "/app/installations/" .. tostring(id) .. "/access_tokens", jwt, {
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
  local made, trouble = call("POST", repo_path(repo) .. "/pulls", token, request, 201, opts)
  if made == nil then return nil, trouble end
  local number, url = Json.integer_of(made["number"]), Json.string_of(made["html_url"])
  if number == nil or url == nil then
    return refuse("the pull request reply has no number or html_url")
  end
  return { number = number, url = url }
end

--- Parses a GitHub comment from `value`, or returns nil if a required field is missing.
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
    token, { body = body }, 201, opts)
  if made == nil then return nil, trouble end
  local comment = comment_of(made)
  if comment == nil then
    return refuse("the comment reply lacks id, body, created_at or html_url")
  end
  return comment
end

--- Returns the first 100 comments on issue or pull request `number` of `repo`, oldest first.
-- TODO: follow the Link header past 100 once a caller needs a long conversation whole.
function Github.comments(token: string, repo: Github.Repository, number: integer,
                         given: Github.Options): ({Github.Comment}) | (nil, Failure)
  local opts = on_host(given, repo)
  local got, trouble = call_value("GET", repo_path(repo) .. "/issues/" .. tostring(number) .. "/comments?per_page=100",
    token, nil, 200, opts)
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

--- Returns the state of pull request `number` of `repo` and the check runs on its head commit. Fails only when the
--- pull request cannot be read.
function Github.pull_state(token: string, repo: Github.Repository, number: integer,
                           given: Github.Options): (Github.PullState) | (nil, Failure)
  local opts = on_host(given, repo)
  local got, trouble = call("GET", repo_path(repo) .. "/pulls/" .. tostring(number), token, nil, 200, opts)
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
    token, nil, 200, opts)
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

--- Sends a GET request for `path` under `repo` (such as `git/matching-refs/tags`, `commits?sha=main`, or `""` for
--- `repo` itself) with `token` and returns the decoded JSON value. Any status other than 200 fails, with `code` set
--- to the status. A reply larger than `max_bytes` (8 MiB by default) also fails. Set a higher limit for a large blob.
function Github.get(token: string, repo: Github.Repository, path: string,
                    given: Github.Options): (Json.Value) | (nil, Failure)
  if path:sub(1, 1) == "/" or dotted(path) then
    return refuse("a path under the repository, not " .. path)
  end
  return call_value("GET", repo_path(repo) .. (if path == "" then "" else "/" .. path end), token, nil, 200, on_host(given, repo))
end

--- Sends `query` with `variables` to GitHub's GraphQL API and returns the reply. GitHub answers no query without a token.
--- A reply can have a result for one part of the query and an error for another, so look at `errors` too. Fails if the
--- reply has no result at all. The `code` of a Failure is then the status: 200 if GitHub refused the query, 401 if there is no token or
--- a wrong one, and 429 if the limit of the hour is reached. It is nil if no answer came.
--- @entry a program that shows pull requests, such as use.cosmic.as
function Github.graphql(token: string, query: string, variables: {string: Json.Value},
                        opts: Github.Options): (Github.GraphqlReply) | (nil, Failure)
  local label = "POST /graphql"
  local response, trouble = send("POST", "/graphql", token, { query = query, variables = variables }, opts)
  if response == nil then return nil, trouble end
  if response.status ~= 200 then
    local refusal = Github.refusal(label, response)
    -- A request without a token gets 403 and a limit of 0 requests. One after the last of the hour can get 403 too.
    local limit, left = response.headers["x-ratelimit-limit"], response.headers["x-ratelimit-remaining"]
    if response.status == 403 and limit == "0" then
      return nil, Failure.coded(refusal.message, 401)
    end
    if response.status == 403 and left == "0" then
      return nil, Failure.coded(refusal.message, 429)
    end
    return nil, refusal
  end
  local reply, bad = Json.decode_object(response.body)
  if reply == nil then
    return nil, Failure.coded("github: " .. label .. ": the reply is not a JSON object: " .. tostring(bad), 200)
  end
  local errors: mut {Github.GraphqlError} = {}
  local words: mut {string} = {}
  for i, value in ipairs(Json.array_of(reply["errors"]) or {}) do
    local object = Json.object_of(value) or {}
    local path: mut {string} = {}
    for at, name in ipairs(Json.array_of(object["path"]) or {}) do
      path[at] = tostring(name)
    end
    local message = Json.string_of(object["message"]) or "no message"
    errors[i] = { kind = Json.string_of(object["type"]) or "", message = message, path = table.concat(path, ".") }
    words[i] = message
  end
  local data = Json.object_of(reply["data"])
  if data == nil then
    local first = errors[1]
    local code = if first ~= nil and first.kind == "RATE_LIMITED" then 429 else 200 end
    return nil, Failure.coded("github: " .. label .. ": " .. (if first ~= nil then table.concat(words, ": ") else "no data" end), code)
  end
  return { data = data, errors = errors }
end

--- Parses a GitHub asset from `value`, or returns nil and the missing field.
local function asset_of(value: Json.Value): Github.Asset?, string
  local object = Json.object_of(value)
  if object == nil then return nil, "an asset is not an object" end
  local id, name = Json.integer_of(object["id"]), Json.string_of(object["name"])
  if id == nil or name == nil then return nil, "an asset lacks id or name" end
  return { id = id, name = name, api_url = Json.string_of(object["url"]) or "",
    download_url = Json.string_of(object["browser_download_url"]) or "", size = Json.integer_of(object["size"]) or 0,
    state = Json.string_of(object["state"]) or "", content_type = Json.string_of(object["content_type"]) or "" }, ""
end

--- Parses a GitHub release from `value`, or returns nil and the missing field.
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

--- Returns the release at `path` under `repo`, or false if GitHub returns 404.
local function release_at(token: string, repo: Github.Repository, path: string,
                          opts: Github.Options): (Github.Release | false) | (nil, Failure)
  local label = "GET " .. repo_path(repo) .. path
  local response, trouble = send("GET", repo_path(repo) .. path, token, nil, opts)
  if response == nil then return nil, trouble end
  if response.status == 404 then return false end
  if response.status ~= 200 then return refused(label, response) end
  local value, bad = JsonApi.value("github", label, response)
  if value == nil then return nil, bad end
  local release, why = release_of(value)
  if release == nil then return refuse(label .. ": " .. why) end
  return release
end

--- Returns the latest release of `repo`: the newest published release that is not a prerelease or a draft, unless
--- another was marked as latest by hand. Fails with `code` 404 if the repository has none.
function Github.latest_release(token: string, repo: Github.Repository,
                               given: Github.Options): (Github.Release) | (nil, Failure)
  local found, trouble = release_at(token, repo, "/releases/latest", on_host(given, repo))
  if found == nil then return nil, trouble end
  if found == false then
    return nil, Failure.coded("github: " .. repo.owner .. "/" .. repo.name .. " has no latest release", 404)
  end
  return found
end

--- Returns the release for `tag` on `repo`, or false if it has none. Drafts are not found by tag because GitHub
--- returns 404 for them, just as for a tag with no release. Fails if `tag` is empty, `.` or `..`.
function Github.release_by_tag(token: string, repo: Github.Repository, tag: string,
                               given: Github.Options): (Github.Release | false) | (nil, Failure)
  if tag == "" or tag == "." or tag == ".." then return refuse("not a tag: '" .. tag .. "'") end
  return release_at(token, repo, "/releases/tags/" .. Url.escape(tag), on_host(given, repo))
end

--- Builds the API URL for `asset` of `repo` from its id, ignoring the URL in the reply so the token goes only to the
--- API origin.
local function asset_url(repo: Github.Repository, asset: Github.Asset, opts: Github.Options): string
  local root = ((opts.api or API):gsub("/+$", ""))
  return root .. repo_path(repo) .. "/releases/assets/" .. tostring(asset.id)
end

--- Returns request options for fetching bytes with `token` (omitted when `""`) as the media type `accept`, which is that of
--- an asset if nil. Follows the API's single
--- redirect to https only. [`Http`] drops the Authorization header on a cross-origin redirect, so the token never
--- reaches GitHub's blob store.
local function asking_bytes(token: string, opts: Github.Options, accept?: string): Http.RequestOptions
  local headers: mut {string:string} = { Accept = accept or "application/octet-stream", ["X-GitHub-Api-Version"] = VERSION,
    ["User-Agent"] = "cosmic" }
  if token ~= "" then headers["Authorization"] = "Bearer " .. token end
  return { headers = headers, timeout_ns = opts.timeout_ns, follow = true, max_redirects = 1,
    redirect_protocols = { "https" }, classical = opts.classical ~= false }
end

--- Downloads `asset` of `repo` to `path` with `token` (`""` for a public repository). Requests the asset at its API
--- URL (built from its id) with the token, then follows GitHub's single redirect to its blob store over https without
--- the token. The file appears whole at `path` or not at all ([`Http.download`]) and is limited to `asset.size`. If
--- `sha256` (hex) is given, the download checks the file's SHA-256 and fails with kind "mismatch" if it does not
--- match. Any status other than 2xx fails, with `code` set to the status.
function Github.download_asset(token: string, repo: Github.Repository, asset: Github.Asset, path: string,
                               given: Github.Options, sha256?: string): (true) | (nil, Failure)
  if asset.state == "open" then
    return refuse(asset.name .. ": its upload has not finished")
  end
  local opts = on_host(given, repo)
  local how = asking_bytes(token, opts)
  local download_opts: Http.DownloadOptions = { headers = how.headers, timeout_ns = how.timeout_ns, follow = how.follow,
    max_redirects = how.max_redirects, redirect_protocols = how.redirect_protocols, classical = how.classical,
    max_bytes = if asset.size > 0 then asset.size else nil end, digests = if sha256 ~= nil then { ["sha256"] = sha256 } else nil end }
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
  return refuse(label .. ": " .. JsonApi.scrub(tostring(failure), token))
end

--- The default byte limit for [`Github.asset_bytes`]: 1 MiB.
local SMALL <const> = 1024 * 1024

--- Returns the bytes of a small `asset` of `repo` (such as checksums or a signature), requested the same way as
--- [`Github.download_asset`]. Reads at most `max_bytes` (1 MiB by default) and fails if the asset is larger.
function Github.asset_bytes(token: string, repo: Github.Repository, asset: Github.Asset,
                            given: Github.Options, max_bytes?: integer): (string) | (nil, Failure)
  local opts = on_host(given, repo)
  local how = asking_bytes(token, opts)
  local request: Github.Request = opts.request or Http.request
  local label = "GET " .. repo_path(repo) .. "/releases/assets/" .. tostring(asset.id) .. " (" .. asset.name .. ")"
  local response, trouble = request("GET", asset_url(repo, asset, opts), { ...how, max_bytes = max_bytes or SMALL })
  if response == nil then
    return refuse(label .. ": " .. JsonApi.scrub(tostring(trouble), token))
  end
  if response.status ~= 200 then return refused(label, response) end
  return response.body
end

--- Returns the body of `path` under `repo`, asked for as the media type `accept`. Follows one redirect as
--- [`asking_bytes`] does.
local function text_at(token: string, repo: Github.Repository, path: string, accept: string,
                       given: Github.Options): (string) | (nil, Failure)
  local opts = on_host(given, repo)
  local how = asking_bytes(token, opts, accept)
  local request: Github.Request = opts.request or Http.request
  local root = ((opts.api or API):gsub("/+$", ""))
  local label = "GET " .. repo_path(repo) .. path
  local response, trouble = request("GET", root .. repo_path(repo) .. path,
    { ...how, max_bytes = opts.max_bytes or API_MOST })
  if response == nil then
    return refuse(label .. ": " .. JsonApi.scrub(tostring(trouble), token))
  end
  if response.status ~= 200 then return refused(label, response) end
  return response.body
end

--- Returns the change of pull request `number` of `repo` as a patch, as `git diff` writes it. GitHub refuses one that is
--- too large, with `code` 406.
--- @entry a program that shows pull requests, such as use.cosmic.as
function Github.pull_diff(token: string, repo: Github.Repository, number: integer,
                          given: Github.Options): (string) | (nil, Failure)
  return text_at(token, repo, "/pulls/" .. tostring(number), "application/vnd.github.diff", given)
end

--- Returns the output of the GitHub Actions job `id` of `repo`. GitHub has it once the job has ended, and deletes it after
--- some months. Needs a token, also for a public repository.
--- @entry a program that shows pull requests, such as use.cosmic.as
function Github.job_log(token: string, repo: Github.Repository, id: integer,
                        given: Github.Options): (string) | (nil, Failure)
  local log, trouble = text_at(token, repo, "/actions/jobs/" .. tostring(id) .. "/logs", "application/vnd.github+json", given)
  if log == nil then return nil, trouble end
  return (log:gsub("^\u{feff}", ""))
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
  local made, trouble = call_value("POST", path, token, request, 201, on_host(given, repo))
  if made == nil then return nil, trouble end
  local release, why = release_of(made)
  if release == nil then return refuse("POST " .. path .. ": " .. why) end
  return release
end

--- Publishes the draft `release` of `repo` and returns the updated release. GitHub creates the release's tag if it
--- does not exist yet.
function Github.publish_release(token: string, repo: Github.Repository, release: Github.Release,
                                given: Github.Options): (Github.Release) | (nil, Failure)
  local path = repo_path(repo) .. "/releases/" .. tostring(release.id)
  local made, trouble = call_value("PATCH", path, token, { draft = false }, 200, on_host(given, repo))
  if made == nil then return nil, trouble end
  local published, why = release_of(made)
  if published == nil then return refuse("PATCH " .. path .. ": " .. why) end
  return published
end

--- Returns the upload root for the API at `root`. An Enterprise root ending in `/api/v3` maps to `/api/uploads` on
--- the same host. An `api.` host maps to its `uploads.` sibling (`https://uploads.github.com`, keeping the port and
--- path). Any other root is returned as is. Fails if `root` contains user info, because its host is not plain to see.
local function uploads_root(root: string): (string) | (nil, Failure)
  local parts, bad = Url.parse(root)
  if parts == nil then return refuse("the API's root is not a URL: " .. tostring(bad)) end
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

--- Uploads `bytes` as asset `name` of `release` on `repo` with `content_type` (`application/octet-stream` when nil),
--- and returns the stored asset. The request uses a URL built from the release's id on the API's upload host, never
--- the release's `upload_url`, so the token goes only to GitHub's upload host. Fails with `code` 422 if the release
--- already has an asset with that name. Call [`Github.delete_asset`] first to replace it. GitHub renames names
--- containing characters it does not allow (such as spaces). The upload uses `opts.timeout_ns`, so set a timeout
--- large enough for the asset.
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
  local response, trouble = send_bytes("POST", url, label, token, bytes,
    content_type or "application/octet-stream", opts)
  if response == nil then return nil, trouble end
  if response.status ~= 201 then
    local failed, why = refused("POST " .. label, response)
    if response.status == 422 and response.body:find("already_exists", 1, true) ~= nil then
      return failed, Failure.within(assert(why), "the release holds an asset named " .. name)
    end
    return failed, why
  end
  local value, bad = JsonApi.value("github", "POST " .. label, response)
  if value == nil then return nil, bad end
  local asset, why = asset_of(value)
  if asset == nil then return refuse("POST " .. label .. ": " .. why) end
  return asset
end

--- Deletes `asset` from its release on `repo`.
function Github.delete_asset(token: string, repo: Github.Repository, asset: Github.Asset,
                             given: Github.Options): (true) | (nil, Failure)
  local path = repo_path(repo) .. "/releases/assets/" .. tostring(asset.id)
  local response, trouble = send("DELETE", path, token, nil, on_host(given, repo))
  if response == nil then return nil, trouble end
  if response.status ~= 204 then
    return refused("DELETE " .. path .. " (" .. asset.name .. ")", response)
  end
  return true
end

return Github
