--- A web application on [`cosmic.http.server`]: a route table in code, a
--- request and a response that are plain typed data, middleware, an
--- exception layer and error pages, and an in-process test client. It
--- makes an htmx page, a JSON API, or both in one program a matter of a
--- list of routes and a call to [`Web.serve`].
---
---     local Net = require("cosmic.net")
---     local Web = require("cosmic.web")
---
---     local app = Web.app{
---       routes = {
---         Web.get("/", function(req: Web.Request): Web.Response
---           return Web.json({ hello = "world" })
---         end, { name = "home" }),
---         Web.get("/items/:id", function(req: Web.Request): Web.Response
---           return Web.json({ id = req.params["id"]! })
---         end, { name = "item" }),
---       },
---       middleware = { Web.access_log() },
---     }
---     assert(Web.serve(app, { server = { listeners = { Net.tcp("127.0.0.1", 8080) } } }))
---
--- - A [`Web.Request`] wraps the server's, with the canonical path, the
---   matched route's `params`, lazy `bytes`, `text` and `query`, and typed
---   per-request state ([`Web.key`], `req:get`, `req:set`).
--- - A [`Web.Response`] is the server's own reply: [`Web.html`],
---   [`Web.json`], [`Web.text`], [`Web.redirect`], [`Web.empty`],
---   [`Web.stream`] and [`Web.problem`] make one, and [`Web.add_header`]
---   appends a header line (a `Set-Cookie`, a `Vary` token).
--- - Routes are data ([`Web.route`], [`Web.get`], [`Web.mount`]) that
---   [`Web.app`] compiles. The most specific route wins whatever the order,
---   a path is canonical before any middleware sees it, a HEAD is handled
---   by the GET, an OPTIONS and a 405 by `Allow`, and
---   `app:url_for("item", { id = 7 })` builds a URL back.
--- - A typed route (a route given a [`Web.typed`] handler) names
---   [`cosmic.shape`] specs for its path, query and body ([`Web.input`]); its
---   handler is given the checked records, and input that fails them is
---   responded to before it runs (see cosmic.web.input).
--- - Middleware is a function from a handler to a handler, stacked app,
---   then mount, then route. The exception layer sits inside the app's
---   middleware, so a 500 passes out through all of it; with `debug` off
---   it tells the client nothing of the fault.
--- - [`Web.test_client`] calls the app in-process and fails a reply the
---   server would refuse; [`Web.with_server`] serves it on the loopback for
---   what only the wire shows.
---
--- A handler runs in its connection's task, so it must not block the
--- thread: see [`Server.serve`].

local App = require("cosmic.web.app")
local ClientCert = require("cosmic.web.client_cert")
local Identity = require("cosmic.web.identity")
local Html = require("cosmic.html")
local Stack = require("cosmic.web.middleware")
local Request = require("cosmic.web.request")
local Response = require("cosmic.web.response")
local Route = require("cosmic.web.route")
local Router = require("cosmic.web.router")
-- Only the type: the test clients load where a test asks for one.
local type Testing = require("cosmic.web.testing")
local Typed = require("cosmic.web.typed")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local type Failure = require("cosmic.failure")
local type Json = require("cosmic.json")
local Types = require("cosmic.web.types")
-- Only the type: the tailnet middleware, and the client of tailscaled it
-- carries, load where an app asks for it.
local type Tailnet = require("cosmic.web.tailnet")
-- Only the type: the login, and the client of the provider it carries,
-- load where an app asks for it.
local type Login = require("cosmic.web.login")
local type Oidc = require("cosmic.web.oidc")
local type Tls = require("cosmic.tls")
local type StaticFiles = require("cosmic.web.static")
-- Only the type: passkeys, and the WebAuthn checks they carry, load where
-- an app asks for them.
local type Passkeys = require("cosmic.web.passkeys")
local type Sqlite = require("cosmic.sqlite")
-- Only the type: WebSockets load where an app accepts one.
local type WebSocket = require("cosmic.http.websocket")

local record Web
  --- What a handler returns: the server's own [`Server.Reply`].
  type Response = Types.Response
  --- Responds to one request.
  type Handler = Types.Handler
  --- A handler that reads typed input first: see [`Types.TypedHandler`].
  type TypedHandler = Types.TypedHandler
  --- What handles a route, a plain or a typed handler: see [`Types.Handles`].
  type Handles = Types.Handles
  --- Wraps a [`Web.Handler`] in another, once, when the app is built.
  type Middleware = Types.Middleware
  --- What an app's `lifespan` returns to clean up.
  type Shutdown = Types.Shutdown
  --- A typed key for per-request or per-app state: see [`Web.key`].
  type Key<T> = Types.Key<T>
  --- Where a request came from.
  type Client = Types.Client
  --- What a request matched.
  type RouteInfo = Types.RouteInfo
  --- What the router decided for a request.
  type Outcome = Types.Outcome
  --- A request, as handlers and middleware see it.
  type Request = Types.Request
  --- Where an app writes its lines.
  type Sink = Types.Sink
  --- One route or mount.
  type Route = Types.Route
  --- What a route constructor takes beside the handler.
  type RouteOptions = Types.RouteOptions
  --- What a mount constructor takes.
  type MountOptions = Types.MountOptions
  --- What [`Web.router`] takes.
  type RouterOptions = Types.RouterOptions
  --- Routes compiled for matching.
  type Router = Types.Router
  --- What [`Web.app`] takes.
  type AppSpec = Types.AppSpec
  --- A built app.
  type App = Types.App
  --- What [`Web.serve`] takes.
  type ServeOptions = Types.ServeOptions
  --- What a response constructor takes beside its body.
  type ResponseOptions = Types.ResponseOptions
  --- What [`Web.access_log`] takes.
  type AccessLogOptions = Stack.AccessLogOptions
  --- What a test client's request takes.
  type TestOptions = Types.TestOptions
  --- A reply as a test client saw it.
  type TestResponse = Types.TestResponse
  --- The type of an absent slot of a typed route.
  type None = Types.None
  --- Input that was refused: see [`Input.Invalid`].
  type Invalid = Types.Invalid
  --- What a reader or binder of input returns: see [`Types.Parsed`].
  type Parsed<T> = Types.Parsed<T>
  --- Responds to input that fails a typed route's specs.
  type InvalidHandler = Types.InvalidHandler
  --- A typed route's body slot.
  type Body<B is Some> = Types.Body<B>
  --- A typed route's three slots.
  type Input<P is Some, Q is Some, B is Some> = Types.Input<P,Q,B>
  --- An app driven in-process. Hold it in a `<close>` variable to run the app's cleanup at the end of the block.
  type TestClient = Testing.Client
  --- A client of an app served on the loopback.
  type LoopbackClient = Testing.Loopback
  --- What [`Web.with_server`] takes besides the app and the test.
  type ServerOptions = Testing.ServerOptions

  --- A typed key into a request's or an app's state, a table that names
  --- itself: `local SESSION: Web.Key<Session> = Web.key("session")`, then
  --- `req:set(SESSION, s)` and `req:get(SESSION)`. A module exports the keys
  --- it owns; two keys of one name are two keys.
  key: function<T>(name: string): Types.Key<T>

  --- Makes `body`, only [`Html.SafeHtml`] (a string does not type-check), a page
  --- or a fragment of `text/html`: see [`Response.html`].
  html: function(body: Html.SafeHtml, opts?: Types.ResponseOptions): Types.Response
  --- Makes `value` a JSON body, `nosniff`; a value that cannot be encoded raises,
  --- and the exception layer responds 500: see [`Response.json`].
  json: function(value: Json.Value, opts?: Types.ResponseOptions): Types.Response
  --- Makes `body` a plain-text body: see [`Response.text`].
  text: function(body: string, opts?: Types.ResponseOptions): Types.Response
  --- Redirects, 303 unless told, to a local path; any other target, an
  --- absolute URL too, raises, which keeps a client-sent `next` from an open
  --- redirect: see [`Response.redirect`].
  redirect: function(location: string, opts?: Types.ResponseOptions): Types.Response
  --- Redirects, 303 unless told, to an absolute http(s) URL the program chose
  --- (never a client-sent one): see [`Response.redirect_external`].
  redirect_external: function(location: string, opts?: Types.ResponseOptions): Types.Response
  --- Takes a redirect target a client sent where it is a local path, else a default: see [`Response.safe_next`].
  safe_next: function(input: string?, default: string): string
  --- Whether a text is a path on this origin: see [`Response.local_path`].
  local_path: function(target: string): boolean
  --- Returns a response with no body, 204 unless told: see [`Response.empty`].
  empty: function(status?: integer, opts?: Types.ResponseOptions): Types.Response
  --- What [`Web.file`] takes: see [`StaticFiles.FileOptions`].
  type FileOptions = StaticFiles.FileOptions
  --- Returns the reply for one file, with ETag, 304 and Range: see [`StaticFiles.file`].
  file: function(req: Types.Request, path: string, opts?: StaticFiles.FileOptions): Types.Response
  --- Returns a response with a Reader body read as it is sent: see [`Response.stream`].
  stream: function(body: Stream.Reader, content_type: string,
      opts?: Types.ResponseOptions): Types.Response
  --- Answers a request that asks for a WebSocket, which `serve` then holds:
  --- [`WebSocket.accept`] for a web request. A page may open one from the
  --- request's host or one of `opts.origins`; any other gets 403, and so does
  --- an unlisted page over http:// where the request's scheme is https. Behind a proxy
  --- that ends TLS, set `trusted_proxy`, or the app does not know the scheme.
  --- The request sets `opts.host` and `opts.secure`, whatever was given.
  ---
  ---     Web.get("/ws", function(req: Web.Request): Web.Response
  ---       return Web.websocket(req, function(ws: WebSocket.Socket) ... end)
  ---     end)
  websocket: function(req: Types.Request, serve: function(WebSocket.Socket),
      opts?: WebSocket.AcceptOptions): Types.Response
  --- Returns a response with an RFC 9457 problem body: see [`Response.problem`].
  problem: function(status: integer, detail?: string, extra?: {string: Json.Value}): Types.Response
  --- Ends the request with an error status from anywhere, with a detail the
  --- error page shows; it returns a response only to type-check
  --- `return Web.abort(404)`: see [`Response.abort`].
  abort: function(status: integer, detail?: string, extra?: {string: Json.Value},
    headers?: {string: string}): Types.Response
  --- Reads the first value of a response header, in any case: see [`Response.header`].
  header: function(res: Types.Response, name: string): string?
  --- Replaces a response header, whatever case it was set in; raises for
  --- `Set-Cookie`, which [`Web.add_header`] appends to: see [`Response.set_header`].
  set_header: function(res: Types.Response, name: string, value: string)
  --- Appends a line to a response header: a second `Set-Cookie` keeps the first,
  --- and a `Vary` token is merged into the line instead of repeated: see
  --- [`Response.add_header`].
  add_header: function(res: Types.Response, name: string, value: string)

  --- A route for some methods at a pattern: see [`Route.route`].
  route: function(methods: string | {string}, pattern: string, handler: Types.Handles,
      opts?: Types.RouteOptions): Types.Route
  --- A route for GET: see [`Route.get`].
  get: function(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  --- A route for POST: see [`Route.post`].
  post: function(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  --- A route for PUT: see [`Route.put`].
  put: function(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  --- A route for PATCH: see [`Route.patch`].
  patch: function(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  --- A route for DELETE: see [`Route.delete`].
  delete: function(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  --- A prefix with routes below it: see [`Route.mount`].
  mount: function(prefix: string, routes: {Types.Route}, opts?: Types.MountOptions): Types.Route
  --- A prefix whose every request goes to one handler: see [`Route.mount_handler`].
  mount_handler: function(prefix: string, handler: Types.Handler,
      opts?: Types.MountOptions): Types.Route

  --- The spec of an absent path or query slot of [`Web.input`].
  NONE: Shape.Typed<Types.None>
  --- The body slot of a typed route that reads none.
  no_body: Types.Body<Types.None>
  --- A JSON body slot: see [`Typed.json_body`].
  json_body: function<B is Some>(t: Shape.Typed<B>): Types.Body<B>
  --- An urlencoded form body slot: see [`Typed.form_body`].
  form_body: function<B is Some>(t: Shape.Typed<B>): Types.Body<B>
  --- A multipart/form-data body slot: see [`Typed.multipart_body`].
  multipart_body: function<B is Some>(t: Shape.Typed<B>): Types.Body<B>
  --- The path, query and body specs of a typed route: see [`Typed.input`].
  input: function<P is Some, Q is Some, B is Some>(path: Shape.Typed<P>, query: Shape.Typed<Q>,
      body: Types.Body<B>): Types.Input<P,Q,B>
  --- A handler that reads typed input before it runs, for a route to take: see [`Typed.typed`].
  typed: function<P is Some, Q is Some, B is Some>(input: Types.Input<P,Q,B>,
      fn: function(Types.Request, P, Q, B): Types.Response): Types.TypedHandler

  --- Middleware writing one line per request: see [`Stack.access_log`].
  access_log: function(opts?: Stack.AccessLogOptions): Types.Middleware
  --- A sink writing lines to standard error: see [`Stack.stderr_sink`].
  stderr_sink: function(name?: string): Types.Sink

  --- Who a request comes from, by each way there is: see [`Identity.Who`].
  type Who = Identity.Who
  --- Who `req` comes from: on the tailnet, by a login with OpenID Connect or a passkey, and by its client
  --- certificate. See [`Identity.who`].
  who: function(req: Types.Request): Identity.Who

  --- Who a request comes from on the tailnet: see [`Tailnet.Identity`].
  type TailnetIdentity = Tailnet.Identity
  --- What [`Web.tailnet`] takes: see [`Tailnet.Options`].
  type TailnetOptions = Tailnet.Options
  --- Middleware that finds who each request comes from on the tailnet:
  --- see [`Tailnet.middleware`].
  tailnet: function(opts?: Tailnet.Options): Types.Middleware
  --- Whether Funnel brought a request from the internet: see
  --- [`Tailnet.funnel`].
  tailnet_funnel: function(req: Types.Request): boolean
  --- Middleware that refuses a request without a tailnet capability:
  --- see [`Tailnet.require_cap`].
  require_cap: function(name: string): Types.Middleware
  --- Middleware that refuses a request without a verified client
  --- certificate, or one `accept` refuses: see [`ClientCert.require`].
  require_client_cert: function(accept?: function(peer: Tls.Peer): boolean): Types.Middleware

  --- Who logged in with an OpenID Connect provider: see [`Oidc.Identity`].
  type OidcIdentity = Oidc.Identity
  --- What [`Web.oidc`] takes: see [`Oidc.Options`].
  type OidcOptions = Oidc.Options
  --- What [`Web.oidc`] finds of its provider: see [`Oidc.Provider`].
  type OidcProvider = Oidc.Provider
  --- How [`Web.oidc`] reaches its provider: see [`Oidc.Fetch`].
  type OidcFetch = Oidc.Fetch
  --- Middleware of a login with an OpenID Connect provider: see
  --- [`Oidc.middleware`].
  oidc: function(opts: Oidc.Options): Types.Middleware
  --- Whose login [`Web.require_login`] takes.
  type LoginBy = Login.By
  --- Middleware that requires a login: of [`Web.oidc`] or of
  --- [`Web.passkeys`], or of the one `by` names. A GET or HEAD that would
  --- take HTML is sent to [`Web.oidc`]'s login path, to come back here
  --- after; any other request with nobody logged in gets 401, as does each
  --- where only [`Web.passkeys`] runs or `by` is "passkey", whose login is a
  --- script of the app's own page. Put it inside the login's middleware, on
  --- the app, a mount or a route. Where both run, a passkey counts for as
  --- long as [`Web.passkeys`] says, also once the provider's login that
  --- registered it is past [`Web.oidc`]'s `max_age_ns`: name "oidc" where only
  --- the provider may say who comes in.
  require_login: function(by?: Login.By): Types.Middleware

  --- Who logged in with a passkey: see [`Passkeys.Identity`].
  type PasskeyIdentity = Passkeys.Identity
  --- What [`Web.passkeys`] takes: see [`Passkeys.Options`].
  type PasskeyOptions = Passkeys.Options
  --- Who a passkey is registered for: see [`Passkeys.User`].
  type PasskeyUser = Passkeys.User
  --- Where passkeys are kept: see [`Passkeys.Store`].
  type PasskeyStore = Passkeys.Store
  --- What [`Web.passkey_store`] takes: see [`Passkeys.StoreOptions`].
  type PasskeyStoreOptions = Passkeys.StoreOptions
  --- Middleware of passkey registration and login: see
  --- [`Passkeys.middleware`].
  passkeys: function(opts: Passkeys.Options): Types.Middleware
  --- A store of passkeys in SQLite: see [`Passkeys.sqlite_store`].
  passkey_store: function(db: Sqlite.Handle, opts?: Passkeys.StoreOptions): (Passkeys.Store) | (nil, Failure)

  --- Compiles routes and middleware into an app: see [`App.new`].
  app: function(spec: Types.AppSpec): Types.App
  --- Serves an app until the server stops: at a SIGHUP, SIGINT or
  --- SIGTERM, or a call of its `stop`. Then true, or nil and a [`Failure`]
  --- when the lifespan, a listener or the tailnet refuses, or the app is in
  --- development mode and has a `trusted_proxy` or a listener beyond the
  --- loopback. Raises for more than one of `acme`, `tls` and `tailnet`.
  --- [`App.serve`] lists every case.
  serve: function(app: Types.App, opts: Types.ServeOptions): (true) | (nil, Failure)

  --- A client calling an app in-process: see [`Testing.test_client`].
  test_client: function(app: Types.App): Testing.Client
  --- Runs a test with a client in one event loop, the lifespan around it: see [`Testing.with_client`].
  with_client: function(app: Types.App, fn: function(client: Testing.Client))
  --- Runs a test with a client of the app served on the loopback: see [`Testing.with_server`].
  with_server: function(app: Types.App, fn: function(client: Testing.Loopback), opts?: Testing.ServerOptions)
end

Web.key = Request.key
Web.html = Response.html
Web.json = Response.json
Web.text = Response.text
Web.redirect = Response.redirect
Web.redirect_external = Response.redirect_external
Web.safe_next = Response.safe_next
Web.local_path = Response.local_path
Web.empty = Response.empty
Web.stream = Response.stream
Web.file = function(req: Types.Request, path: string, opts?: StaticFiles.FileOptions): Types.Response
  return require("cosmic.web.static").file(req, path, opts)
end
Web.websocket = function(req: Types.Request, serve: function(WebSocket.Socket),
                         opts?: WebSocket.AcceptOptions): Types.Response
  return require("cosmic.http.websocket").accept(req.raw, serve, {
    ...(opts or {}), host = req.host, secure = req.scheme == "https",
  })
end
Web.problem = Response.problem
Web.abort = Response.abort
Web.header = Response.header
Web.set_header = Response.set_header
Web.add_header = Response.add_header
Web.route = Route.route
Web.get = Route.get
Web.post = Route.post
Web.put = Route.put
Web.patch = Route.patch
Web.delete = Route.delete
Web.mount = Route.mount
Web.mount_handler = Route.mount_handler
Web.NONE = Typed.NONE
Web.no_body = Typed.no_body
Web.json_body = Typed.json_body
Web.form_body = Typed.form_body
Web.multipart_body = Typed.multipart_body
Web.input = Typed.input
Web.typed = Typed.typed
Web.access_log = Stack.access_log
Web.stderr_sink = Stack.stderr_sink
Web.app = App.new
Web.tailnet = function(opts?: Tailnet.Options): Types.Middleware
  return require("cosmic.web.tailnet").middleware(opts)
end
Web.tailnet_funnel = function(req: Types.Request): boolean
  return require("cosmic.web.tailnet").funnel(req)
end
Web.require_cap = function(name: string): Types.Middleware
  return require("cosmic.web.tailnet").require_cap(name)
end
Web.oidc = function(opts: Oidc.Options): Types.Middleware
  return require("cosmic.web.oidc").middleware(opts)
end
Web.require_login = function(by?: Login.By): Types.Middleware
  return require("cosmic.web.login").require(by)
end
Web.require_client_cert = ClientCert.require
Web.who = Identity.who
Web.passkeys = function(opts: Passkeys.Options): Types.Middleware
  return require("cosmic.web.passkeys").middleware(opts)
end
Web.passkey_store = function(db: Sqlite.Handle, opts?: Passkeys.StoreOptions): (Passkeys.Store) | (nil, Failure)
  return require("cosmic.web.passkeys").sqlite_store(db, opts)
end
Web.serve = App.serve
Web.test_client = function(app: Types.App): Testing.Client
  return require("cosmic.web.testing").test_client(app)
end
Web.with_client = function(app: Types.App, fn: function(client: Testing.Client))
  require("cosmic.web.testing").with_client(app, fn)
end
Web.with_server = function(app: Types.App, fn: function(client: Testing.Loopback), opts?: Testing.ServerOptions)
  -- A tail call, so that what [`with_server`] raises names the test that called it.
  return require("cosmic.web.testing").with_server(app, fn, opts)
end

--- Compiles `routes` into a router without an app, for tests and for
--- generated modules: `router:match(method, path)` says what an app would
--- do, and `router:reverse(name, params)` builds a URL. A route that cannot
--- be registered raises, naming the pattern. See [`Web.get`] for patterns.
--- `opts` is the trailing-slash policy.
function Web.router(routes: {Types.Route}, opts?: Types.RouterOptions): Types.Router
  local policy: Types.TrailingSlash? = nil
  if opts ~= nil then policy = opts.trailing_slash end
  return Router.build(routes, function(_req: Types.Request): Types.Response
    error("web: a router built by Web.router has no app to answer with", 0)
  end, policy)
end

return Web
