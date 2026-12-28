--- An app: the routes compiled, the middleware folded around the router, the
--- handler that responds to a server's request, and [`Web.serve`], which
--- runs it over [`cosmic.http.server`] with its lifespan and graceful stop.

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
-- Type-only import so an app that does not serve a tailnet does not load the tailscaled client.
local type Tailscale = require("cosmic.tailscale")
local Defer = require("cosmic.defer")
local Measured = require("internal.cosmic.measured")
local Share = require("internal.cosmic.web_share")
local Types = require("cosmic.web.types")

--- Closes resources opened by `req` if its handler did not return a response. Held in a `<close>` variable while
--- serving the request.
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

--- A response's Reader body that closes the request's cleanups (such as spooled upload files) after closing itself.
--- This lets a handler stream from an upload and removes the files once the response is written.
local class Carrier is Stream.Reader
  inner: Stream.Reader
  rest: {Stream.Reader}
  mut closed: boolean
  --- Present when `inner` can skip, forwarding the call to `inner`.
  skip?: function(Carrier, integer): (true) | (nil, Failure)

  function read(self, max?: integer): (string | false) | (nil, Failure)
    return self.inner:read(max)
  end

  --- Closes the body, then the rest. Each close is protected so one that raises leaves none after it open, and
  --- anything the body's close raised is raised again once all have run.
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

--- Returns `body` wrapped so `rest` closes after it.
local function carried(body: Stream.Reader, rest: {Stream.Reader}): Stream.Reader
  local carrier: Carrier = { inner = body, rest = rest, closed = false,
    skip = if body.skip ~= nil then carrier_skip else nil end }
  return carrier
end

--- How long requests in flight have to finish once the server stops.
local GRACE_NS <const> = Clock.seconds(10)

--- How [`Web.serve`]'s server ended: the failure if it failed, or nil otherwise.
local record Served
  mut failure: Failure?
  --- Cleanup function returned by the lifespan once it has run.
  mut shutdown?: Types.Shutdown
end

--- The streams an app allows when it is not served: half the server's
--- default of 256 connections.
local DEFAULT_STREAM_LIMIT <const> = 128

--- Returns the maximum event streams one client of `app` may hold: `max_streams_per_client`, or a quarter of the
--- stream limit (at least 1).
local function per_client_limit(app: Types.App): integer
  return app.spec.max_streams_per_client or math.max(app.stream_limit // 4, 1)
end

--- Wraps a 101 `reply` for `req` so the upgraded connection (`upgrade`, from [`WebSocket.accept`]) counts against the
--- app and client stream limits while open. Returns a 503 response if either limit is already reached.
local function counted(app: Types.App, req: Types.Request, reply: Types.Response,
                       upgrade: function(Server.Upgraded)): Types.Response
  local client = Share.client_key(req)
  local full = Share.refusal(app, client, "sockets")
  if full ~= nil then
    return Response.text(full, { status = 503, headers = { ["Retry-After"] = "5" } })
  end
  local out = Response.copy(reply)
  out.upgrade = function(handed: Server.Upgraded)
    -- Other connections may have taken the remaining slots while the 101 waited to be written; close this one if so.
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

--- Whether `v` has a method `close`.
local function closes(v: any): boolean
  return v is {any: any} and type(v["close"]) == "function"
end

--- Calls `fn` and returns what it raised as a string, or nil if it returned normally.
local function raised_by(fn: function()): string?
  local ok, err = pcall(fn)
  if ok then return nil end
  return tostring(err)
end

--- Wraps an acceptor in `server.listening` for [`Web.serve`] and records each accepted connection's listener in
--- `opened`. A stack's listener may wrap another (for example, a [`cosmic.tailnet`] node uses its stack's listener),
--- so this acceptor's own `address` may not match `raw.listener`.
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

--- What [`Web.app`] makes.
local class Built is Types.App
  function url_for(self, name: string, params?: {string: string | integer},
                   query?: {string:string}): (string) | (nil, Failure)
    return self.router:reverse(name, params, query)
  end

  function stopping(self): boolean
    return self.stopped
  end

  function get<T>(self, key: Types.Key<T>): T?
    return key.held[self.slots]
  end

  function set<T>(self, key: Types.Key<T>, value: T)
    key.held[self.slots] = value
  end

  function on_stop(self, fn: function())
    self.stoppers[#self.stoppers + 1] = fn
  end
end

--- Placeholder handler used while [`Web.app`] is still building the app.
local function unbuilt(_: Server.Request): Types.Response
  error("web: the app is not built yet", 2)
end

--- See [`Web.app`].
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
    if not closes(hub) then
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
  local app: Built = { spec = kept, slots = {}, router = router, handle = unbuilt, stopped = false, stoppers = {},
    streams = {}, stream_count = 0, stream_limit = kept.max_streams or DEFAULT_STREAM_LIMIT,
    client_streams = {}, client_stream_limit = 0, proxies = proxies, opened = setmetatable({}, { __mode = "k" }) }
  app.client_stream_limit = per_client_limit(app)
  local function dispatch(req: Types.Request): Types.Response
    local given = req.outcome
    if given == nil and kept.builtin == true and req.segments[1] == "_web" then
      -- Checked before routes so a catch-all route cannot shadow built-in files. Built-in files load on demand.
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
    -- Uses a `<close>` variable rather than cleanup after the call: if a task is killed while its handler waits (for
    -- example, a client disconnects mid-upload), the coroutine runs pending `<close>` handlers and nothing after
    -- them. Stream bodies not carried by the reply close when the handler returns. A reply that streams a Reader
    -- carries the cleanups and closes them after itself, once the server finishes writing the reply.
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

--- Remediation text when refusing a development-mode app: the environment variable may be left over in a deployment
--- even when nobody set `enabled`.
local DEV_OFF <const> = "unset COSMIC_WEB_DEV (1 turns development mode on), " ..
  "or drop `enabled = true` from Dev.app's options, to serve as in production"

--- See [`Web.serve`].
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
  -- For the daemon's Serve: what registers its configuration once the listener is open, and what removes the socket
  -- afterward (`unplace`).
  local put_up: (function(): (Tailscale.Serving) | (nil, Failure))? = nil
  local unplace: function()? = nil
  local socket: string? = nil
  -- Fails to serve after cleaning up Serve's socket.
  local function declined(why: Failure): (nil, Failure)
    local undo = unplace
    if undo ~= nil then undo() end
    return nil, why
  end
  if tailnet ~= nil and tailnet ~= false then
    if tls ~= nil then error("web: serve takes tls or tailnet, not both", 2) end
    -- Loaded here so an app that does not serve a tailnet does not load the tailscaled client.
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
  -- Records each stack connection's listener, kept across serves of the app. Web.tailnet without a node identifies no
  -- one on those listeners because the machine's daemon knows nothing of a stack's addresses.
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
  -- Runs in a task of the server before it listens, because the lifespan may wait on Poll.
  local function start(): (true) | (nil, Failure)
    if lifespan == nil then return true end
    local cleanup, why = lifespan(app)
    if cleanup == nil then return nil, why end
    if cleanup ~= false then served.shutdown = cleanup end
    return true
  end
  -- Returns the matched route's body limit, or nil to use the server's limit. Returns nil for any other outcome (a
  -- miss, a redirect, or a mounted handler) and for requests refused before routing: a host outside `trusted_hosts`,
  -- or a cleartext request under `acme` (which only redirects or responds to a challenge). `app.handle` matches the
  -- request again. Matching does not wait or raise, and the head's size bounds its cost.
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
      -- The lifespan's cleanup runs inside the server run, so tasks started by the lifespan (such as a tailnet node's
      -- tasks) end before the run waits for them.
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
  -- If the daemon refused the configuration, the server stopped and returned normally, so return that refusal here.
  local refused = refusal
  if refused ~= nil then return nil, refused end
  return true
end

return App
