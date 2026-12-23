--- @public
--- One HTTP request, for a program that reads a page or an API as data: it follows no redirect, fails on a status of
--- 400 or more as `curl -f` does, and cuts a long body:
---
---     local Fetch = require("cosmic.fetch")
---     local got = assert(Fetch.request("https://example.com/"))
---     print(got.status, #got.body)
---
--- A status of 400 or more fails, with the method, URL, status and the start of the body, unless the request asks for
--- `fail_status = false`: a program that reads an error's body as data asks for it. It takes http and https alone, and a 3xx is
--- returned, its `location` header with it: a program that follows it makes a new call. It reads at most
--- [`Fetch.MOST_BYTES`] of a body, which keeps what a program prints or returns within a reply, and takes at most
--- [`Fetch.MOST_TIMEOUT_NS`]. Where it may connect is the sandbox's to say, as for any connection of a program, and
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
  --- What a request may ask for besides its URL.
  record Options
    --- The method: GET by default, POST where there is a body.
    method?: string
    --- Request headers, name to value.
    headers?: {string: string}
    --- The request body.
    body?: string
    --- How long the request may take, in nanoseconds ([`Clock.seconds`]): 30 seconds by default, at most
    --- [`Fetch.MOST_TIMEOUT_NS`].
    timeout_ns?: integer
    --- Whether a status of 400 or more fails: true by default.
    fail_status?: boolean
    --- Whether to connect to a public address alone, for a URL that is not trusted ([`Http.Options.public_only`]).
    public_only?: boolean
    --- Tests only: canned replies in place of the network ([`Http.Options.script`]).
    script?: {string}
  end

  --- The most bytes of a body returned, which keeps a program that prints or returns one within its reply.
  MOST_BYTES: integer
  --- The longest one request may take, in nanoseconds: 120 seconds.
  MOST_TIMEOUT_NS: integer
end

Fetch.MOST_BYTES = 384 * 1024
Fetch.MOST_TIMEOUT_NS = Clock.seconds(120)

--- The reply to a request of `url`, made as `opts` say, or why there is none.
function Fetch.request(url: string, opts?: Fetch.Options): (Http.Reply) | (nil, Failure)
  local o: Fetch.Options = opts or {}
  local scheme = url:match("^(%a[%w+.-]*):")
  if scheme == nil or (scheme:lower() ~= "http" and scheme:lower() ~= "https") then
    return nil, Failure.new("fetch: " .. Url.without_userinfo(url) .. ": give an http or https URL")
  end
  local timeout_ns = o.timeout_ns or Clock.seconds(30)
  if timeout_ns < 1 or timeout_ns > Fetch.MOST_TIMEOUT_NS then
    return nil, Failure.new("fetch: timeout_ns is " .. tostring(timeout_ns) .. ": give 1 to " ..
        tostring(Fetch.MOST_TIMEOUT_NS) .. " nanoseconds, as Clock.seconds(30)")
  end
  local res, why = Http.open(url, { method = o.method, headers = o.headers, body = o.body, follow = false,
    fail_status = o.fail_status ~= false, timeout_ns = timeout_ns, script = o.script,
    public_only = o.public_only })
  if res == nil then
    if why.code ~= nil and why.kind == "library" then
      return nil, Failure.new("fetch: " .. why.message .. "; give {fail_status = false} to read the response as a value")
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
  return { status = res.status, headers = res.headers, body = body, cut = if cut then true else nil end }
end

return Fetch
