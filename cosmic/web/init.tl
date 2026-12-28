--- A web application on [`cosmic.http.server`] with a route table in code, plain typed request and response data,
--- middleware, an exception layer with error pages, and an in-process test client. Build an htmx page, a JSON API, or
--- both from a list of routes and a call to [`Web.serve`].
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
--- - A [`Web.Request`] wraps the server's, with the canonical path, the matched route's `params`, lazy `bytes`,
---   `text` and `query`, and typed per-request state ([`Web.key`], `req:get`, `req:set`).
--- - A [`Web.Response`] is the server's own reply. [`Web.html`], [`Web.json`], [`Web.text`], [`Web.redirect`],
---   [`Web.empty`], [`Web.stream`] and [`Web.problem`] build responses, and [`Web.add_header`] appends a header line
---   (such as `Set-Cookie` or a `Vary` token).
--- - Routes are data ([`Web.route`], [`Web.get`], [`Web.mount`]) that [`Web.app`] compiles. The most specific route
---   wins regardless of order, and paths are canonical before middleware sees them. A GET route handles HEAD, `Allow`
---   handles OPTIONS and 405, and `app:url_for("item", { id = 7 })` builds a URL back.
--- - A typed route uses a [`Web.typed`] handler and lists [`cosmic.shape`] specs for its path, query and body
---   ([`Web.input`]). The handler receives the checked records. Input that fails the specs receives a response before
---   the handler runs (see cosmic.web.input).
--- - Middleware is a function from a handler to a handler, stacked app, then mount, then route. The exception layer
---   sits inside the app's middleware, so a 500 passes out through all of it. With `debug` off, the response tells
---   the client nothing of the fault.
--- - [`Web.test_client`] calls the app in-process and fails a reply the server would refuse. [`Web.with_server`]
---   serves the app on loopback to test what only the wire shows.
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

  --- Returns a typed key for request or app state. For example, declare
  --- `local SESSION: Web.Key<Session> = Web.key("session")`, then call `req:set(SESSION, s)` and `req:get(SESSION)`
  --- (an app has both methods too). A module exports the keys it owns. Two keys with the same name are distinct keys.
  key: function<T>(name: string): Types.Key<T>

  --- Returns `body` as an HTML page or fragment (`text/html; charset=utf-8`). Accepts only [`Html.SafeHtml`]. A
  --- string is a type error, and [`Html.trust`] is the greppable way to vouch for one. The status is 200 unless
  --- `opts` sets another.
  html: function(body: Html.SafeHtml, opts?: Types.ResponseOptions): Types.Response
  --- Returns `value` encoded with [`Json.encode`] as `application/json` with `X-Content-Type-Options: nosniff`. If
  --- `value` cannot be encoded (such as a cycle or a function), it raises and the exception layer responds with 500.
  --- Because `value` is a [`Json.Value`], literals like `{ id = 1, tags = { "a" } }` are type-checked inline. For a
  --- custom record, encode the body with [`Json.encode_any`] and set the headers manually with [`Web.text`], or build
  --- a map. The status is 200 unless `opts` sets another.
  json: function(value: Json.Value, opts?: Types.ResponseOptions): Types.Response
  --- Returns `body` as `text/plain; charset=utf-8`, with `X-Content-Type-Options: nosniff`. The status is 200 unless
  --- `opts` sets another.
  text: function(body: string, opts?: Types.ResponseOptions): Types.Response
  --- Returns a redirect to the local path `location` ([`Web.local_path`]). The status is 303 See Other unless `opts`
  --- sets `opts.status` to 301, 302, 303, 307 or 308. A browser follows 303 with a GET after a POST. Any other
  --- target, including an absolute URL, raises, so a client-sent `next` (`next=//evil.com`, `next=https://evil.com`)
  --- cannot make an open redirect. Use [`Web.redirect_external`] for another origin, and pass a client-sent target
  --- through [`Web.safe_next`] first.
  redirect: function(location: string, opts?: Types.ResponseOptions): Types.Response
  --- Returns a redirect to `location`, an absolute http or https URL on any host. Use this function for a target the
  --- program chose, such as an identity provider. Never pass a target a client sent, because that is an open
  --- redirect. Any other target raises. The status is 303 unless `opts` sets another, with the same allowed values as
  --- [`Web.redirect`].
  redirect_external: function(location: string, opts?: Types.ResponseOptions): Types.Response
  --- Returns `input` if it is a local path, or the local path `default` otherwise. Use this for client-sent redirect
  --- targets, such as a login's `next` parameter.
  safe_next: function(input: string?, default: string): string
  --- Whether `target` is a path on this origin: it starts with exactly one
  --- "/" (`//host` and `/\host` are read by a browser as another origin)
  --- and holds no control byte.
  local_path: function(target: string): boolean
  --- An empty reply, 204 No Content by default. `status = 200` gives an
  --- empty 200 with `Content-Length: 0`.
  empty: function(status?: integer, opts?: Types.ResponseOptions): Types.Response
  --- What [`Web.file`] takes: see [`StaticFiles.FileOptions`].
  type FileOptions = StaticFiles.FileOptions
  --- Returns the reply for one file, with ETag, 304 and Range: see [`StaticFiles.file`].
  file: function(req: Types.Request, path: string, opts?: StaticFiles.FileOptions): Types.Response
  --- Returns a reply whose body streams from `body` as the server writes it. The response is chunked unless
  --- `opts.length` gives its size, and the server closes `body` when the response is sent or abandoned. Sets
  --- `X-Content-Type-Options: nosniff`, and uses status 200 unless `opts` sets another.
  stream: function(body: Stream.Reader, content_type: string,
      opts?: Types.ResponseOptions): Types.Response
  --- Accepts a WebSocket request and passes the socket to `serve`, wrapping [`WebSocket.accept`] for a web request. A
  --- page may connect from the request's host or an origin in `opts.origins`. Any other origin gets 403, and so does
  --- an unlisted page over http:// when the request's scheme is https. Behind a proxy that ends TLS, set
  --- `trusted_proxy`, or the app does not know the scheme. The request always sets `opts.host` and `opts.secure`,
  --- overriding any values given in `opts`.
  ---
  ---     Web.get("/ws", function(req: Web.Request): Web.Response
  ---       return Web.websocket(req, function(ws: WebSocket.Socket) ... end)
  ---     end)
  websocket: function(req: Types.Request, serve: function(WebSocket.Socket),
      opts?: WebSocket.AcceptOptions): Types.Response
  --- Returns an RFC 9457 `application/problem+json` reply:
  --- `{type:"about:blank", title:<reason>, status, detail, ...extra}`. A `status` field in `extra` is ignored. Other
  --- fields in `extra`, including `type` and `title`, replace the defaults. `detail` is sent to the client.
  problem: function(status: integer, detail?: string, extra?: {string: Json.Value}): Types.Response
  --- Ends the request with `status` by raising. The exception layer responds with the app's error page for `status`,
  --- negotiated by Accept, with `detail`, `extra` (in a problem body), and `headers` applied. Declared to return a
  --- response so `return Web.abort(404)` type-checks. `detail` is sent to the client.
  abort: function(status: integer, detail?: string, extra?: {string: Json.Value},
    headers?: {string: string}): Types.Response
  --- The first value of header `name` of `res`, matched in any case; nil
  --- when it has none.
  header: function(res: Types.Response, name: string): string?
  --- Sets header `name` to `value`, replacing the header in every case of
  --- its name. Raises for Set-Cookie, whose every line this would drop:
  --- append one with [`Web.add_header`].
  set_header: function(res: Types.Response, name: string, value: string)
  --- Returns a copy of `res` with its own headers, so middleware can add headers without changing the original. A
  --- handler may return a shared response (such as a module-level `Web.text("not found")`), where adding a
  --- `Set-Cookie` or CSP in place would affect every later request. The body is shared (a Reader is not copied). The
  --- copy holds every field of a reply, as the server refuses any field it does not know.
  copy: function(res: Types.Response): Types.Response
  --- Appends `value` to header `name` while keeping existing values, turning a single string into a list. `Vary` is
  --- merged instead of repeated: a token already listed (in any case) is not added again, and `*` absorbs all other
  --- tokens. Use this to add a `Set-Cookie` line or a `Vary` token. This changes `res` in place, so adding a header
  --- to a shared response (such as a module-level `Web.text("not found")`) affects every later request. A middleware
  --- that adds to a response it did not make copies it first with [`Web.copy`], as [`cosmic.web.session`]'s
  --- middleware does.
  add_header: function(res: Types.Response, name: string, value: string)

  --- A route for `methods` at `pattern`. Write patterns without a trailing slash, except "/". `/items/:id` matches
  --- one segment named `id`, and `/static/*path` matches the rest, possibly nothing. Each segment is all literal or
  --- all parameter. Compiling the routes raises on registration errors, naming the pattern. `methods` is one method
  --- or several, in capitals. `handler` is a plain handler or a typed one ([`Web.typed`]) whose input the route reads
  --- before it runs.
  route: function(methods: string | {string}, pattern: string, handler: Types.Handles,
      opts?: Types.RouteOptions): Types.Route
  --- A route for GET, and HEAD with the same handler: for a page or a
  --- read. See [`Web.route`] for the patterns.
  get: function(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  --- A route for POST: for what a form submits and for an action that
  --- creates.
  post: function(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  --- A route for PUT: it replaces the thing at the URL whole.
  put: function(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  --- A route for PATCH: it changes part of the thing at the URL.
  patch: function(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  --- A route for DELETE: it removes the thing at the URL.
  delete: function(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  --- Routes everything under `prefix` to the router made of `routes`, which sees the rest of the path. `prefix` is
  --- literal segments. Once it matches, the mount's router responds, including with 404. Nothing falls through to a
  --- route beside the mount, and registering one there raises. The mount's middleware wraps its whole router. A named
  --- mount prefixes its routes' names with "name:". An unnamed mount leaves them as they are.
  ---
  --- An app cannot be mounted, because its lifespan, trusted hosts and exception layer belong to the served app. To
  --- share a part between two apps, write a module that returns its routes and middleware (which each app mounts) and
  --- what each app's lifespan must start and stop for it.
  mount: function(prefix: string, routes: {Types.Route}, opts?: Types.MountOptions): Types.Route
  --- Routes every request under `prefix` to `handler`, which reads the rest of the path from `req.segments`, after
  --- the segments of `req.mount_path`. `opts` sets the mount's name, middleware and resolver. `opts.reverse` resolves
  --- `url_for` for the mount's name.
  mount_handler: function(prefix: string, handler: Types.Handler,
      opts?: Types.MountOptions): Types.Route

  --- The spec of an absent path or query slot of [`Web.input`].
  NONE: Shape.Typed<Types.None>
  --- The body slot of a typed route that reads none.
  no_body: Types.Body<Types.None>
  --- A body slot for a JSON body: the Content-Type must be `application/json`
  --- (or `application/*+json`), and a failure gets a problem body by
  --- default. `t` is the body's record and spec.
  json_body: function<B is Some>(t: Shape.Typed<B>): Types.Body<B>
  --- A body slot for a urlencoded form, bound by the rules of cosmic.web.input. `t` is the body's record and spec.
  form_body: function<B is Some>(t: Shape.Typed<B>): Types.Body<B>
  --- A body slot for a `multipart/form-data` body. `t` is the record and spec for the text fields, which are bound
  --- like a form's fields. The Content-Type must be multipart (a urlencoded body returns 415). The handler reads
  --- uploaded files from [`Input.multipart`], and they are removed when the handler returns.
  ---
  --- For a route that takes large uploads, raise `input_options.max_bytes` (16 MiB by default) and the file caps, and
  --- set `body_limit` ([`Web.RouteOptions`]) at least as high. Before the route runs, the server refuses a body
  --- larger than `body_limit` (or [`Web.serve`]'s `limits.body_bytes`, 1 MiB, if `body_limit` is unset) with 413,
  --- whatever `max_bytes` is.
  multipart_body: function<B is Some>(t: Shape.Typed<B>): Types.Body<B>
  --- The three slots of a typed route, in the order the handler receives
  --- them; [`Web.NONE`] and [`Web.no_body`] fill one the route does not read.
  input: function<P is Some, Q is Some, B is Some>(path: Shape.Typed<P>, query: Shape.Typed<Q>,
      body: Types.Body<B>): Types.Input<P,Q,B>
  --- Returns a handler that binds request input to the specs in `input` before `fn` runs, in order: path, query and
  --- body. Pass it anywhere a route takes a plain [`Web.Handler`] ([`Web.get`], [`Web.post`], [`Web.route`], ...).
  --- `fn` receives the request and the three records. Each absent slot is an empty [`Web.None`] with no fields to
  --- read:
  ---
  ---     Web.post("/items", Web.typed(Web.input(Web.NONE, Web.NONE, Web.json_body(NEW)),
  ---       function(req: Web.Request, _: Web.None, _: Web.None, b: NewItem): Web.Response
  ---         return Web.json({ id = db:insert(b.title, b.qty) }, { status = 201 })
  ---       end))
  ---
  --- Teal does not infer the handler's parameters from `input`. An unannotated parameter is `any`, and an annotated
  --- parameter is checked against its slot (`p: NewItem` for an `ItemPath` slot is a type error).
  ---
  --- The first slot that fails ends the request with every error from that source collected in an [`Input.Invalid`].
  --- If `opts.on_invalid` is set on the route, it handles that failure. Otherwise, the response is a problem body for
  --- a client that prefers JSON, or the app's error page.
  ---
  --- The route raises and names the pattern when:
  ---
  --- - a path parameter and a field of the path spec do not match one to one;
  --- - a spec cannot be carried by its source ([`Input.check_spec`]);
  --- - a body is declared for a method that takes no body, such as GET.
  ---
  --- [`Web.typed`] itself raises when the body is not json, form, multipart or none.
  typed: function<P is Some, Q is Some, B is Some>(input: Types.Input<P,Q,B>,
      fn: function(Types.Request, P, Q, B): Types.Response): Types.TypedHandler

  --- Writes one line per request after the response is made: `GET /items/42 200 3ms 1.2KB client=127.0.0.1`. The
  --- query string is omitted unless `log_query` is set. It runs where the app places it. Put it first to time and see
  --- everything, including the router's 404s.
  access_log: function(opts?: Stack.AccessLogOptions): Types.Middleware
  --- A sink that writes each line to standard error under `name`. `name`
  --- is the program's name ("web" by default).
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
  --- Middleware that responds 403 when the client presents no verified certificate, or when `accept` (if given)
  --- refuses the certificate. Put it on the app, a mount or a route.
  ---
  --- A certificate that the handshake did not verify, or that has expired on a kept-open connection, counts as none.
  --- Behind a proxy that ends TLS itself (`trusted_proxy`), no request has a client certificate, so every request is
  --- refused. [`Web.who`] gives a handler the certificate.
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
  --- Middleware that requires a login from [`Web.oidc`], [`Web.passkeys`], or the one `by` names. Put it inside the
  --- login middleware, on the app, a mount or a route.
  ---
  --- When nobody is logged in, a GET or HEAD that accepts HTML redirects to [`Web.oidc`]'s login path and returns to
  --- the requested URL after login. Any other request with nobody logged in gets 401. So does that GET or HEAD when
  --- only [`Web.passkeys`] runs or `by` is "passkey", because passkey login runs as a script on the app's own page.
  ---
  --- Where both run, a passkey stays valid as long as [`Web.passkeys`] allows, even after the provider login that
  --- registered it is past [`Web.oidc`]'s `max_age_ns`. Pass "oidc" as `by` when only the provider may decide who
  --- comes in.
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

  --- Compiles `spec` into an app. Raises for a route that cannot be registered ([`Web.router`]), naming the route.
  app: function(spec: Types.AppSpec): Types.App
  --- Runs `app` over [`Server.serve`]. It runs the app's lifespan first in a task of the server's run before
  --- listening, then serves until stopped, then runs the lifespan's cleanup.
  ---
  --- Returns true once the server stops cleanly. SIGHUP, SIGINT, SIGTERM and `server:stop()` stop the server. Returns
  --- nil and a [`Failure`] if the server does not stop cleanly, or when:
  ---
  --- - the lifespan returns nil and a Failure;
  --- - an address cannot be listened on, or the first certificate load fails for good;
  --- - the app is in development mode ([`Dev.app`]) and either a listener is beyond loopback, a socket file or a
  ---   stack's, or the app has a `trusted_proxy`;
  --- - `tailnet` is set and tailscaled cannot be reached or refuses, or its node cannot serve (it is not running, or
  ---   has no address or certificate name).
  ---
  --- Raises when more than one of `acme`, `tls` and `tailnet` is set, when an option has the wrong shape, or when
  --- called inside a [`Poll.run`] task (as [`Server.serve`] does). Anything raised by the lifespan, `on_ready` or
  --- `on_listen` is raised again once the server has closed.
  serve: function(app: Types.App, opts: Types.ServeOptions): (true) | (nil, Failure)

  --- Returns a client that calls `app` in-process. It builds a [`Server.Request`] and calls `app.handle`, so requests
  --- run through the same middleware and router as when served. The client:
  ---
  --- - keeps a cookie jar across calls;
  --- - runs the app's lifespan on the first request and its cleanup when closed;
  --- - runs each call in a [`Poll.run`] unless the caller is already in one;
  --- - fails a call whose response the server would refuse with 500.
  test_client: function(app: Types.App): Testing.Client
  --- Runs `fn` with a client of `app` in one [`Poll.run`]. Starts the lifespan before `fn` and cleans it up after. A
  --- handler that waits and a resource the lifespan opens both work for every call `fn` makes.
  with_client: function(app: Types.App, fn: function(client: Testing.Client))
  --- Serves `app` through [`Web.serve`] on 127.0.0.1 at a kernel-chosen port, calls `fn` with a client over one
  --- kept-alive connection, and stops the server when `fn` returns. If `fn` raises, the error is raised again after
  --- the server stops. Use this for what the in-process client cannot see: real framing, `Connection: close`,
  --- server-generated responses, and graceful stop. Runs its own [`Poll.run`], so you cannot call it inside a task. A
  --- test using it declares `Test.policy{ loopback = { "127.0.0.1" } }`. Passes `opts` to [`Web.serve`].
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
Web.copy = Response.copy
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
