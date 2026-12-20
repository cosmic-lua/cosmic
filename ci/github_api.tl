--- A small client of GitHub's REST API over [`cosmic.http`], for the CI
--- driver in place of the `gh` CLI.
---
--- A [`GithubApi.Client`] holds two functions the live one fills over
--- [`cosmic.http`], so a test can take the responses from a table
--- instead. `send` makes one request to the API and never follows a
--- redirect. `fetch` downloads one URL the API redirected to, and is
--- never given the token.
---
--- The token goes only to the API's own origin, `GITHUB_API_URL`'s, and
--- to the one origin GitHub takes release assets on ([`GithubApi.upload`]):
--- a download takes the API's redirect by hand and fetches its `Location`
--- without it, since that URL is a signed link to another host.
-- TODO: call cosmic.github's release calls (latest_release, release_by_tag, download_asset, create_release,
-- upload_asset, delete_asset, publish_release) in place of this client's own, once ci/cosmic-driver.pin names a
-- release that holds them.
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local type Failure = require("cosmic.failure")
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
    --- Whether `url` is on the client's upload origin, not the API's.
    upload?: boolean
  end
  --- A response, whatever its status; `headers` are keyed by lowercased name.
  record Reply
    status: integer
    headers: {string:string}
    body: string
  end
  --- Sends `request`; the response, or nil and why none came.
  type Send = function(Request): Reply?, string
  --- Downloads `url`, a link the API gave, to `path`: true, or false and why.
  type Fetch = function(url: string, path: string): boolean, string
  record Client
    mut send: Send
    mut fetch: Fetch
    --- The API's origin and path prefix, without a trailing "/".
    mut base: string
    --- The origin release assets are uploaded to, as `upload` compares it:
    --- uploads.github.com for api.github.com, uploads.<x> for api.<x>
    --- (a data-residency host), and the API's own for an Enterprise
    --- Server's. Nil on a client made by hand that never uploads.
    upload_origin?: string
    --- What precedes `/repos/` in an upload's path: "" on the hosts
    --- above, "/api/uploads" on an Enterprise Server.
    upload_path?: string
    --- The monotonic clock, in nanoseconds, that a paginated call's
    --- deadline is measured on; [`Clock.monotonic_ns`] where nil. A test
    --- sets it to step time by hand.
    now_ns?: function(): integer
  end
  --- What a test changes about [`GithubApi.live`]: `script` holds one
  --- list of canned replies ([`cosmic.http`]'s `script`) for each call
  --- of `send` or `fetch`, in order (a call past its end gets none, and
  --- fails without connecting), and `sent` is given what each
  --- `send` wrote to its connection.
  record Live
    script?: {{string}}
    sent?: function(text: string)
    --- Downloads in place of [`Http.download`], to see what a
    --- download is given.
    download?: function(url: string, path: string, opts?: Http.Options): (true) | (false, Failure)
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
--- The redirects a download follows after the API's own, all without
--- the token.
local download_redirects <const> = 3
local redirect_statuses: {integer:boolean} = { [301] = true, [302] = true, [303] = true,
  [307] = true, [308] = true }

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

--- Where release assets are uploaded to: the origin and the path that precedes `/repos/`.
local record Uploads
  origin: string
  path: string
end

--- Where `base`'s API takes release uploads: the origin and the path that
--- precedes `/repos/`. An `api.` host's sibling is `uploads.`; any other
--- host (Enterprise Server) serves them itself under /api/uploads.
local function uploads_of(base: string): Uploads?, string
  local parts, why = Url.parse(base)
  if parts == nil then return nil, tostring(why) end
  local host, prefix = parts.host, "/api/uploads"
  if host:sub(1, 4) == "api." then host, prefix = "uploads." .. host:sub(5), "" end
  local authority = if host:find(":", 1, true) then ("[" .. host .. "]") else host end
  local port = parts.port
  if port then authority = authority .. ":" .. tostring(port) end
  local origin, trouble = origin_of(parts.scheme .. "://" .. authority)
  if origin == nil then return nil, trouble end
  return { origin = origin, path = prefix }, ""
end

--- Whether `path` is a release's assets under `prefix`:
--- `<prefix>/repos/<owner>/<repo>/releases/<digits>/assets`, no segment
--- of it a dot or two, written plain or percent-escaped.
local function is_assets_path(path: string, prefix: string): boolean
  if path:sub(1, #prefix) ~= prefix then return false end
  local owner, repo = path:sub(#prefix + 1):match("^/repos/([^/]+)/([^/]+)/releases/%d+/assets$")
  if owner == nil or repo == nil then return false end
  for _, segment in ipairs({ owner, repo }) do
    local plain = segment:lower():gsub("%%2e", ".")
    if plain == "." or plain == ".." then return false end
  end
  return true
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
  local uploads, uploads_trouble = uploads_of(base)
  assert(uploads ~= nil, uploads_trouble)
  local upload_origin, upload_path = uploads.origin, uploads.path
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
    if target ~= api_origin and not (request.upload == true and target == upload_origin) then
      return nil, "refusing to send the token to " .. tostring(target or request.url)
    end
    if target ~= api_origin then
      -- Only a release's assets take the token on the upload origin.
      local parts, _ = Url.parse(request.url)
      if parts == nil or parts.userinfo ~= nil or parts.fragment ~= nil or
          not is_assets_path(parts.path, upload_path) then
        return nil, "refusing to send the token to " .. request.url
      end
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

  local function fetch(url: string, path: string): boolean, string
    local opts: Http.DownloadOptions = { headers = { ["User-Agent"] = user_agent },
      redirect_protocols = { "https" }, max_redirects = download_redirects,
      timeout_ns = download_ns, script = script(), classical = true }
    -- Each is read as `== true`: the pinned release's Http.download fails with false, the tree's with nil.
    local downloaded = false
    local failed: Failure? = nil
    if test ~= nil and test.download ~= nil then
      local done, trouble = test.download(url, path, opts)
      downloaded, failed = done == true, trouble
    else
      local done, trouble = Http.download(url, path, opts)
      downloaded, failed = done == true, trouble
    end
    if downloaded then return true, "" end
    if failed == nil then return false, "the download failed and said no why" end
    -- The URL is a signed link, so it stays out of the message.
    local status = failed.code
    if failed.kind == "library" and status ~= nil then return false, "HTTP " .. tostring(status) end
    return false, tostring(failed)
  end

  return { send = send, fetch = fetch, base = base, upload_origin = upload_origin,
    upload_path = upload_path }, ""
end

local function request_for(client: GithubApi.Client, method: string, path: string,
                           seconds?: integer): GithubApi.Request
  return { method = method, url = client.base .. "/" .. path, headers = {},
    timeout_ns = seconds and Clock.seconds(seconds) or nil }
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
  local deadline = now() + (seconds and Clock.seconds(seconds) or request_ns)
  local url = request_for(client, "GET", path, seconds).url
  local seen: mut {string:boolean} = { [url] = true }
  local limit = tostring(max_pages)
  for number = 1, max_pages do
    local label = path
    if number ~= 1 then label = path .. " (page " .. tostring(number) .. ")" end
    local left = deadline - now()
    if left <= 0 then return nil, "GET " .. label .. ": the listing's time ran out" end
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

--- Deletes `path` (relative to the API): true, or false and why, naming
--- the request, the status and GitHub's message where it is not 2xx. A
--- request that takes longer than `seconds` (a minute where nil) fails.
function GithubApi.delete(client: GithubApi.Client, path: string, seconds?: integer): boolean, string
  local reply, why = client.send(request_for(client, "DELETE", path, seconds))
  if reply == nil then return false, "DELETE " .. path .. ": " .. why end
  if not succeeded(reply) then return false, GithubApi.refused("DELETE", path, reply) end
  return true, ""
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
    return nil, method .. " " .. path .. ": no JSON object: " .. tostring(trouble)
  end
  return reply.body, ""
end

--- Uploads `bytes` as the asset `name` of the release `upload_url`, the
--- `upload_url` field GitHub gives it, names: true, or false and why. The
--- token goes to this one origin besides the API's, so the URL must be
--- the client's upload origin's, with no credentials, query or fragment,
--- and the path of a release's assets; any other is refused with nothing
--- sent. The asset's type is `content_type`, application/octet-stream
--- where nil. A name the release holds already fails, as GitHub's 422.
function GithubApi.upload(client: GithubApi.Client, upload_url: string, name: string,
                          bytes: string, content_type?: string): boolean, string
  local upload_origin, upload_path = client.upload_origin, client.upload_path
  if upload_origin == nil or upload_path == nil then
    return false, "upload: the client has no upload origin"
  end
  local url = (upload_url:gsub("{[^}]*}$", ""))
  local parts, why = Url.parse(url)
  if parts == nil then return false, "upload URL: " .. tostring(why) end
  local path = parts.path
  local url_origin, _ = origin_of(url)
  if url_origin ~= upload_origin or parts.userinfo ~= nil or parts.query ~= nil or
      parts.fragment ~= nil or not is_assets_path(path, upload_path) then
    return false, "refusing to upload to " .. url .. ": not a release's assets on the upload origin"
  end
  if name == "" then return false, "upload: no asset name" end
  local reply, trouble = client.send({ method = "POST", url = url .. "?name=" .. Url.escape(name),
    headers = { ["Content-Type"] = content_type or "application/octet-stream" }, body = bytes,
    timeout_ns = upload_ns, upload = true })
  if reply == nil then return false, "POST " .. path .. " (" .. name .. "): " .. trouble end
  if reply.status == 201 then return true, "" end
  local said = GithubApi.refused("POST", path .. " (" .. name .. ")", reply)
  if reply.status == 422 and reply.body:find("already_exists", 1, true) ~= nil then
    said = said .. " (the release holds an asset of that name)"
  end
  return false, said
end

--- Downloads what the API serves at `path` (a redirect to a file, as an
--- artifact's `.../zip`, or a release asset's, asked for with `accept`
--- "application/octet-stream") to the file `to`: true, or false and why.
--- The API must respond with a redirect to an https URL, which is fetched
--- without the token; where `accept` is given the response may instead be
--- the bytes, written whole.
function GithubApi.download(client: GithubApi.Client, path: string, to: string,
                            accept?: string): boolean, string
  local request = request_for(client, "GET", path)
  if accept then request.headers["Accept"] = accept end
  local reply, why = client.send(request)
  if reply == nil then return false, "GET " .. path .. ": " .. why end
  if redirect_statuses[reply.status] ~= true then
    if reply.status >= 200 and reply.status <= 299 then
      -- Asked for as bytes, a file may come in the response itself, as it
      -- may as a redirect: GitHub's documentation allows both.
      if accept then
        local written, trouble = Fs.write(to, reply.body)
        if not written then return false, "GET " .. path .. ": " .. tostring(trouble) end
        return true, ""
      end
      return false, "GET " .. path .. ": HTTP " .. tostring(reply.status) .. " with no redirect to a file"
    end
    return false, GithubApi.refused("GET", path, reply)
  end
  local location = reply.headers["location"]
  local status = tostring(reply.status)
  local parts: Url.Parts? = nil
  if location ~= nil then
    local parsed, _ = Url.parse(location)
    parts = parsed
  end
  if location == nil or parts == nil or parts.scheme ~= "https" then
    return false, "GET " .. path .. ": HTTP " .. status ..
      " redirects somewhere other than an https URL"
  end
  local fetched, trouble = client.fetch(location, to)
  if not fetched then return false, "GET " .. path .. ": " .. trouble end
  return true, ""
end

return GithubApi
