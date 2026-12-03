--- Constructors for the [`Web.Response`] a handler returns, and the helpers
--- that read and add its headers. A constructor builds the table the
--- server expects and touches no connection.
--- @public

local Html = require("cosmic.html")
local Json = require("cosmic.json")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Types = require("cosmic.web.types")
local Url = require("cosmic.url")

local record Response
  --- What [`Web.abort`] raises, for the exception layer to turn
  --- into a response.
  record Abort
    --- Marks the table as an abort.
    web_abort: boolean
    --- The status to respond with.
    status: integer
    --- What to tell the client, or nil.
    detail?: string
    --- More members of a problem body.
    extra?: {string: Json.Value}
  end
end

local REDIRECTS <const>: {integer:boolean} = {
  [301] = true, [302] = true, [303] = true, [307] = true, [308] = true,
}

--- The name under which `headers` holds `name`, in any case, or nil.
local function key_of(headers: {string: string | {string}}, name: string): string?
  local want = name:lower()
  local found: string? = nil
  for key in pairs(headers) do
    if key:lower() == want and (found == nil or key < found) then found = key end
  end
  return found
end

--- Sets header `name` of `res` to a string or a list, replacing the
--- header in any case; the first of the two helpers below.
local function put(res: Types.Response, name: string, value: string | {string})
  local headers: mut {string: string | {string}} = res.headers or {} -- checked: view_as_mut
  res.headers = headers
  local want = name:lower()
  local stale: mut {string} = {}
  for key in pairs(headers) do
    if key:lower() == want then stale[#stale + 1] = key end
  end
  for _, key in ipairs(stale) do
    headers[key] = nil
  end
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

--- The first value of header `name` of `res`, matched in any case; nil
--- when it has none.
--- @param res Types.Response The response
--- @param name string The header's name
--- @return string | nil The first line of its value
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

--- Sets header `name` to `value`, replacing the header in every case of
--- its name. Raises for Set-Cookie, whose every line this would drop:
--- append one with [`Web.add_header`].
--- @param res Types.Response The response
--- @param name string The header's name
--- @param value string The value
function Response.set_header(res: Types.Response, name: string, value: string)
  if name:lower() == "set-cookie" then
    error("web: set_header on Set-Cookie would replace every cookie; use add_header", 2)
  end
  put(res, name, value)
end

--- The tokens of a Vary line, lowercase.
local function tokens(value: string): {string}
  local out: mut {string} = {}
  for token in value:gmatch("[^,%s]+") do
    out[#out + 1] = token:lower()
  end
  return out
end

--- A copy of `res` with headers of its own, which a middleware may add to
--- without touching the original: a handler may return a response it shares
--- (a module-level `Web.text("not found")`), and a `Set-Cookie` or a CSP
--- added to that one would go to every later request. The body is shared (a
--- Reader is not copied), and the copy holds every field of a reply, as the
--- server refuses one it does not know.
--- @param res Types.Response The response
--- @return Types.Response The copy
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
    until_gone = res.until_gone }
end

--- Appends `value` to header `name`, which keeps the lines it has: a
--- string value becomes a list. `Vary` is merged instead of repeated: a
--- token already listed (in any case) is not added again, and `*` absorbs
--- every other. This is how a `Set-Cookie` line or a `Vary` token is added.
--- It changes `res` in place, headers and all: a response shared between
--- requests (a module-level `Web.text("not found")`) gets the line for every
--- later request too, so a middleware that adds to a response it did not
--- make copies it first with [`Response.copy`], as [`cosmic.web.session`]'s
--- does.
--- @param res Types.Response The response
--- @param name string The header's name
--- @param value string The line to add
function Response.add_header(res: Types.Response, name: string, value: string)
  local headers: mut {string: string | {string}} = res.headers or {} -- checked: view_as_mut
  res.headers = headers
  local key = key_of(headers, name)
  if name:lower() == "vary" then
    local old = ""
    if key ~= nil then
      local lines = headers[key]
      if lines is string then
        old = lines
      elseif lines ~= nil then
        old = table.concat(lines, ", ")
      end
    end
    local have: mut {string:boolean} = {}
    for _, token in ipairs(tokens(old)) do
      have[token] = true
    end
    if have["*"] == true then return end
    local add: mut {string} = {}
    for piece in value:gmatch("[^,%s]+") do
      local token = piece:lower()
      if token == "*" then
        put(res, key or name, "*")
        return
      end
      if have[token] ~= true then
        have[token] = true
        add[#add + 1] = piece
      end
    end
    if #add == 0 then return end
    local line = table.concat(add, ", ")
    put(res, key or name, if old == "" then line else old .. ", " .. line end)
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
    old[#old + 1] = value -- checked: view_written
  end
end

--- `why`, [`Json.encode`]'s, without the "json: " it starts with.
local function unprefixed(why: string): string
  return (why:gsub("^json: ", ""))
end

--- Raises, for the constructor's caller, where `status` is no status the
--- server can send: [`Server.Reply`] takes an integer from 200 to 999.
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

--- `body` as an HTML page or fragment, `text/html; charset=utf-8`. Only
--- [`Html.SafeHtml`] is taken: a string is a type error, and
--- [`Html.trust`] is the greppable way to vouch for one.
--- @param body Html.SafeHtml The markup
--- @param opts ResponseOptions | nil Status 200 unless it says
--- @return Types.Response The response
function Response.html(body: Html.SafeHtml, opts?: Types.ResponseOptions): Types.Response
  return finish({ status = 200, headers = { ["Content-Type"] = "text/html; charset=utf-8" },
    body = Html.raw(body) }, opts)
end

--- `value` encoded by [`Json.encode`], `application/json` with
--- `X-Content-Type-Options: nosniff`. A value that cannot be encoded (a
--- cycle, a function) is the program's fault: this raises, and the
--- exception layer responds 500. `value` is a [`Json.Value`], so a literal
--- like `{ id = 1, tags = { "a" } }` is checked as it is written; for a
--- record of your own, write the body with [`Json.encode_any`] and
--- [`Response.text`]'s headers by hand, or build the map.
--- @param value Json.Value The value
--- @param opts ResponseOptions | nil Status 200 unless it says
--- @return Types.Response The response
function Response.json(value: Json.Value, opts?: Types.ResponseOptions): Types.Response
  local text, why = Json.encode(value)
  if text == nil then error("web: json: " .. unprefixed(tostring(why)), 2) end
  return finish({ status = 200, headers = { ["Content-Type"] = "application/json",
    ["X-Content-Type-Options"] = "nosniff" }, body = text }, opts)
end

--- `body` as `text/plain; charset=utf-8`, with `X-Content-Type-Options:
--- nosniff`.
--- @param body string The text
--- @param opts ResponseOptions | nil Status 200 unless it says
--- @return Types.Response The response
function Response.text(body: string, opts?: Types.ResponseOptions): Types.Response
  return finish({ status = 200, headers = { ["Content-Type"] = "text/plain; charset=utf-8",
    ["X-Content-Type-Options"] = "nosniff" }, body = body }, opts)
end

--- Whether `target` is a path on this origin: it starts with exactly one
--- "/" (`//host` and `/\host` are read by a browser as another origin)
--- and holds no control byte.
--- @param target string The text
--- @return boolean Whether it is a local path
function Response.local_path(target: string): boolean
  if target:sub(1, 1) ~= "/" then return false end
  local second = target:sub(2, 2)
  if second == "/" or second == "\\" then return false end
  return not target:find("[%z\1-\31\127]")
end

--- Whether `target` is an absolute http or https URL; if it is not, why,
--- or "" where it does not even start as one.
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
  local status = opts and opts.status or 303
  if REDIRECTS[status] ~= true then
    error("web: a redirect's status must be 301, 302, 303, 307 or 308, not " .. tostring(status), 3)
  end
  return finish({ status = status, headers = { Location = location } }, opts)
end

--- A redirect to the local path `location` ([`Web.local_path`]), 303 See
--- Other by default, which a browser follows with a GET after a POST;
--- `opts.status` may be 301, 302, 303, 307 or 308. Any other target
--- raises, an absolute URL too: so a client-sent `next` (`next=//evil.com`,
--- `next=https://evil.com`) cannot make an open redirect through this
--- function. A target to another origin goes through
--- [`Web.redirect_external`]; a target a client sent goes through
--- [`Web.safe_next`] first.
--- @param location string Where to, a local path
--- @param opts ResponseOptions | nil Status 303 unless it says
--- @return Types.Response The response
function Response.redirect(location: string, opts?: Types.ResponseOptions): Types.Response
  if type(location) ~= "string" then error("web: redirect takes a string location", 2) end
  if not Response.local_path(location) then
    error(("web: redirect to %q: not a local path (use redirect_external for an http(s) URL)")
        :format(location), 2)
  end
  return redirect_to("redirect", location, opts)
end

--- A redirect to an absolute http or https URL, to any host: for a target
--- the program chose, such as an identity provider. Never pass it a
--- target a client sent: that is an open redirect. Any other target
--- raises. Status as in [`Web.redirect`].
--- @param location string Where to, an absolute http(s) URL
--- @param opts ResponseOptions | nil Status 303 unless it says
--- @return Types.Response The response
function Response.redirect_external(location: string, opts?: Types.ResponseOptions): Types.Response
  if type(location) ~= "string" then error("web: redirect_external takes a string location", 2) end
  local absolute, why = absolute_url(location)
  if not absolute then
    error(("web: redirect_external to %q: not an http(s) URL%s"):format(location,
      if why ~= "" then " (" .. why .. ")" else "" end), 2)
  end
  return redirect_to("redirect_external", location, opts)
end

--- `input` where it is a local path, else `default`: for a redirect target
--- a client sent, such as a login's `next`.
--- @param input string | nil What the client sent
--- @param default string Where to go otherwise, a local path
--- @return string The target
function Response.safe_next(input: string?, default: string): string
  if input ~= nil and Response.local_path(input) then return input end
  return default
end

--- An empty reply, 204 No Content by default. `status = 200` gives an
--- empty 200 with `Content-Length: 0`.
--- @param status integer | nil The status
--- @param opts ResponseOptions | nil More
--- @return Types.Response The response
function Response.empty(status?: integer, opts?: Types.ResponseOptions): Types.Response
  if status ~= nil then check_status(status, 3) end
  return finish({ status = status or 204, headers = {} }, opts)
end

--- A reply whose body is a Reader the server reads as it writes: chunked
--- unless `opts.length` says its size, and closed by the server when sent
--- or abandoned. `X-Content-Type-Options: nosniff` is set, as for the
--- other constructors.
--- @param body Stream.Reader The body
--- @param content_type string Its Content-Type
--- @param opts ResponseOptions | nil Status 200 unless it says
--- @return Types.Response The response
function Response.stream(body: Stream.Reader, content_type: string, opts?: Types.ResponseOptions): Types.Response
  return finish({ status = 200, headers = { ["Content-Type"] = content_type,
    ["X-Content-Type-Options"] = "nosniff" }, body = body }, opts)
end

-- TODO: Web.file (ETag, Last-Modified, 304 and Range by Server.none_match and
-- Server.range, the type from cosmic.mime) for a handler that serves one
-- file; cosmic.web.static has the conditional and range logic, to be shared
-- once a second caller needs it.

--- An RFC 9457 `application/problem+json` reply:
--- `{type:"about:blank", title:<reason>, status, detail, ...extra}`. A
--- member of `extra` named `status` is ignored; the others, `type` and
--- `title` included, replace the defaults.
--- @param status integer The status
--- @param detail string | nil What the client may be told
--- @param extra {string: Json.Value} | nil More members
--- @return Types.Response The response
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

--- Ends the request with `status`: raises, and the exception layer responds
--- with the app's error page for it, negotiated by Accept, with `detail`
--- (and `extra` in a problem body). It is declared to return a response so
--- `return Web.abort(404)` type-checks.
--- @param status integer The status
--- @param detail string | nil What the client may be told
--- @param extra {string: Json.Value} | nil More members of a problem body
--- @return Types.Response Never
function Response.abort(status: integer, detail?: string, extra?: {string: Json.Value}): Types.Response
  if not (math.type(status) == "integer" and status >= 400 and status <= 599) then
    error("web: abort takes an error status, from 400 to 599", 2)
  end
  local abort: Response.Abort = { web_abort = true, status = status, detail = detail, extra = extra }
  error(abort, 0)
end

--- The abort `err` is, or nil when it is any other raise.
--- @param err any What was raised
--- @return Response.Abort | nil The abort
function Response.aborted(err: any): Response.Abort?
  if not (err is {string:any} and err["web_abort"] == true) then return nil end -- checked: is_on_record
  -- TODO: once the raised abort is a class, `extra` is a field: `extra is {string: Json.Value}` of an `any` read is is_on_record.
  local status, detail, extra = err["status"], err["detail"], err.extra -- checked: map_field
  if not status is integer then return nil end
  local abort: Response.Abort = { web_abort = true, status = status }
  if detail is string then abort.detail = detail end -- checked: field_fixed
  if extra is {string: Json.Value} then abort.extra = extra end -- checked: field_fixed
  return abort
end

return Response
