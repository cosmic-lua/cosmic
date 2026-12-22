--- A test fixture: the calls of [`cosmic.http`] over
--- [`Http.Options.script`], each made twice, through the HTTP/1.1 client
--- in Teal and then through curl. It raises where the two disagree on
--- what came back, the kind of the failure or, for [`Both.open`], what
--- was sent, and returns what curl made of it, so a test of the one is a
--- test of both. A call with no script goes through curl each time.

local Client = require("internal.cosmic.http_client")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Stream = require("cosmic.stream")

local record Both
end

--- What one client made of a call.
local record Outcome
  --- What it raised, without where.
  raised?: string
  --- The kind of its failure.
  kind?: string
  status?: integer
  url?: string
  headers?: {string:string}
  body?: string
  --- Every line it sent, sorted.
  lines?: string
end

--- `sent` with what the clients may differ in put aside: the order of
--- the lines, the blank before an empty value, curl's Expect, and a
--- host's case and default port, which curl sends as the URL has them.
local function lines_of(sent: string): string
  local lines: mut {string} = {}
  for line in (sent:gsub("\r\n[Ee]xpect: 100%-continue\r\n", "\r\n") .. "\r\n"):gmatch("(.-)\r\n") do
    local host = line:match("^Host: (.*)$")
    lines[#lines + 1] = if host ~= nil then "Host: " .. host:lower():gsub(":80$", "") else (line:gsub("^([%w-]+):%s*", "%1: ")) end
  end
  table.sort(lines)
  return table.concat(lines, "\n")
end

--- Runs `call` with the client in Teal, or curl.
local function with(teal: boolean, call: function())
  local before = Client.teal
  Client.teal = teal
  local ran, raised = pcall(call)
  Client.teal = before
  if not ran then error(raised, 0) end
end

--- What `call` makes of a request through the client in Teal.
local function teal(call: function(): Outcome): Outcome
  local out: Outcome? = nil
  local ran, raised = pcall(with, true, function() out = call() end)
  if ran then return out! end
  return { raised = (tostring(raised):gsub("^.-:%d+: ", "")) }
end

--- Raises where `value` is not `want`, saying of what.
local function same(what: string, value: any, want: any)
  if value ~= want then
    error(("the clients differ in the %s: Teal %s, curl %s"):format(what, tostring(value), tostring(want)), 0)
  end
end

--- `url` with its host in lower case and no port that is the scheme's.
local function shown(url: string): string
  local origin, rest = url:match("^(%a+://[^/]*)(.*)$")
  if origin == nil then return url end
  return (origin:lower():gsub("^(http://.*):80$", "%1")) .. (rest or "")
end

--- Raises where the clients differ: `a` is what Teal made, and `b` curl.
local function agree(a: Outcome, b: Outcome)
  same("raise", a.raised, b.raised)
  same("failure's kind", a.kind, b.kind)
  same("status", a.status, b.status)
  -- curl keeps a host's case and a port that is the scheme's own.
  same("url", a.url and shown(a.url), b.url and shown(b.url))
  same("body", a.body, b.body)
  local x, y = a.headers or {}, b.headers or {}
  for name, value in pairs(x) do
    same("header " .. name, value, y[name])
  end
  for name, value in pairs(y) do
    same("header " .. name, x[name], value)
  end
  if a.lines ~= nil and b.lines ~= nil then same("request", a.lines, b.lines) end
end

--- The outcome of a whole body, or its failure.
local function of_body(got: Http.Body?, why: Failure?): Outcome
  if got == nil then return { kind = why!.kind } end
  return { status = got.status, headers = got.headers, body = got.body }
end

--- Calls `call` through curl, held to `a`, what Teal made of it: what it
--- raises goes on.
local function curl(a: Outcome, call: function(): Outcome)
  local out: Outcome? = nil
  local ran, raised = pcall(with, false, function() out = call() end)
  if not ran then
    agree(a, { raised = (tostring(raised):gsub("^.-:%d+: ", "")) })
    error(raised, 0)
  end
  agree(a, out!)
end

--- The outcome of an open whose body is read to its end.
local function of_response(got: Http.Response?, why: Failure?): Outcome
  if got == nil then return { kind = why!.kind } end
  local held <close>: Http.Response = got
  local sent = lines_of(held:sent())
  local body, short = Stream.read_all(held)
  return { status = held.status, url = held.url, headers = held.headers, lines = sent, body = body,
    kind = if body == nil then short.kind else nil end }
end

--- [`Http.open`] of both, and once more of curl, whose response, not yet
--- read, is the one returned.
function Both.open(url: string, opts: Http.OpenOptions): (Http.Response) | (nil, Failure)
  local a = teal(function(): Outcome
    local got, why = Http.open(url, opts)
    return of_response(got, why)
  end)
  curl(a, function(): Outcome
    local got, why = Http.open(url, opts)
    return of_response(got, why)
  end)
  local opened: Http.Response? = nil
  local failure: Failure? = nil
  with(false, function() opened, failure = Http.open(url, opts) end)
  local made = opened
  if made ~= nil then return made end
  return nil, failure!
end

--- Runs `call` with curl as the client, for what it alone does.
function Both.by_curl(call: function())
  with(false, call)
end

--- [`Http.get`] of both.
function Both.get(url: string, opts: Http.GetOptions): (Http.Body) | (nil, Failure)
  local a = teal(function(): Outcome
    local got, why = Http.get(url, opts)
    return of_body(got, why)
  end)
  local got: Http.Body? = nil
  local failure: Failure? = nil
  curl(a, function(): Outcome
    got, failure = Http.get(url, opts)
    return of_body(got, failure)
  end)
  local made = got
  if made ~= nil then return made end
  return nil, failure!
end

--- [`Http.request`] of both.
function Both.request(method: string, url: string, opts: Http.RequestOptions): (Http.Body) | (nil, Failure)
  local a = teal(function(): Outcome
    local got, why = Http.request(method, url, opts)
    return of_body(got, why)
  end)
  local got: Http.Body? = nil
  local failure: Failure? = nil
  curl(a, function(): Outcome
    got, failure = Http.request(method, url, opts)
    return of_body(got, failure)
  end)
  local made = got
  if made ~= nil then return made end
  return nil, failure!
end

return Both
