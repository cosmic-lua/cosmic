--- A small GitHub REST API client over [`cosmic.http`], used by the CI driver in place of the `gh` CLI.
---
--- A [`GithubApi.Client`] holds a `send` function that live clients back with [`cosmic.http`], so tests can supply
--- responses from a table instead. `send` makes one API request, sends the token only to the API origin
--- (`GITHUB_API_URL`), and never follows redirects.
---
--- Release assets are uploaded and downloaded through [`cosmic.github`], which controls where the token is sent for
--- those requests.
local Clock = require("cosmic.clock")
local Github = require("cosmic.github")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Stream = require("cosmic.stream")
local Url = require("cosmic.url")

--- Closes `reader`: a response closes as a reader does.
local function close_reader(reader: Stream.Reader)
  local _, _ = reader:close()
end

local record GithubApi
  --- One request to the API. `url` is absolute; `headers` holds headers the caller adds on top of the defaults sent
  --- with every request.
  record Request
    method: string
    url: string
    headers: mut {string:string}
    body?: string
    --- Request timeout in nanoseconds; defaults to one minute.
    timeout_ns?: integer
  end
  --- A response, whatever its status; `headers` are keyed by lowercased name.
  type Reply = Http.Reply
  --- Sends `request` and returns the response, or nil and an error message if the request fails.
  type Send = function(Request): Reply?, string
  record Client
    mut send: Send
    --- The API origin and path prefix without a trailing "/". The token is sent only to this origin, so it stays
    --- fixed as constructed.
    base: string
    --- The API token for [`cosmic.github`] calls, or "" if none is set.
    token: string
    --- Asset upload and download hooks from [`Github.Options`], set by tests.
    mut request?: Github.Request
    mut download?: Github.Download
    --- Monotonic clock in nanoseconds used to measure paginated call deadlines; defaults to [`Clock.monotonic_ns`].
    --- Tests set it to advance time manually.
    now_ns?: function(): integer
  end
  --- Test overrides for [`GithubApi.live`]. `script` holds one list of canned replies ([`cosmic.http`]'s `script`)
  --- for each `send` call in order; a call past the end gets none and fails without connecting. `sent` is called with
  --- what each `send` wrote to its connection.
  record Live
    script?: {{string}}
    sent?: function(text: string)
  end
end

--- How many scripted replies [`GithubApi.live`] has handed out.
local record Handed
  mut calls: integer
end

local default_base <const> = "https://api.github.com"
local api_version <const> = "2022-11-28"
local user_agent <const> = "cosmic-ci"
local request_ns <const> = Clock.seconds(60)
local download_ns <const> = Clock.seconds(300)

local default_ports: {string:integer} = { https = 443, http = 80 }
local upload_ns <const> = Clock.seconds(600)

--- Returns the origin of `url` as a canonical string that matches another origin only when scheme, host and port
--- match. Uses the scheme's default port if the URL omits one, and brackets IPv6 hosts. Returns nil and an error
--- message if `url` fails to parse or has a scheme with no default port.
local function origin_of(url: string): string?, string
  local parts, why = Url.parse(url)
  if parts == nil then return nil, tostring(why) end
  local port = parts.port or default_ports[parts.scheme]
  if port == nil then return nil, "the scheme " .. parts.scheme .. " has no default port" end
  local host = if parts.host:find(":", 1, true) then ("[" .. parts.host .. "]") else parts.host end
  return parts.scheme .. "://" .. host .. ":" .. tostring(port), ""
end

--- Returns the `message` field from a GitHub error response body, or "" if absent.
local function message_of(body: string): string
  local decoded, _ = Json.decode_object(body)
  local message = decoded and decoded["message"]
  if message is string then return message end
  return ""
end

--- Returns a live GitHub API client configured from `env`. Reads the token from `GH_TOKEN`, else from
--- `GITHUB_TOKEN`, and the base URL from `GITHUB_API_URL` (defaults to api.github.com). Returns nil and an error
--- message if no token is set.
function GithubApi.live(env: {string:string}, test?: GithubApi.Live): GithubApi.Client?, string
  local token = env["GH_TOKEN"]
  if token == nil or token == "" then token = env["GITHUB_TOKEN"] end
  if token == nil or token == "" then
    -- A `gh auth login` is not read: the driver does not run gh, so a
    -- person with gh exports GH_TOKEN=$(gh auth token).
    return nil, "no GitHub token: set GH_TOKEN or GITHUB_TOKEN"
  end
  -- GITHUB_API_URL is trusted as given, plain http included: the tests'
  -- script transport cannot do TLS.
  local base = env["GITHUB_API_URL"]
  if base == nil or base == "" then base = default_base end
  base = (base:gsub("/+$", ""))
  local api_origin, why = origin_of(base)
  if api_origin == nil then return nil, "GITHUB_API_URL: " .. why end
  local made: Handed = { calls = 0 }
  -- A call past the end of a test's script gets an empty list so it fails immediately instead of hitting the network:
  -- a test host need not resolve api.test, and DNS failure on a loaded macOS runner can exceed a test's 10 s timeout.
  local function script(): {string}?
    made.calls = made.calls + 1
    local scripted = test and test.script
    if scripted == nil then return nil end
    return scripted[made.calls] or {}
  end

  local function send(request: GithubApi.Request): GithubApi.Reply?, string
    -- The token is the one thing this function must not hand to any other host.
    local target, _ = origin_of(request.url)
    if target ~= api_origin then
      return nil, "refusing to send the token to " .. tostring(target or request.url)
    end
    local headers: mut {string:string} = {}
    for name, value in pairs(request.headers) do
      headers[name] = value
    end
    headers["Authorization"] = "Bearer " .. token
    headers["Accept"] = headers["Accept"] or "application/vnd.github+json"
    headers["X-GitHub-Api-Version"] = api_version
    headers["User-Agent"] = user_agent
    if request.body ~= nil then headers["Expect"] = "" end
    -- Redirects (such as a renamed repository's 301) fail the call instead of being followed, because the token must
    -- not follow a redirect. `classical` is set because api.github.com offers no hybrid ML-KEM key exchange
    -- (2026-12-08), which a connection uses by default; without it every call fails.
    local response, trouble = Http.open(request.url, { method = request.method,
      headers = headers, body = request.body, follow = false,
      timeout_ns = request.timeout_ns or request_ns,
      script = script(), classical = true })
    if response == nil then return nil, tostring(trouble) end
    local body, read_trouble = Stream.read_all(response)
    local on_sent = test and test.sent
    if on_sent ~= nil then on_sent(response:sent()) end
    local status, reply_headers = response.status, response.headers
    close_reader(response)
    if body == nil then return nil, tostring(read_trouble) end
    return { status = status, headers = reply_headers, body = body }, ""
  end

  return { send = send, base = base, token = token }, ""
end

local function request_for(client: GithubApi.Client, method: string, path: string,
                           seconds?: integer): GithubApi.Request
  return { method = method, url = client.base .. "/" .. path, headers = {},
    timeout_ns = (seconds and Clock.seconds(seconds)) or nil }
end

--- Returns an error message for a refused `method` request to `path`: the request, the status and GitHub's message
--- from `reply`.
function GithubApi.refused(method: string, path: string, reply: GithubApi.Reply): string
  local said = message_of(reply.body)
  if said ~= "" then said = ": " .. said end
  return method .. " " .. path .. ": HTTP " .. tostring(reply.status) .. said
end

local function succeeded(reply: GithubApi.Reply): boolean
  return reply.status >= 200 and reply.status <= 299
end

--- Sends a GET request to `path` (relative to the API, such as "repos/o/r/actions/runs") and returns the response
--- body as JSON text. Returns nil and an error message if the request fails or the status is not 2xx; the message
--- includes the request, the status and GitHub's message. Fails if the request takes longer than `seconds` (defaults
--- to one minute).
function GithubApi.get(client: GithubApi.Client, path: string, seconds?: integer): string?, string
  local reply, why = client.send(request_for(client, "GET", path, seconds))
  if reply == nil then return nil, "GET " .. path .. ": " .. why end
  if not succeeded(reply) then return nil, GithubApi.refused("GET", path, reply) end
  return reply.body, ""
end

--- Returns the URL for `rel="next"` in a `Link` header, or nil if there is none.
local function next_link(link: string?): string?
  for target, params in (link or ""):gmatch("<([^>]*)>([^<]*)") do
    for param in params:gmatch("[^;,]+") do
      if param:match('^%s*rel%s*=%s*"?next"?%s*$') then return target end
    end
  end
  return nil
end

--- Maximum number of pages a paginated GET follows, so a self-referencing `Link` header cannot loop forever.
local max_pages <const> = 1000

--- Returns every page of the list at `path` as JSON text, fetching the first page like `get` and following `Link`
--- header `rel="next"` URLs for the rest. Each page must decode as a JSON object or array. Returns nil and an error
--- message if a request fails, a page is not JSON, or the list exceeds 1000 pages. `send` refuses any next URL on a
--- different origin than the API, so it fails the listing and never receives the token. `seconds` (defaults to one
--- minute) bounds the whole listing: each request receives the remaining time, and no new request starts once the
--- time runs out.
function GithubApi.pages(client: GithubApi.Client, path: string, seconds?: integer): {string}?, string
  local pages: mut {string} = {}
  local now = client.now_ns or Clock.monotonic_ns
  local deadline = now() + ((seconds and Clock.seconds(seconds)) or request_ns)
  local url = request_for(client, "GET", path, seconds).url
  local seen: mut {string:boolean} = { [url] = true }
  local limit = tostring(max_pages)
  for number = 1, max_pages do
    local label = path
    if number ~= 1 then label = path .. " (page " .. tostring(number) .. ")" end
    local left = deadline - now()
    if left <= 0 then return nil, "GET " .. label .. ": the listing timed out" end
    local reply, why = client.send({ method = "GET", url = url, headers = {}, timeout_ns = left })
    if reply == nil then return nil, "GET " .. label .. ": " .. why end
    if not succeeded(reply) then return nil, GithubApi.refused("GET", label, reply) end
    local page, trouble = Json.decode(reply.body)
    if not (page is table) then
      local wrong = if page == nil and tostring(trouble) ~= "" then tostring(trouble) else "not an object or an array" end
      return nil, "GET " .. label .. ": " .. wrong
    end
    pages[#pages + 1] = reply.body
    local target = next_link(reply.headers["link"])
    if target == nil then return pages, "" end
    if seen[target] == true then
      return nil, "GET " .. label .. ": the next page repeats " .. target
    end
    seen[target] = true
    url = target
  end
  return nil, "GET " .. path .. ": more than " .. limit .. " pages"
end

--- Sends a `method` request to `path`, encoding `value` as a JSON body if it is not nil. Returns the response
--- regardless of status so the caller can inspect a refusal, or nil and an error message if no response arrives.
--- Fails if the request takes longer than `seconds` (defaults to one minute).
function GithubApi.request(client: GithubApi.Client, method: string, path: string, value?: any,
                           seconds?: integer): GithubApi.Reply?, string
  local request = request_for(client, method, path, seconds)
  if value ~= nil then
    local body, trouble = Json.encode_any(value)
    if body == nil then return nil, method .. " " .. path .. ": " .. tostring(trouble) end
    request = { method = request.method, url = request.url, headers = { ["Content-Type"] = "application/json" },
      timeout_ns = request.timeout_ns, body = body }
  end
  local reply, why = client.send(request)
  if reply == nil then return nil, method .. " " .. path .. ": " .. why end
  return reply, ""
end

--- Sends a `method` request to `path` with `value` as its body ([`GithubApi.request`]) and returns the response body
--- as JSON object text. Returns nil and an error message if the request fails, the status is not 2xx, or the body is
--- not a JSON object; the message includes the request, the status and GitHub's message.
function GithubApi.object(client: GithubApi.Client, method: string, path: string, value?: any,
                          seconds?: integer): string?, string
  local reply, why = GithubApi.request(client, method, path, value, seconds)
  if reply == nil then return nil, why end
  if not succeeded(reply) then return nil, GithubApi.refused(method, path, reply) end
  local object, trouble = Json.decode_object(reply.body)
  if object == nil then
    return nil, method .. " " .. path .. ": expected a JSON object: " .. tostring(trouble)
  end
  return reply.body, ""
end

--- Returns a repository record for `name` (`owner/repo`) on `client`'s API.
local function repository_of(client: GithubApi.Client, name: string): Github.Repository
  local owner, repo = name:match("^([^/]+)/([^/]+)$")
  assert(owner ~= nil and repo ~= nil, "not a repository: " .. name)
  return { owner = owner, name = repo, url = "", host = "", api = client.base }
end

--- Uploads `bytes` as asset `name` on `release` (by id) in `repository`. Returns true on success, or false and an
--- error message on failure. `content_type` sets the asset's media type (defaults to application/octet-stream). Fails
--- with GitHub's 422 if the release already has an asset with that name.
function GithubApi.upload(client: GithubApi.Client, repository: string, release: integer, name: string,
                          bytes: string, content_type?: string): boolean, string
  local held: Github.Release = { id = release, tag = "", name = "", draft = true, prerelease = false, target = "",
    url = "", upload_url = "", assets = {} }
  local made, why = Github.upload_asset(client.token, repository_of(client, repository), held, name, bytes,
    { timeout_ns = upload_ns, api = client.base, request = client.request }, content_type)
  if made == nil then return false, tostring(why) end
  return true, ""
end

--- Downloads asset `name` (with asset id `id`) from a release of `repository` to the file `to`. Returns true on
--- success, or false and an error message on failure.
function GithubApi.download(client: GithubApi.Client, repository: string, id: integer, name: string,
                            to: string): boolean, string
  local asset: Github.Asset = { id = id, name = name, api_url = "", download_url = "", size = 0, state = "uploaded",
    content_type = "" }
  local done, why = Github.download_asset(client.token, repository_of(client, repository), asset, to,
    { timeout_ns = download_ns, api = client.base, download = client.download })
  if done then return true, "" end
  return false, tostring(why)
end

return GithubApi
