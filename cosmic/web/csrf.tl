--- Cross-site request forgery defence for [`cosmic.web`]: two layers on
--- every request whose method changes state, and the token for forms and
--- htmx.
---
---     middleware = { Session.middleware{ store = store }, Csrf.middleware() }
---
---     -- in a page handler, for a form:
---     Csrf.field(req)                       -- <input type="hidden" name="csrf_token" ...>
---     -- or once, on <body>, for every htmx request below it:
---     --   <body hx-headers='{{Csrf.hx_headers(req)}}'>
---
--- 1. **Origin.** A browser says where an unsafe request came from. The `Origin` header (or the `Referer`'s origin
---    when `Origin` is absent) must match the request's target origin or one of `trusted_origins`. `Origin: null` is
---    refused unless `"null"` is listed. `Sec-Fetch-Site: cross-site` is refused unless `Origin` is one of
---    `trusted_origins`. A request with neither header (curl, a server) passes this layer.
--- 2. **A synchronizer token.** The secret is 32 random bytes in the session under [`Session.CSRF_KEY`], drawn by the
---    first [`Csrf.token`] call. A page carries a masked copy (fresh per call, so a compressed response does not leak
---    the secret by its length). The request returns that token in the `X-CSRF-Token` header or the `csrf_token` form
---    field, and it is checked against the session's secret with [`Hash.equal`]. A request with no session, or a
---    session that never drew a secret, has nothing to match and is refused. `session:regenerate()` (login) drops the
---    secret, so an earlier token stops working. A boosted login must end in a full navigation (`HX-Redirect`).
---
--- GET and TRACE are never checked, so a GET must not change state (an `hx-get` that mutates is a bug this check
--- cannot catch). HEAD and OPTIONS are checked only when the matched route lists that method itself, because a
--- registered handler can change state. Any other method, including lowercase "get", is unsafe.
---
--- A JSON body takes its token in the header alone. A form takes the token in the header or in its `csrf_token`
--- field. In a urlencoded form, that field must lie within the body's first 16 KiB. In a multipart form, it must be
--- the first part. Only those bytes are read to look for a token, so an upload is not buffered, and the bytes read
--- are put back for the handler. Put [`Csrf.field`] first in a form, and send the header from a script that posts a
--- larger form.
---
--- A request with `Authorization: Bearer` skips the token layer by default (`bearer_exempt`). A cross-site page
--- cannot set that header, and a `fetch` that sets it needs a CORS preflight. A route that accepts a cookie or a
--- bearer token must respond with 401 to an invalid bearer token and never fall back to the cookie. Basic
--- authentication is ambient in a browser and is never exempt. For an API, mount it with no session and no CSRF
--- middleware.
---
--- Behind a proxy that ends TLS, the request's scheme is http unless the app's `trusted_proxy` names the proxy.
--- Without it, an https `Origin` differs from the request's target origin and every unsafe request is refused. Name
--- the proxy in `trusted_proxy`.
---
--- The `HX-Request` header exempts nothing. Script sends it, and a cross-site script that sets a header needs a CORS
--- preflight, but the token still does the work. When an htmx request is refused, the response tells the user to
--- reload the page. Its `HX-Trigger` header also fires a `csrf-failed` event whose detail's `reason` is "token",
--- "origin", "cross-site" or "referer", so a page can react with `hx-on:csrf-failed="location.reload()"`.
--- @public

local CsrfField = require("cosmic.web.csrf_field")
local CsrfMeta = require("cosmic.web.csrf_meta")
local Codec = require("cosmic.codec")
local Hash = require("cosmic.hash")
local Html = require("cosmic.html")
local Input = require("cosmic.web.input")
local Multipart = require("cosmic.http.multipart")
local Origin = require("cosmic.web.origin")
local Rand = require("cosmic.rand")
local Response = require("cosmic.web.response")
local Session = require("cosmic.web.session")
local Stream = require("cosmic.stream")
local Types = require("cosmic.web.types")

local record Csrf
  --- What [`Csrf.middleware`] takes; every field is optional.
  record Options
    --- Origins besides the request's own that may send an unsafe request, such as "https://app.example.com" (a CORS
    --- partner: see [`Cors.trusted`]) or "null". An entry that is not an origin raises. Such a request still needs
    --- its token.
    trusted_origins?: {string}
    --- Run the Origin layer (true).
    origin_check?: boolean
    --- Run the token layer (true). False states that the Origin layer is
    --- the whole defence, as for a site with no session.
    token?: boolean
    --- Treat `Sec-Fetch-Site: same-site` as cross-site (false); an `Origin`
    --- of another origin is refused either way.
    strict_same_site?: boolean
    --- Requests this returns true for are not checked (nil).
    exempt?: function(Types.Request): boolean
    --- Skip the token layer for a request with `Authorization: Bearer` (true).
    bearer_exempt?: boolean
    --- Responds to a refused request, given the reason ("origin", "cross-site", "referer" or "token"). The default is
    --- a 403 through the app's error page. A form over the body limit whose token cannot be read is not a CSRF
    --- refusal and gets the app's 413.
    on_failure?: function(Types.Request, string): Types.Response
  end

  --- The form field the token is read from.
  FIELD: string
  --- The header the token is read from.
  HEADER: string
end

Csrf.FIELD = "csrf_token"
Csrf.HEADER = "X-CSRF-Token"

--- How many bytes of a form body are read to find the token.
local PEEK <const> = 16384

--- The token's length: 32 bytes of mask and 32 of masked secret, base64url.
local TOKEN_LENGTH <const> = 86

local SAFE <const>: {string:boolean} = { GET = true, HEAD = true, OPTIONS = true, TRACE = true }

--- `a` xor `b`, both of one length.
local function xor(a: string, b: string): string
  local out: mut {string} = {}
  for i = 1, #a do
    out[i] = string.char(assert(a:byte(i)) ~ assert(b:byte(i)))
  end
  return table.concat(out)
end

--- Returns the session's secret as raw bytes, or nil if the session has no secret or the secret is not 32 bytes.
local function secret_of(session: Session.Handle): string?
  local text = session:get_string(Session.CSRF_KEY)
  if text == nil then return nil end
  local raw, _ = Codec.unbase64url(text)
  if raw == nil or #raw ~= 32 then return nil end
  return raw
end

--- Returns the secret for `req`'s session, drawing one if the session has none.
local function secret_for(req: Types.Request): string
  local session = Session.of(req)
  local secret = secret_of(session)
  if secret ~= nil then return secret end
  local drawn = assert(Rand.entropy(32))
  session:set(Session.CSRF_KEY, Codec.base64url(drawn))
  return drawn
end

--- Returns a masked 86-character base64url token for `req`'s session, drawing the session's secret if it has none.
--- The session middleware must be installed above the handler. Each call returns a different string, and every one
--- unmasks to the same secret.
function Csrf.token(req: Types.Request): string
  local secret = secret_for(req)
  local mask = (assert(Rand.entropy(32)))
  return Codec.base64url(mask .. xor(secret, mask))
end

--- Returns a hidden form input with `req`'s token, for a form that posts to the app.
function Csrf.field(req: Types.Request): Html.SafeHtml
  -- The markup is the template csrf_field.tmpl (cosmic.template).
  return CsrfField.render({ name = Csrf.FIELD, token = Csrf.token(req) })
end

--- Returns a `<meta name="csrf-token">` tag with `req`'s token, for a script that sets the header itself (on
--- `htmx:configRequest`). Such a script is the app's own and needs the CSP nonce.
function Csrf.meta(req: Types.Request): Html.SafeHtml
  -- The markup is the template csrf_meta.tmpl (cosmic.template).
  return CsrfMeta.render({ name = Csrf.FIELD, token = Csrf.token(req) })
end

--- Returns the JSON object `{"X-CSRF-Token": "..."}` for an `hx-headers` attribute, which puts the token on every
--- htmx request below the element. htmx sends it to this origin only, because the config [`Htmx.head`] writes sets
--- `selfRequestsOnly`.
function Csrf.hx_headers(req: Types.Request): Html.SafeJson
  return (assert(Html.json({ [Csrf.HEADER] = Csrf.token(req) })))
end

--- Whether `candidate` is a token of this secret: the right length, the
--- right alphabet, and, unmasked, equal to `secret` in constant time.
local function valid(secret: string, candidate: string): boolean
  -- mutation: redundant: the 64 bytes and round trip below refuse every other length; this one only skips decoding a long candidate
  if #candidate ~= TOKEN_LENGTH then return false end
  local raw, _ = Codec.unbase64url(candidate)
  if raw == nil or #raw ~= 64 or Codec.base64url(raw) ~= candidate then return false end
  return Hash.equal(secret, xor(raw:sub(1, 32), raw:sub(33)))
end

--- The first part of a multipart body when it is the token, read from at most
--- `PEEK` bytes; the bytes are put back on the request.
local function multipart_token(req: Types.Request): string?
  local cached = req:get(Input.FORM)
  if cached ~= nil then
    local list = cached.by_name[Csrf.FIELD]
    return if list ~= nil and #list == 1 then list[1] else nil end
  end
  local boundary = Input.media_type(req).params["boundary"]
  if boundary == nil then return nil end
  local body = req.raw.body
  local head, _ = Stream.read_up_to(body, PEEK)
  if head == nil then return nil end
  req.raw.body = Stream.prepend(head, body)
  local reader, _ = Multipart.reader(Stream.from_string(head), { boundary = boundary, max_parts = 1 })
  if reader == nil then return nil end
  local part, _ = reader:next()
  local value: string? = nil
  if part ~= nil and part ~= false and part.name == Csrf.FIELD and part.filename == nil then
    local read, _ = Stream.read_up_to(part.body, TOKEN_LENGTH + 1)
    value = read
  end
  local _, _ = reader:close()
  return value
end

--- The token field of a urlencoded body when it lies within the first `PEEK`
--- bytes and appears once; the bytes are put back on the request.
local function urlencoded_token(req: Types.Request): string?
  local cached = req:get(Input.FORM)
  if cached ~= nil then
    local list = cached.by_name[Csrf.FIELD]
    return if list ~= nil and #list == 1 then list[1] else nil end
  end
  local body = req.raw.body
  local head, _ = Stream.read_up_to(body, PEEK)
  if head == nil then return nil end
  req.raw.body = Stream.prepend(head, body)
  local found: string? = nil
  local count = 0
  local from = 1
  while from <= #head do
    local stop = head:find("&", from, true)
    -- A field the peek cut short is not read.
    if stop == nil and #head == PEEK then break end
    local pair = head:sub(from, (stop or (#head + 1)) - 1)
    local name, value = pair:match("^([^=]*)=(.*)$")
    if name == Csrf.FIELD then
      count = count + 1
      found = value
    end
    from = (stop or #head) + 1
  end
  if count ~= 1 then return nil end
  return found
end

--- The token the request carries: the header, else the form's field.
local function token_of(req: Types.Request): string?
  local header = req.headers["x-csrf-token"]
  if header ~= nil then return header end
  local essence = Input.media_type(req).essence
  if essence == "multipart/form-data" then return multipart_token(req) end
  if essence == "application/x-www-form-urlencoded" then return urlencoded_token(req) end
  return nil
end

--- Whether the body is a form, which may carry the token.
local function is_form(req: Types.Request): boolean
  local essence = Input.media_type(req).essence
  return essence == "multipart/form-data" or essence == "application/x-www-form-urlencoded"
end

--- Whether the request carries a bearer token.
local function bearer(req: Types.Request): boolean
  local auth = req.headers["authorization"]
  return auth ~= nil and auth:lower():find("^bearer%s+%S") ~= nil
end

--- Why the Origin layer refuses `req`, or nil.
local function origin_refusal(req: Types.Request, trusted: {string:boolean}, strict: boolean): string?
  local origin = req.headers["origin"]
  local normal: string? = nil
  if origin ~= nil then
    if origin == "null" then
      if trusted["null"] == true then return nil end
      return "origin"
    end
    normal = Origin.normalize(origin)
    if normal ~= nil and trusted[normal] == true then return nil end
  end
  local site = req.headers["sec-fetch-site"]
  if site ~= nil then
    site = site:lower()
    if site == "cross-site" or (strict and site == "same-site") then return "cross-site" end
  end
  local here = Origin.of_request(req)
  if origin ~= nil then
    if normal == nil or normal ~= here then return "origin" end
    return nil
  end
  local referer = req.headers["referer"]
  if referer ~= nil and referer ~= "" then
    local from = Origin.of_url(referer)
    if from == nil then return "referer" end
    if trusted[from] == true then return nil end
    if from ~= here then return "referer" end
  end
  return nil
end

--- Makes client-supplied `text` safe for a log line.
local function plain(text: string?): string
  if text == nil then return "-" end
  return (text:sub(1, 200):gsub("[^%w%p ]", "?"))
end

--- Whether `req`'s method is checked: anything but GET and TRACE, and HEAD
--- and OPTIONS when the matched route lists them itself.
local function checked(req: Types.Request): boolean
  if SAFE[req.method] ~= true then return true end
  if req.method ~= "HEAD" and req.method ~= "OPTIONS" then return false end
  -- Middleware at the top of the app runs before the router has matched.
  local route = req.route
  if route == nil then route = req.app.router:match(req.method, req.raw.path).route end
  if route == nil then return false end
  for _, method in ipairs(route.methods) do
    if method == req.method then return true end
  end
  return false
end

--- The default response to a refused request.
local function refuse(req: Types.Request, reason: string): Types.Response
  if req.headers["hx-request"] == "true" then
    -- `reason` is one of this module's own words, never the client's.
    return Response.abort(403, "The request was refused; reload the page and try again.", nil,
      { ["HX-Trigger"] = ('{"csrf-failed":{"reason":"%s"}}'):format(reason) })
  elseif reason == "token" then
    return Response.abort(403, "The form's security token is missing or has expired; reload the page and try again.")
  end
  return Response.abort(403, "The request came from another site.")
end

--- Builds the middleware: see this module's description. It belongs
--- inside [`Session.middleware`] and outside everything that changes state.
--- Raises for an option of the wrong shape, naming it.
function Csrf.middleware(opts?: Csrf.Options): Types.Middleware
  opts = opts or {}
  local trusted = Origin.set(opts.trusted_origins, "csrf: trusted_origins", { null = true })
  local origin_on = opts.origin_check ~= false
  local token_on = opts.token ~= false
  local bearer_exempt = opts.bearer_exempt ~= false
  local strict = opts.strict_same_site == true
  local exempt = opts.exempt
  local on_failure = opts.on_failure or refuse
  return function(inner: Types.Handler): Types.Handler
    return function(req: Types.Request): Types.Response
      if not checked(req) or (exempt ~= nil and exempt(req)) then return inner(req) end
      local reason: string? = nil
      if origin_on then reason = origin_refusal(req, trusted, strict) end
      if reason == nil and token_on and not (bearer_exempt and bearer(req)) then
        local secret = secret_of(Session.of(req))
        -- With no secret nothing can match: the body is not read.
        local sent = if secret ~= nil then token_of(req) else nil end
        if secret == nil or sent == nil or not valid(secret, sent) then reason = "token" end
        local unread = req.raw.body_refused
        if reason ~= nil and unread ~= nil and req.headers["x-csrf-token"] == nil and is_form(req) then
          -- The form that may hold the token is over the limit, and was not read: that is what to tell the visitor.
          return Response.abort(413, (unread.message:gsub("^http: ", "")))
        end
      end
      if reason == nil then return inner(req) end
      assert(req.app.spec.sink):line(("csrf: refused %s %s (%s) Origin: %s"):format(
        req.method, plain(req.path), reason, plain(req.headers["origin"])))
      return on_failure(req, reason)
    end
  end
end

return Csrf
