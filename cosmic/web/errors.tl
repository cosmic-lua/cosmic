--- Errors: the exception layer that turns a raise into a response, the error
--- pages, and the terminal that responds to what the router could not route.

local ErrorPage = require("cosmic.web.error_page")
local type Json = require("cosmic.json")
local Response = require("cosmic.web.response")
local Server = require("cosmic.http.server")
local Types = require("cosmic.web.types")
local errors = require("internal.cosmic.errors")

local record Errors
end

--- The media types an error page can be made in, best first: a client that
--- asks for nothing in particular is given HTML.
local OFFERS <const>: {string} = { "text/html", "application/json", "application/problem+json" }

--- "404 Not Found".
local function title_of(status: integer): string
  local reason = Server.reason(status)
  return if reason ~= "" then ("%d %s"):format(status, reason) else tostring(status) end
end

--- A small page for `status`, holding `detail` and `trace` escaped.
local function page(status: integer, detail: string?, trace: string?): Types.Response
  -- The markup is the template error_page.tmpl (cosmic.template).
  local markup = ErrorPage.render({ title = title_of(status),
    detail = if detail ~= "" then detail else nil end, trace = trace })
  return Response.html(markup, { status = status })
end

--- Whether the request prefers JSON to a page.
local function wants_json(req: Types.Request): boolean
  local choice = req:accepts(OFFERS)
  return choice == "application/json" or choice == "application/problem+json"
end

--- The default response: a problem body for a client that prefers JSON, else
--- a page.
local function default_answer(req: Types.Request, status: integer, detail: string?,
                              extra: {string: Json.Value}?): Types.Response
  if wants_json(req) then return Response.problem(status, detail, extra) end
  return page(status, detail, nil)
end

--- The response for `status`: the app's `error_pages` entry, else its `error_view`, else the default chosen by the
--- request's Accept. `headers` (such as `Allow` or an abort's) are set on a copy of the response, because the app may
--- share an error page. They replace any header of the same name.
local function respond(req: Types.Request, status: integer, detail?: string,
                       extra?: {string: Json.Value}, headers?: {string:string}): Types.Response
  local spec = req.app.spec
  local res: Types.Response
  local error_pages = spec.error_pages
  local custom = if error_pages ~= nil then error_pages[status] else nil end
  local error_view = spec.error_view
  if custom ~= nil then
    res = custom(req)
  elseif error_view ~= nil then
    res = error_view(req, status, detail or "")
  else
    res = default_answer(req, status, detail, extra)
  end
  if headers == nil or next(headers) == nil then return res end
  local copied = Response.copy(res)
  for name, value in pairs(headers) do
    Response.set_header(copied, name, value)
  end
  return copied
end

--- Responds to `req` when the router did not send it to a route. `req`'s `outcome` selects 404, 405 with `Allow`, the
--- automatic OPTIONS, a redirect to the canonical spelling, 400 or 413.
function Errors.terminal(req: Types.Request): Types.Response
  local outcome = assert(req.outcome)
  local kind = outcome.kind
  if kind == "not_allowed" then
    return respond(req, 405, nil, nil, { Allow = assert(outcome.allow) })
  elseif kind == "options" then
    return Response.empty(204, { headers = { Allow = assert(outcome.allow) } })
  elseif kind == "redirect" then
    local location = assert(outcome.location)
    if req.query_string ~= "" then location = location .. "?" .. req.query_string end
    return Response.redirect(location, { status = 308 })
  elseif kind == "bad_path" or kind == "bad_host" then
    return respond(req, 400, outcome.detail)
  elseif kind == "too_large" then
    return respond(req, 413, outcome.detail)
  end
  return respond(req, 404)
end

--- What a raise leaves for the handler of `xpcall`: an abort as it is, any
--- other raise as its message and stack.
local function traced(err: any): string | Response.Abort
  local abort = Response.aborted(err)
  if abort ~= nil then return abort end
  -- A layer below has traced it: the first stack is the one that matters.
  if err is string and err:find("\nstack traceback:", 1, true) ~= nil then return err end
  return errors.trace(tostring(err), 2)
end

--- The response for the fault `trace`, which `req` raised.
local function fault(req: Types.Request, trace: string): Types.Response
  local spec = req.app.spec
  assert(req.app.spec.sink):line(("%s %s: %s"):format(req.method, req.path, trace))
  if spec.debug == true then
    local message = trace:match("^[^\n]*") or trace
    if wants_json(req) then
      return Response.problem(500, message, { trace = trace })
    end
    return page(500, message, trace)
  end
  local ok, res = pcall(respond, req, 500)
  if ok then return res end
  return Response.text("Internal Server Error\n", { status = 500 })
end

--- The response for `abort`, which `req` raised: the error page of its
--- status. A 5xx goes to the sink too.
local function answer_abort(req: Types.Request, abort: Response.Abort): Types.Response
  if abort.status >= 500 then
    assert(req.app.spec.sink):line(("%s %s: aborted %d: %s"):format(req.method, req.path, abort.status,
      abort.detail or ""))
  end
  local answered, answer = pcall(respond, req, abort.status, abort.detail, abort.extra, abort.headers)
  if answered then return answer end
  return fault(req, tostring(answer))
end

--- Wraps `inner` in the exception layer. An abort gets the error page for its status. Any other raise goes to the
--- app's sink and returns a 500 whose body tells the client nothing (or a page with the fault and its stack in
--- debug). In debug, a response the server would refuse is a fault too, so its trace names the handler.
function Errors.wrap(inner: Types.Handler): Types.Handler
  return function(req: Types.Request): Types.Response
    local ok, res = xpcall(inner, traced, req)
    if ok then
      if req.app.spec.debug == true then
        -- The server's own words for a response it would refuse (see
        -- `reply_trouble` in cosmic/http/server.tl).
        local sendable, trouble = Server.check(res, req.method)
        if not sendable then
          return fault(req, "web: the handler's response cannot be sent: " .. tostring(trouble))
        end
      end
      return res
    end
    local abort = Response.aborted(res)
    if abort == nil then return fault(req, tostring(res)) end
    return answer_abort(req, abort)
  end
end

--- Wraps `inner` so middleware aborts are handled where they are raised. [`Web.abort`] from a middleware becomes the
--- error page for its status. Outer middleware sees that response, so access logs and added headers cover it. Any
--- other raise passes on with its stack for the exception layer or the server to respond with 500.
function Errors.guard(inner: Types.Handler): Types.Handler
  return function(req: Types.Request): Types.Response
    local ok, res = xpcall(inner, traced, req)
    if ok then return res end
    local abort = Response.aborted(res)
    if abort == nil then error(res, 0) end
    return answer_abort(req, abort)
  end
end

return Errors
