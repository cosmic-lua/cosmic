--- A small client of GitHub's REST API over [`cosmic.http`], for the CI
--- driver in place of the `gh` CLI.
---
--- A [`GithubApi.Client`] holds a function the live one fills over
--- [`cosmic.http`], so a test can take the responses from a table
--- instead. `send` makes one request to the API, whose origin alone
--- (`GITHUB_API_URL`'s) it gives the token to, and never follows a redirect.
---
--- A release's assets go up and come down by [`cosmic.github`], which
--- says where the token goes for those.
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
  --- One request to the API. `url` is absolute; `headers` are the ones
  --- the caller adds to those every request carries.
  record Request
    method: string
    url: string
    headers: mut {string:string}
    body?: string
    --- How long the request may take, in nanoseconds; a minute where nil.
    timeout_ns?: integer
  end
  --- A response, whatever its status; `headers` are keyed by lowercased name.
  type Reply = Http.Reply
  --- Sends `request`; the response, or nil and why none came.
  type Send = function(Request): Reply?, string
  record Client
    mut send: Send
    --- The API's origin and path prefix, without a trailing "/": where the token goes, so it stays as made.
    base: string
    --- The token, for the calls of [`cosmic.github`]; "" for none.
    token: string
    --- What uploads an asset and what downloads one: [`Github.Options`]'s,
    --- which a test sets.
    mut request?: Github.Request
    mut download?: Github.Download
    --- The monotonic clock, in nanoseconds, that a paginated call's
    --- deadline is measured on; [`Clock.monotonic_ns`] where nil. A test
    --- sets it to step time by hand.
    now_ns?: function(): integer
  end
  --- What a test changes about [`GithubApi.live`]: `script` holds one
  --- list of canned replies ([`cosmic.http`]'s `script`) for each call
  --- of `send`, in order (a call past its end gets none, and
  --- fails without connecting), and `sent` is given what each
  --- `send` wrote to its connection.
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

--- The origin of `url`, as one string that equals another's only when
--- scheme, host and port do: the port is the scheme's default where the
--- URL names none, and an IPv6 host is bracketed. Nil and why for a URL
--- that does not parse or has a scheme with no default port.
local function origin_of(url: string): string?, string
  local parts, why = Url.parse(url)
  if parts == nil then return nil, tostring(why) end
  local port = parts.port or default_ports[parts.scheme]
  if port == nil then return nil, "the scheme " .. parts.scheme .. " has no default port" end
  local host = if parts.host:find(":", 1, true) then ("[" .. parts.host .. "]") else parts.host end
  return parts.scheme .. "://" .. host .. ":" .. tostring(port), ""
end

--- GitHub's explanation in an error response's body: its `message`, or "".
local function message_of(body: string): string
  local decoded, _ = Json.decode_object(body)
  local message = decoded and decoded["message"]
  if message is string then return message end
  return ""
end

--- A client of the API for `env`: its token from `GH_TOKEN`, else
--- `GITHUB_TOKEN`, and its address from `GITHUB_API_URL` (api.github.com
--- by default). Nil and why where there is no token.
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
  -- A call past the end of a test's script gets an empty one, which
  -- fails at once, never the network: a test's host need not resolve
  -- api.test, and a loaded macOS runner took past a test's 10 s to say
  -- it could not.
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
    -- A redirect (a renamed repository's 301, say) fails the call rather
    -- than being followed: the token must not follow one. `classical`:
    -- api.github.com offered no hybrid ML-KEM key exchange (2026-12-08), which a
    -- connection takes by default (the driver ran classical TLS before
    -- the pin took strict TLS), so without it every call fails.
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

--- What `reply` to a `method` request for `path` says of a refusal, as an error: the request, the status and
--- GitHub's message.
function GithubApi.refused(method: string, path: string, reply: GithubApi.Reply): string
  local said = message_of(reply.body)
  if said ~= "" then said = ": " .. said end
  return method .. " " .. path .. ": HTTP " .. tostring(reply.status) .. said
end

local function succeeded(reply: GithubApi.Reply): boolean
  return reply.status >= 200 and reply.status <= 299
end

--- The body of GitHub's response to a GET of `path` (relative to the API,
--- as "repos/o/r/actions/runs"), JSON text. Nil and why where there is
--- none or its status is not 2xx, the why naming the request, the
--- status and GitHub's message. A request that takes longer than
--- `seconds` (a minute where nil) fails.
function GithubApi.get(client: GithubApi.Client, path: string, seconds?: integer): string?, string
  local reply, why = client.send(request_for(client, "GET", path, seconds))
  if reply == nil then return nil, "GET " .. path .. ": " .. why end
  if not succeeded(reply) then return nil, GithubApi.refused("GET", path, reply) end
  return reply.body, ""
end

--- The URL the `Link` header's `rel="next"` names, nil where it has none.
local function next_link(link: string?): string?
  for target, params in (link or ""):gmatch("<([^>]*)>([^<]*)") do
    for param in params:gmatch("[^;,]+") do
      if param:match('^%s*rel%s*=%s*"?next"?%s*$') then return target end
    end
  end
  return nil
end

--- A GET that cannot loop for ever on a `Link` that points to itself.
local max_pages <const> = 1000

--- Every page of the list at `path`, as `get` asks the first and the
--- `Link` header's `rel="next"` URLs name the rest, each page decoded
--- (an object or an array; the pages received are their JSON text). Nil and why where a request fails, a page is
--- not JSON, or the list runs past 1000 pages. A next URL on another
--- origin than the API's is refused by `send`, so it fails the listing
--- and never receives the token. `seconds` (a minute where nil) bounds
--- the whole listing: each request gets the time left of it, and none
--- starts once it has run out.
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

--- One request of `method` to `path`, its body `value` as JSON where it
--- is not nil: the response whatever its status, so a caller can read a
--- refusal, or nil and why none came. A request that takes longer than
--- `seconds` (a minute where nil) fails.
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

--- The JSON object of GitHub's response to a `method` request to `path`
--- with `value` as its body ([`GithubApi.request`]), as its text: nil
--- and why where there is none, its status is not 2xx or its body is no
--- object, the why naming the request, the status and GitHub's message.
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

--- The repository `name` (`owner/repo`) on the API of `client`.
local function repository_of(client: GithubApi.Client, name: string): Github.Repository
  local owner, repo = name:match("^([^/]+)/([^/]+)$")
  assert(owner ~= nil and repo ~= nil, "not a repository: " .. name)
  return { owner = owner, name = repo, url = "", host = "", api = client.base }
end

--- Uploads `bytes` as the asset `name` of the release `release` (its id) of
--- `repository`: true, or false and why. The asset's type is
--- `content_type`, application/octet-stream where nil. A name the release
--- holds already fails, as GitHub's 422.
function GithubApi.upload(client: GithubApi.Client, repository: string, release: integer, name: string,
                          bytes: string, content_type?: string): boolean, string
  local held: Github.Release = { id = release, tag = "", name = "", draft = true, prerelease = false, target = "",
    url = "", upload_url = "", assets = {} }
  local made, why = Github.upload_asset(client.token, repository_of(client, repository), held, name, bytes,
    { timeout_ns = upload_ns, api = client.base, request = client.request }, content_type)
  if made == nil then return false, tostring(why) end
  return true, ""
end

--- Downloads the asset `name` of a release of `repository`, whose id is
--- `id`, to the file `to`: true, or false and why.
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
