--- An app: the routes compiled, the middleware folded around the router, the
--- handler that responds to a server's request, and [`App.serve`], which
--- runs it over [`cosmic.http.server`] with its lifespan and graceful stop.
--- @public

local Clock = require("cosmic.clock")
local Errors = require("cosmic.web.errors")
local Failure = require("cosmic.failure")
local Middleware = require("cosmic.web.middleware")
local Net = require("cosmic.net")
local Request = require("cosmic.web.request")
local Response = require("cosmic.web.response")
local Router = require("cosmic.web.router")
local Server = require("cosmic.http.server")
local type Stream = require("cosmic.stream")
-- Only the type: an app that serves no tailnet loads no client of
-- tailscaled.
local type Tailscale = require("cosmic.tailscale")
local Defer = require("cosmic.defer")
local Measured = require("internal.cosmic.measured")
local Share = require("internal.cosmic.web_share")
local Types = require("cosmic.web.types")

--- Closes what the request `req` opened where its handler answered nothing: in a `<close>` variable of its serving.
local class Answering
  req: Types.Request
  mut answered: boolean

  function __close(self)
    if self.answered then return end
    for _, body in ipairs(self.req.bodies) do
      local _, _ = body:close()
    end
    for _, cleanup in ipairs(self.req.cleanups) do
      local _, _ = cleanup:close()
    end
  end
end

local record App
end

--- A reply's Reader body that closes the request's cleanups (an
--- upload's spooled files) after its own close: so a handler may return
--- a stream over an upload, and the files go once the reply is written.
local class Carrier is Stream.Reader
  inner: Stream.Reader
  rest: {Stream.Reader}
  mut closed: boolean
  --- Present when `inner` can skip, which it passes on.
  skip?: function(Carrier, integer): (true) | (nil, Failure)

  function read(self, max?: integer): (string | false) | (nil, Failure)
    return self.inner:read(max)
  end

  --- Closes the body, then the rest, each protected so a close that
  --- raises leaves none after it open; what the body's close raised is
  --- raised again once all have run.
  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    local inner = self.inner
    local failure: Failure? = nil
    local ran, raised = pcall(function()
      local ok, why = inner:close()
      if not ok then failure = why end
    end)
    for _, body in ipairs(self.rest) do
      local _, _ = pcall(function() local _, _ = body:close() end)
    end
    if not ran then error(raised, 0) end
    local failed = failure
    if failed ~= nil then return nil, failed end
    return true
  end
end

--- [`Carrier.skip`]: the inner body's.
local function carrier_skip(self: Carrier, n: integer): (true) | (nil, Failure)
  local inner = self.inner
  if inner.skip == nil then return nil, Failure.new("web: the reply's body cannot skip") end
  return inner:skip(n)
end

--- `body`, carrying `rest` to close after it.
local function carried(body: Stream.Reader, rest: {Stream.Reader}): Stream.Reader
  local carrier: Carrier = { inner = body, rest = rest, closed = false,
    skip = if body.skip ~= nil then carrier_skip else nil end }
  return carrier
end

--- How long requests in flight have to finish once the server stops.
local GRACE_NS <const> = Clock.seconds(10)

--- How [`App.serve`]'s server ended: why it failed, nil while it has not.
local record Served
  mut failure: Failure?
  --- What the lifespan returned to clean up with, once it has run.
  mut shutdown?: Types.Shutdown
end

--- The streams an app allows when it is not served: half the server's
--- default of 256 connections.
local DEFAULT_STREAM_LIMIT <const> = 128

--- The most event streams one client of `app` may hold: its
--- `max_streams_per_client`, else a quarter of its stream limit, at least 1.
local function per_client_limit(app: Types.App): integer
  return app.spec.max_streams_per_client or math.max(app.stream_limit // 4, 1)
end

--- `reply` to `req`, a 101 whose connection `upgrade` holds
--- ([`WebSocket.accept`]'s), counted while it lasts among what the app and
--- the request's client hold open; or a 503 where either holds its most.
local function counted(app: Types.App, req: Types.Request, reply: Types.Response,
                       upgrade: function(Server.Upgraded)): Types.Response
  local client = Share.client_key(req)
  local full = Share.refusal(app, client, "sockets")
  if full ~= nil then
    return Response.text(full, { status = 503, headers = { ["Retry-After"] = "5" } })
  end
  local out = Response.copy(reply)
  out.upgrade = function(handed: Server.Upgraded)
    -- Others may have taken the room while the 101 waited to be written:
    -- the connection is closed where they did.
    if Share.refusal(app, client, "sockets") ~= nil then return end
    app.stream_count = app.stream_count + 1
    Share.take(app, client)
    local _leaving <close> = Defer.new(function()
      app.stream_count = app.stream_count - 1
      Share.leave(app, client)
    end)
    upgrade(handed)
  end
  return out
end

--- What `fn` raised, or nil when it returned.
local function raised_by(fn: function()): string?
  local ok, err = pcall(function(): any
    fn()
    return nil -- checked: any_use
  end)
  if ok then return nil end
  return tostring(err)
end

--- An acceptor of `server.listening` of [`Web.serve`] that notes, in `opened`, the
--- listener each connection it takes names: a stack's listener may wrap
--- another (a [`cosmic.tailnet`] node's names its stack's), so its own
--- `address` is not what a request's `raw.listener` holds.
local class Noted is Net.Acceptor
  --- Where it listens: the wrapped acceptor's address.
  address: Net.Address
  --- The acceptor it wraps.
  inner: Net.Acceptor
  --- The listener of each connection taken, weak keys.
  opened: mut {Net.Address: Types.Opened}

  function accept(self, wait_ns?: integer): (Net.Conn) | (nil, Failure)
    local conn, why = self.inner:accept(wait_ns)
    if conn == nil then return nil, why end
    if conn.listener == nil then conn.listener = self.address end
    self.opened[conn.listener!] = "stack"
    return conn
  end

  function close(self): (true) | (nil, Failure)
    return self.inner:close()
  end
end

--- What [`App.new`] makes.
local class Built is Types.App
  function url_for(self, name: string, params?: {string: string | integer},
                   query?: {string:string}): (string) | (nil, Failure)
    return self.router:reverse(name, params, query)
  end

  function stopping(self): boolean
    return self.stopped
  end

  function on_stop(self, fn: function())
    self.stoppers[#self.stoppers + 1] = fn
  end
end

--- The handler of an app [`App.new`] has not finished making.
local function unbuilt(_: Server.Request): Types.Response
  error("web: the app is not built yet", 2)
end

--- Compiles `spec` into an app. Raises, naming it, for a route that cannot
--- be registered ([`Web.router`]).
function App.new(spec: Types.AppSpec): Types.App
  local sink: Types.Sink = spec.sink or Middleware.stderr_sink()
  local hubs: {Types.Closable} = spec.hubs or {}
  local routes: {Types.Route} = spec.routes or {}
  local middleware: {Types.Middleware} = spec.middleware or {}
  local found, refused = Request.proxies(spec.trusted_proxy)
  if found == nil then error(tostring(refused), 2) end
  local proxies: Types.Proxies? = if found == false then nil else found end
  local proxy_entries: {string}? = nil
  if proxies ~= nil then
    local entries: mut {string} = {}
    for i, entry in ipairs(assert(spec.trusted_proxy)) do
      entries[i] = entry
    end
    proxy_entries = entries
  end
  local kept: Types.AppSpec = {
    routes = routes, middleware = middleware, lifespan = spec.lifespan,
    debug = spec.debug == true, trailing_slash = spec.trailing_slash,
    trusted_proxy = proxy_entries, error_pages = spec.error_pages,
    error_view = spec.error_view, sink = sink,
    builtin = spec.builtin ~= false,
    hubs = hubs, max_streams = spec.max_streams, max_streams_per_client = spec.max_streams_per_client,
    dev = spec.dev == true,
  }
  local kept_max_streams = kept.max_streams
  if kept_max_streams ~= nil and (math.type(kept_max_streams) ~= "integer" or kept_max_streams < 0) then
    error("web: max_streams must be a non-negative integer", 2)
  end
  local kept_per_client = kept.max_streams_per_client
  if kept_per_client ~= nil and (math.type(kept_per_client) ~= "integer" or kept_per_client < 0) then
    error("web: max_streams_per_client must be a non-negative integer", 2)
  end
  for _, hub in ipairs(hubs) do
    if type(hub) ~= "table" or type(hub.close) ~= "function" then -- checked: interface_method_value
      error("web: hubs holds only what has a close method", 2)
    end
  end
  local trusted: {string}? = nil
  local trusted_hosts = spec.trusted_hosts
  if trusted_hosts ~= nil then
    local hosts: mut {string} = {}
    kept.trusted_hosts = hosts
    trusted = hosts
    for _, host in ipairs(trusted_hosts) do
      local parsed = if type(host) == "string" then Request.parse_host(host) else nil end
      if parsed == nil or parsed.port ~= nil then
        error(("web: trusted_hosts: %q is not a host name without a port"):format(tostring(host)), 2)
      end
      hosts[#hosts + 1] = parsed.host
    end
  end
  local router = Router.build(routes, Errors.terminal, kept.trailing_slash, kept.builtin)
  local app: Built = { spec = kept, state = {}, router = router, handle = unbuilt, stopped = false, stoppers = {},
    streams = {}, stream_count = 0, stream_limit = kept.max_streams or DEFAULT_STREAM_LIMIT,
    client_streams = {}, client_stream_limit = 0, proxies = proxies, opened = setmetatable({}, { __mode = "k" }) }
  app.client_stream_limit = per_client_limit(app)
  local function dispatch(req: Types.Request): Types.Response
    local given = req.outcome
    if given == nil and kept.builtin == true and req.segments[1] == "_web" then
      -- Ahead of the routes, so that a catch-all cannot shadow the files. They load where one is asked for.
      local served = require("cosmic.web.builtin").handle(req)
      if served ~= nil then return served end
    end
    local outcome = given or Router.lookup(router, req.method, req.segments, req.trailing)
    local too_large = req.raw.body_refused
    -- A miss or a redirect needs no body, and says more than the 413.
    if too_large ~= nil and outcome.kind == "match" then
      outcome = { kind = "too_large", detail = (too_large.message:gsub("^http: ", "")), handler = outcome.miss or router.miss,
        mount_path = outcome.mount_path }
    end
    req.outcome = outcome
    if outcome.kind == "match" then
      req.params = assert(outcome.params)
      req.route = outcome.route
    end
    req.mount_path = outcome.mount_path
    local reply = outcome.handler(req)
    local upgrade = reply.upgrade
    return if upgrade ~= nil then counted(app, req, reply, upgrade) else reply end
  end
  local stack = Middleware.compose(middleware, Errors.wrap(dispatch))
  app.handle = function(raw: Server.Request): Types.Response
    local parts: Request.Parts? = nil
    local outcome: Types.Outcome? = nil
    if raw.path == "*" then
      outcome = Router.star(router, raw.method)
    else
      local canon, why = Router.canonical(raw.path)
      if canon == nil then
        outcome = { kind = "bad_path", detail = tostring(why), handler = router.miss, mount_path = "" }
      else
        parts = { path = canon.path, segments = canon.segments, trailing = canon.trailing }
        if canon.changed then
          outcome = { kind = "redirect", location = canon.path, handler = router.miss, mount_path = "" }
        end
      end
    end
    local req = Request.new(app, raw, parts or { path = "/", segments = {}, trailing = false })
    if trusted ~= nil then
      if not Request.trusts_host(trusted, req.host) then
        outcome = { kind = "bad_host", detail = "the host is not one this app answers to",
          handler = router.miss, mount_path = "" }
      end
    end
    req.outcome = outcome
    -- A `<close>` variable, not code after the call: a task killed where
    -- its handler waits (a client that went away mid-upload) runs the
    -- pending closes of its coroutine and nothing after them. Stream
    -- bodies the reply does not carry close when the handler returns; a
    -- reply that streams a Reader carries the cleanups, which close after
    -- it, the server's to close once it has written the reply.
    local answering <close>: Answering = { req = req, answered = false }
    local began = if Measured.tell ~= nil then Clock.monotonic_ns() else 0 end
    local ok, reply = pcall(stack, req)
    local tell = Measured.tell
    if tell ~= nil then
      local route = req.route
      tell("serve", if route ~= nil then req.method .. " " .. route.pattern else "no route" end, began, not ok or reply.status >= 500)
    end
    if not ok then error(reply, 0) end
    local sent = reply
    local given = sent.body
    for _, body in ipairs(req.bodies) do
      if body ~= given then
        local _, _ = body:close()
      end
    end
    if given ~= nil and not given is string and #req.cleanups > 0 then
      sent.body = carried(given, req.cleanups)
    else
      for _, cleanup in ipairs(req.cleanups) do
        local _, _ = cleanup:close()
      end
    end
    answering.answered = true
    return sent
  end
  return app
end

--- What a refusal of a development-mode app says to do: the variable may be
--- left over in the environment of a deployment, where nobody set `enabled`.
local DEV_OFF <const> = "unset COSMIC_WEB_DEV (1 turns development mode on), " ..
  "or drop `enabled = true` from Dev.app's options, to serve as in production"

--- Runs `app` over [`Server.serve`]: its lifespan first, in a task of
--- the server's run before it listens, then the server until it stops,
--- then the lifespan's cleanup. [`Web.serve`] is this function.
---
--- It returns once the server stops: SIGHUP, SIGINT or SIGTERM stops it, as
--- `server:stop()` does. It returns nil and a [`Failure`] when:
---
--- - the lifespan returns nil and a Failure;
--- - an address cannot be listened at, or the first load of the
---   certificate fails for good;
--- - the app is in development mode ([`Dev.app`]) and a listener is beyond
---   the loopback, a socket file or a stack's, or the app has a
---   `trusted_proxy`;
--- - `tailnet` is given and the machine's tailscaled cannot be asked or
---   refuses, or its node cannot serve: it is not running, or has no
---   address or certificate name to serve at.
---
--- It raises for more than one of `acme`, `tls` and `tailnet`, for an
--- option of the wrong shape, and when called in a task of a [`Poll.run`], as
--- [`Server.serve`] does. What the lifespan, `on_ready` or `on_listen` raises,
--- it raises, once the server has closed. Returns true once the server has
--- stopped cleanly, or nil and why it did not serve, or did not stop cleanly.
function App.serve(app: Types.App, opts: Types.ServeOptions): (true) | (nil, Failure)
  local given: Server.Options = opts.server or {}
  local sink = assert(app.spec.sink)
  local listeners: mut {Net.Address} = {}
  for _, address in ipairs(given.listeners or {}) do
    listeners[#listeners + 1] = address
  end
  local tls = given.tls
  local clear = given.clear
  local handle = app.handle
  local acme = opts.acme
  if acme ~= nil then
    if tls ~= nil or (opts.tailnet ~= nil and opts.tailnet ~= false) then
      error("web: serve takes one of acme, tls and tailnet", 2)
    end
    tls = acme.certs
    handle = acme:handler(app.handle)
    if #listeners == 0 then listeners[1] = Net.tcp("0.0.0.0", 443) end
    if clear == nil then clear = { Net.tcp("0.0.0.0", 80) } end
  end
  local tailnet = opts.tailnet
  -- Through the daemon's Serve: what files its configuration once the
  -- listener is open, and what removes the socket after (`unplace`).
  local put_up: (function(): (Tailscale.Serving) | (nil, Failure))? = nil
  local unplace: function()? = nil
  local socket: string? = nil
  -- Refuses to serve, removing what Serve's socket left first.
  local function declined(why: Failure): (nil, Failure)
    local undo = unplace
    if undo ~= nil then undo() end
    return nil, why
  end
  if tailnet ~= nil and tailnet ~= false then
    if tls ~= nil then error("web: serve takes tls or tailnet, not both", 2) end
    -- Required here, so an app that serves no tailnet loads no client of
    -- tailscaled.
    local Tailnet = require("cosmic.web.tailnet")
    local reached, why = Tailnet.serving(if tailnet is boolean then {} else tailnet end)
    if reached == nil then return nil, why end
    for _, address in ipairs(reached.listeners) do
      listeners[#listeners + 1] = address
    end
    tls = reached.certs
    put_up, unplace = reached.put_up, reached.cleanup
    socket = reached.socket
  end
  -- Every address served, `clear`'s too, for the loopback checks below.
  -- A socket file counts as beyond the loopback here: it is how a proxy
  -- (nginx, or the daemon's Serve and Funnel) reaches an app, so its
  -- clients may be anywhere. So does every listener of `listening`,
  -- whatever its address: a stack's connections come over a tunnel.
  local everywhere: mut {Net.Address} = { table.unpack(listeners) }
  local function machine_only(address: Net.Address): boolean
    return address.kind ~= "unix" and Net.loopback(address)
  end
  for _, address in ipairs(clear or {}) do
    everywhere[#everywhere + 1] = address
  end
  -- A stack's connections are noted by the listener each names, which
  -- Web.tailnet with no node names no one at: the machine's daemon
  -- knows nothing of a stack's addresses. Kept across serves of the app.
  local listening: mut {Net.Acceptor} = {}
  for _, acceptor in ipairs(given.listening or {}) do
    local noted: Noted = { address = acceptor.address, inner = acceptor, opened = app.opened }
    listening[#listening + 1] = noted
  end
  local beyond = #(given.listening or {}) > 0
  for _, address in ipairs(everywhere) do
    if not machine_only(address) then beyond = true end
  end
  if app.spec.dev == true then
    if app.proxies ~= nil then
      return declined(Failure.new("web: an app in development mode (Dev.app) cannot also have a trusted_proxy; " .. DEV_OFF))
    end
    sink:line("development mode: stacks are shown and pages reload; serving on the loopback only")
    if beyond then
      return declined(Failure.new("web: an app in development mode (Dev.app) serves only on the loopback, " ..
          "never a socket file or a stack's listener; " .. DEV_OFF))
    end
  end
  if app.spec.debug == true and beyond then
    sink:line("debug is on and the app listens beyond the loopback: a fault shows its stack to whoever asks")
  end
  app.stopped = false
  app.stream_limit = app.spec.max_streams or (((given.limits or {}).connections or 256) // 2)
  app.client_stream_limit = per_client_limit(app)
  local served: Served = { failure = nil, shutdown = nil }
  local lifespan = app.spec.lifespan
  -- In a task of the server's run, before it listens: the lifespan may
  -- wait on Poll.
  local function start(): (true) | (nil, Failure)
    if lifespan == nil then return true end
    local cleanup, why = lifespan(app)
    if cleanup == nil then return nil, why end
    if cleanup ~= false then served.shutdown = cleanup end
    return true
  end
  -- The matched route's own limit; nil, the server's, for any other
  -- outcome (a miss, a redirect, a mount of a handler) and for a request
  -- the app refuses before any route runs: a host outside
  -- `trusted_hosts`, or one in the clear under `acme`, which only
  -- redirects it or answers a challenge. The
  -- request is matched again in `app.handle`: a match does not wait or
  -- raise, and the head's size bounds its cost.
  local router = app.router
  local trusted = app.spec.trusted_hosts
  local function body_limit(raw: Server.Request): integer?
    if acme ~= nil and raw.tls == nil then return nil end
    if trusted ~= nil and not Request.trusts_host(trusted, Request.host_of(app, raw)) then
      return nil
    end
    local outcome = router:match(raw.method, raw.path)
    local route = outcome.route
    if outcome.kind ~= "match" or route == nil then return nil end
    return route.body_limit
  end
  local filed: Tailscale.Serving? = nil
  local refusal: Failure? = nil
  local on_ready = given.on_ready
  local function ready(addresses: {Net.Address}, server: Net.Server)
    if put_up ~= nil then
      -- The daemon may pass a request on as soon as it has the
      -- configuration, before its reply to put_up arrives here: the
      -- socket is the daemon's from the moment it is filed.
      for _, address in ipairs(addresses) do
        if address.kind == "unix" and address.path == socket then app.opened[address] = "serve" end
      end
      local made, refused = put_up()
      if made == nil then
        refusal = refused
        server:stop()
        return
      end
      filed = made
    end
    if on_ready ~= nil then on_ready(addresses, server) end
  end
  local ran, raised = pcall(function()
    local ok, why = Server.serve({
      listen = given.listen,
      listeners = listeners, listening = if given.listening ~= nil then listening else nil end, clear = clear, limits = given.limits, tls = tls, timeout_ns = given.timeout_ns,
      idle_ns = given.idle_ns, head_ns = given.head_ns, body_ns = given.body_ns, compress = given.compress,
      grace_ns = given.grace_ns or GRACE_NS, on_start = start, on_ready = ready, on_listen = given.on_listen,
      -- The lifespan's cleanup runs in the run, so what its start began
      -- there (a tailnet node's tasks) ends before the run waits for it.
      on_end = function()
        local shutdown = served.shutdown
        served.shutdown = nil
        if shutdown ~= nil then
          local trouble = raised_by(shutdown)
          if trouble ~= nil then sink:line("lifespan cleanup: " .. trouble) end
        end
      end,
      handle = handle, refuse = handle, body_limit = body_limit,
      on_stop = function(server: Net.Server)
        app.stopped = true
        -- The daemon stops sending requests before those in flight drain.
        local made = filed
        if made ~= nil then
          local closed, why = made:close()
          if not closed then
            sink:line("tailnet: taking down the Serve configuration: " .. tostring(why))
          end
        end
        for _, fn in ipairs(app.stoppers) do
          local trouble = raised_by(fn)
          if trouble ~= nil then sink:line("on_stop: " .. trouble) end
        end
        for _, hub in ipairs(assert(app.spec.hubs)) do
          local trouble = raised_by(function() hub:close() end)
          if trouble ~= nil then sink:line("on_stop: " .. trouble) end
        end
        local open: mut {function()} = {}
        for _, close in pairs(app.streams) do
          open[#open + 1] = close
        end
        for _, close in ipairs(open) do
          local trouble = raised_by(close)
          if trouble ~= nil then sink:line("on_stop: " .. trouble) end
        end
        if given.on_stop ~= nil then given.on_stop(server) end
      end,
      on_error = function(trouble: string) sink:line(trouble) end,
    })
    if not ok then served.failure = why end
  end)
  local made = filed
  if made ~= nil then local _, _ = made:close() end
  local undo = unplace
  if undo ~= nil then undo() end
  local shutdown = served.shutdown
  if shutdown ~= nil then
    local trouble = raised_by(shutdown)
    if trouble ~= nil then sink:line("lifespan cleanup: " .. trouble) end
  end
  if not ran then error(raised, 0) end
  local failure = served.failure
  if failure ~= nil then return nil, failure end
  -- A configuration the daemon refused stops the server, which then
  -- returns as a stopped one does.
  local refused = refusal
  if refused ~= nil then return nil, refused end
  return true
end

return App
