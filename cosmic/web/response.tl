--- Constructors for the [`Web.Response`] a handler returns, and the helpers
--- that read and add its headers. A constructor builds the table the
--- server expects and touches no connection.

local Fields = require("cosmic.http.fields")
local Html = require("cosmic.html")
local Json = require("cosmic.json")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Types = require("cosmic.web.types")
local Url = require("cosmic.url")

--- What [`Web.abort`] raises, for the exception layer to turn into a
--- response. A class, so the exception layer tells it from any other raise.
local class Abort
  --- The status to respond with.
  status: integer
  --- What to tell the client, or nil.
  detail?: string
  --- More members of a problem body.
  extra?: {string: Json.Value}
  --- Headers set on the response, whichever error page is sent.
  headers?: {string: string}
end

local record Response
  --- What [`Web.abort`] raises.
  type Abort = Abort
end

local REDIRECTS <const>: {integer:boolean} = {
  [301] = true, [302] = true, [303] = true, [307] = true, [308] = true,
}

--- The name under which `headers` holds `name`, in any case, or nil.
local function key_of(headers: {string: string | {string}}, name: string): string?
  return Fields.names(headers, name)[1]
end

--- Sets header `name` of `res` to a string or a list, replacing any existing header with the same name regardless of
--- case.
local function put(res: Types.Response, name: string, value: string | {string})
  local headers: mut {string: string | {string}} = {}
  local want = name:lower()
  for key, held in pairs(res.headers or {}) do
    if key:lower() ~= want then headers[key] = held end
  end
  res.headers = headers
  if value is string then
    headers[name] = value
  else
    local copy: mut {string} = {}
    for i, line in ipairs(value) do
      copy[i] = line
    end
    headers[name] = copy
  end
end

--- See [`Web.header`].
function Response.header(res: Types.Response, name: string): string?
  local headers = res.headers
  if headers == nil then return nil end
  local key = key_of(headers, name)
  if key == nil then return nil end
  local value = headers[key]
  if value == nil then return nil end
  if value is string then return value end
  return value[1]
end

--- See [`Web.set_header`].
function Response.set_header(res: Types.Response, name: string, value: string)
  if name:lower() == "set-cookie" then
    error("web: set_header on Set-Cookie would replace every cookie; use add_header", 2)
  end
  put(res, name, value)
end

--- See [`Web.copy`].
function Response.copy(res: Types.Response): Types.Response
  local headers: mut {string: string | {string}} = {}
  for name, value in pairs(res.headers or {}) do
    if value is string then
      headers[name] = value
    else
      local lines: mut {string} = {}
      for i, line in ipairs(value) do
        lines[i] = line
      end
      headers[name] = lines
    end
  end
  return { status = res.status, headers = headers, body = res.body, length = res.length, close = res.close,
    until_gone = res.until_gone, upgrade = res.upgrade }
end

--- See [`Web.add_header`].
function Response.add_header(res: Types.Response, name: string, value: string)
  local headers: mut {string: string | {string}} = {}
  for each, held in pairs(res.headers or {}) do
    headers[each] = held
  end
  res.headers = headers
  local key = key_of(headers, name)
  if name:lower() == "vary" then
    Fields.vary(headers, value)
    return
  end
  if key == nil then
    headers[name] = value
    return
  end
  local old = headers[key]
  if old == nil then
    headers[key] = value
  elseif old is string then
    headers[key] = { old, value }
  else
    local lines: mut {string} = table.move(old, 1, #old, 1, {})
    lines[#lines + 1] = value
    headers[key] = lines
  end
end

--- Returns `why` from [`Json.encode`] without its leading "json: " prefix.
local function unprefixed(why: string): string
  return (why:gsub("^json: ", ""))
end

--- Raises for the constructor's caller if `status` is not an integer from 200 to 999, the range [`Server.Reply`]
--- accepts.
local function check_status(status: integer, level: integer)
  if status < 200 or status > 999 then
    error("web: a response's status must be an integer from 200 to 999, not " .. tostring(status), level)
  end
end

--- Applies `opts` to `res`.
local function finish(res: Types.Response, opts: Types.ResponseOptions?): Types.Response
  if opts == nil then return res end
  local status = opts.status
  if status ~= nil then
    check_status(status, 4)
    res.status = status
  end
  local close = opts.close
  if close ~= nil then res.close = close end
  local length = opts.length
  if length ~= nil then res.length = length end
  local headers = opts.headers
  if headers ~= nil then
    for name, value in pairs(headers) do
      put(res, name, value)
    end
  end
  return res
end

--- See [`Web.html`].
function Response.html(body: Html.SafeHtml, opts?: Types.ResponseOptions): Types.Response
  return finish({ status = 200, headers = { ["Content-Type"] = "text/html; charset=utf-8" },
    body = Html.raw(body) }, opts)
end

--- See [`Web.json`].
function Response.json(value: Json.Value, opts?: Types.ResponseOptions): Types.Response
  local text, why = Json.encode(value)
  if text == nil then error("web: json: " .. unprefixed(tostring(why)), 2) end
  return finish({ status = 200, headers = { ["Content-Type"] = "application/json",
    ["X-Content-Type-Options"] = "nosniff" }, body = text }, opts)
end

--- See [`Web.text`].
function Response.text(body: string, opts?: Types.ResponseOptions): Types.Response
  return finish({ status = 200, headers = { ["Content-Type"] = "text/plain; charset=utf-8",
    ["X-Content-Type-Options"] = "nosniff" }, body = body }, opts)
end

--- See [`Web.local_path`].
function Response.local_path(target: string): boolean
  if target:sub(1, 1) ~= "/" then return false end
  local second = target:sub(2, 2)
  if second == "/" or second == "\\" then return false end
  return not target:find("[%z\1-\31\127]")
end

--- Returns whether `target` is an absolute http or https URL. If it is not, also returns a reason, or "" if `target`
--- does not start with an http or https scheme.
local function absolute_url(target: string): boolean, string
  if not target:find("^[Hh][Tt][Tt][Pp][Ss]?://") then return false, "" end
  if target:find("[%z\1-\31\127]") then return false, "it holds a control byte" end
  local parts, why = Url.parse(target)
  if parts == nil then return false, tostring(why) end
  return true, ""
end

--- Builds a redirect to `location` after the caller checked it.
local function redirect_to(name: string, location: string, opts?: Types.ResponseOptions): Types.Response
  if type(location) ~= "string" then error("web: " .. name .. " takes a string location", 3) end
  local status = (opts and opts.status) or 303
  if REDIRECTS[status] ~= true then
    error("web: a redirect's status must be 301, 302, 303, 307 or 308, not " .. tostring(status), 3)
  end
  return finish({ status = status, headers = { Location = location } }, opts)
end

--- See [`Web.redirect`].
function Response.redirect(location: string, opts?: Types.ResponseOptions): Types.Response
  if type(location) ~= "string" then error("web: redirect takes a string location", 2) end
  if not Response.local_path(location) then
    error(("web: redirect to %q: not a local path (use redirect_external for an http(s) URL)")
        :format(location), 2)
  end
  return redirect_to("redirect", location, opts)
end

--- See [`Web.redirect_external`].
function Response.redirect_external(location: string, opts?: Types.ResponseOptions): Types.Response
  if type(location) ~= "string" then error("web: redirect_external takes a string location", 2) end
  local absolute, why = absolute_url(location)
  if not absolute then
    error(("web: redirect_external to %q: not an http(s) URL%s"):format(location,
      if why ~= "" then " (" .. why .. ")" else "" end), 2)
  end
  return redirect_to("redirect_external", location, opts)
end

--- See [`Web.safe_next`].
function Response.safe_next(input: string?, default: string): string
  if input ~= nil and Response.local_path(input) then return input end
  return default
end

--- See [`Web.empty`].
function Response.empty(status?: integer, opts?: Types.ResponseOptions): Types.Response
  if status ~= nil then check_status(status, 3) end
  return finish({ status = status or 204, headers = {} }, opts)
end

--- See [`Web.stream`].
function Response.stream(body: Stream.Reader, content_type: string, opts?: Types.ResponseOptions): Types.Response
  return finish({ status = 200, headers = { ["Content-Type"] = content_type,
    ["X-Content-Type-Options"] = "nosniff" }, body = body }, opts)
end

--- See [`Web.problem`].
function Response.problem(status: integer, detail?: string, extra?: {string: Json.Value}): Types.Response
  check_status(status, 3)
  local reason = Server.reason(status)
  local body: mut {string: Json.Value} = { type = "about:blank", title = if reason ~= "" then reason else "Error" end }
  if extra ~= nil then
    for name, value in pairs(extra) do
      body[name] = value
    end
  end
  body["status"] = status
  if detail ~= nil then body["detail"] = detail end
  local text, why = Json.encode(body)
  if text == nil then error("web: problem: " .. unprefixed(tostring(why)), 2) end
  return { status = status, headers = { ["Content-Type"] = "application/problem+json",
    ["X-Content-Type-Options"] = "nosniff" }, body = text }
end

--- See [`Web.abort`].
function Response.abort(status: integer, detail?: string, extra?: {string: Json.Value},
                        headers?: {string: string}): Types.Response
  if not (math.type(status) == "integer" and status >= 400 and status <= 599) then
    error("web: abort takes an error status, from 400 to 599", 2)
  end
  for name, value in pairs(headers or {}) do
    if name:lower() == "set-cookie" then
      error("web: abort headers would replace every cookie; set cookies on a response, not an abort", 2)
    end
    local sendable, why = Fields.sendable(name, value)
    if sendable == nil then error("web: abort: " .. tostring(why), 2) end
  end
  local abort: Abort = { status = status, detail = detail, extra = extra, headers = headers }
  error(abort, 0)
end

--- Returns `err` as an abort, or nil if `err` is any other raise.
function Response.aborted(err: any): Response.Abort?
  if err is Abort then return err end
  return nil
end

return Response
