--- One client of a JSON API that takes a bearer token, as GitHub's and Tailscale's do: it sends a request that follows
--- no redirect, cuts the token out of a transport's error, refuses a status the caller does not take, and reads the
--- reply's JSON. An error names the method and the path, never the token or what was sent.

local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Json = require("cosmic.json")

local record JsonApi
  --- What sends a request: [`Http.request`] is one.
  type Request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
  --- A request to the API.
  record Ask
    --- What each failure's message starts with: `github`.
    module: string
    --- The method: `GET`.
    method: string
    --- The whole URL.
    url: string
    --- What an error names after the method: the path, `/user`.
    label: string
    --- The bearer token: none is sent for `""`.
    token: string
    --- What the reply should be: `application/json` when nil.
    accept?: string
    --- More headers.
    headers?: {string:string}
    --- The body, as text.
    body?: string
    --- The body's Content-Type: `application/json` when nil.
    content_type?: string
    --- How long the request may take.
    timeout_ns: integer
    --- Sends it: [`Http.request`] when nil.
    request?: Request
    --- [`Http.Options.classical`].
    classical?: boolean
    --- The most bytes of the reply read: [`Http.request`]'s limit when nil.
    max_bytes?: integer
    --- The statuses taken: any when nil.
    want?: {integer}
    --- The failure for a status not in `want`, given `what` (`GET /user`) and the reply: one that names the status
    --- when nil.
    refused?: function(what: string, response: Http.Reply): Failure
  end
end

--- `text` with each `secret` in it cut out: the same where `secret` is `""`.
function JsonApi.scrub(text: string, secret: string): string
  if secret == "" then return text end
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

--- Whether `status` is one of `want`, or `want` is nil.
local function takes(want: {integer}?, status: integer): boolean
  if want == nil then return true end
  for _, w in ipairs(want) do
    if w == status then return true end
  end
  return false
end

--- How the API answered `ask`, or a failure where the request could not be made or its status is not one `ask`
--- takes.
function JsonApi.send(ask: JsonApi.Ask): (Http.Reply) | (nil, Failure)
  local headers: mut {string:string} = { Accept = ask.accept or "application/json", ["User-Agent"] = "cosmic" }
  -- A token's Authorization and a body's Content-Type go over the caller's headers.
  for name, value in pairs(ask.headers or {}) do
    headers[name] = value
  end
  if ask.token ~= "" then headers["Authorization"] = "Bearer " .. ask.token end
  if ask.body ~= nil then headers["Content-Type"] = ask.content_type or "application/json" end
  local send: JsonApi.Request = ask.request or Http.request
  local what = ask.method .. " " .. ask.label
  local response, trouble = send(ask.method, ask.url, { headers = headers, timeout_ns = ask.timeout_ns,
    body = ask.body, follow = false, classical = ask.classical, max_bytes = ask.max_bytes })
  if response == nil then
    return nil, Failure.new(ask.module .. ": " .. what .. ": " .. JsonApi.scrub(tostring(trouble), ask.token))
  end
  if not takes(ask.want, response.status) then
    if ask.refused ~= nil then return nil, ask.refused(what, response) end
    return nil, Failure.new(ask.module .. ": " .. what .. ": status " .. tostring(response.status))
  end
  return response
end

--- The JSON of `response` to `what` (`GET /user`) of `module`'s: `{}`
--- for a 204, whatever its body, and for an empty body where `blank`
--- (some APIs answer a change so); else an empty body is not JSON.
function JsonApi.value(module: string, what: string, response: Http.Reply, blank?: boolean): (Json.Value) | (nil, Failure)
  if response.status == 204 or (blank == true and response.body:find("^%s*$") ~= nil) then
    local none: {string: Json.Value} = {}
    return none
  end
  local value, bad = Json.decode(response.body)
  if value == nil then
    return nil, Failure.new(module .. ": " .. what .. ": the reply is not JSON: " .. tostring(bad))
  end
  return value
end

--- `value`, the reply to `what` of `module`'s, as a JSON object.
function JsonApi.object(module: string, what: string, value: Json.Value): ({string: Json.Value}) | (nil, Failure)
  local object = Json.object_of(value)
  if object == nil then
    return nil, Failure.new(module .. ": " .. what .. ": the reply is not a JSON object")
  end
  return object
end

return JsonApi
