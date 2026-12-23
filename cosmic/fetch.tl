--- @public
--- One HTTP request, for a program that reads a page or an API as data: it follows no redirect, fails on a status of
--- 400 or more as `curl -f` does, and cuts a long body:
---
---     local Fetch = require("cosmic.fetch")
---     local got = assert(Fetch.request("https://example.com/"))
---     print(got.status, #got.body)
---
--- A status of 400 or more fails, with the method, URL, status and the start of the body, unless the request asks for
--- any status: a program that reads an error's body as data asks for it. It takes http and https alone, and a 3xx is
--- returned, its `location` header with it: a program that follows it makes a new call. It reads at most
--- [`Fetch.MOST_BYTES`] of a body, which keeps what a program prints or returns within a reply, and takes at most
--- [`Fetch.MOST_SECONDS`]. Where it may connect is the sandbox's to say, as for any connection of a program, and
--- [`Fetch.Options.public_only`]'s: in a sandbox with no network it reaches none, and cosmic agent's with --network
--- refuses loopback, private, link-local and the host's own addresses, whatever a name resolves to, but an address
--- --connect names. [`cosmic.http`] is the
--- fuller client (redirects, retries, downloads).

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Stream = require("cosmic.stream")
local Url = require("cosmic.url")

local record Fetch
  --- What came back.
  record Response
    --- The HTTP status.
    status: integer
    --- The headers, keyed by lower-case name.
    headers: {string: string}
    --- The body, its bytes as sent.
    body: string
    --- Whether the body was longer than [`Fetch.MOST_BYTES`], and cut there.
    cut: boolean
  end

  --- What a request may ask for besides its URL.
  record Options
    --- The method: GET by default, POST where there is a body.
    method?: string
    --- Request headers, name to value.
    headers?: {string: string}
    --- The request body.
    body?: string
    --- How long the request may take, in seconds: 30 by default, at most [`Fetch.MOST_SECONDS`].
    timeout?: integer
    --- Whether a status of 400 or more is returned, in place of failing.
    any_status?: boolean
    --- Whether to connect to a public address alone, for a URL that is not trusted ([`Http.Options.public_only`]).
    public_only?: boolean
    --- Tests only: canned replies in place of the network ([`Http.Options.script`]).
    script?: {string}
  end

  --- The most bytes of a body returned, which keeps a program that prints or returns one within its reply.
  MOST_BYTES: integer
  --- The most seconds one request may take.
  MOST_SECONDS: integer
end

Fetch.MOST_BYTES = 384 * 1024
Fetch.MOST_SECONDS = 120

--- The response to a request of `url`, made as `options` say, or why there is none.
function Fetch.request(url: string, options?: Fetch.Options): (Fetch.Response) | (nil, Failure)
  local o: Fetch.Options = options or {}
  local scheme = url:match("^(%a[%w+.-]*):")
  if scheme == nil or (scheme:lower() ~= "http" and scheme:lower() ~= "https") then
    return nil, Failure.new("fetch: " .. Url.without_userinfo(url) .. ": give an http or https URL")
  end
  local seconds = o.timeout or 30
  if seconds < 1 or seconds > Fetch.MOST_SECONDS then
    return nil, Failure.new("fetch: timeout is " .. tostring(seconds) .. ": give 1 to " .. tostring(Fetch.MOST_SECONDS))
  end
  local res, why = Http.open(url, { method = o.method, headers = o.headers, body = o.body, follow = false,
    fail_status = o.any_status ~= true, timeout_ns = Clock.seconds(seconds), script = o.script,
    public_only = o.public_only })
  if res == nil then
    if why.code ~= nil and why.kind == "library" then
      return nil, Failure.new("fetch: " .. why.message .. "; give {any_status = true} to read the response as a value")
    end
    return nil, Failure.new("fetch: " .. Url.without_userinfo(url) .. ": " .. tostring(why))
  end
  -- One byte past the most tells a body that is longer from one that is just so long.
  local body, read_why = Stream.read_up_to(res, Fetch.MOST_BYTES + 1)
  local _, _ = res:close()
  if body == nil then
    return nil, Failure.new("fetch: " .. Url.without_userinfo(url) .. ": " .. tostring(read_why))
  end
  local cut = #body > Fetch.MOST_BYTES
  if cut then body = body:sub(1, Fetch.MOST_BYTES) end
  return { status = res.status, headers = res.headers, body = body, cut = cut }
end

return Fetch
