--- The records of [`cosmic.web`], in one module so that a request, an app
--- and a route can name each other: every other module of the package
--- implements part of what these describe, and [`cosmic.web`] re-exports
--- the types under its own name.
--- @public

local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local type Failure = require("cosmic.failure")
local type Acme = require("cosmic.acme")
local type Json = require("cosmic.json")
local type Tailscale = require("cosmic.tailscale")
local type Tls = require("cosmic.tls")
local Url = require("cosmic.url")

local record Types
  --- What a handler returns: the server's own [`Server.Reply`], so
  --- nothing is converted on the way out and the server's checks apply to
  --- it unchanged.
  type Response = Server.Reply

  --- Responds to one request. A handler raises only for a fault of the
  --- program: [`Web.abort`] ends a request with a status, and the
  --- exception layer responds to a raise with a 500.
  type Handler = function(Request): Response

  --- Wraps a [`Handler`] in another: the function receives the handler it
  --- calls and returns the handler that replaces it. It is applied once,
  --- when the app is built, so state it keeps is made in the factory that
  --- returns it, not per request. It may respond without calling the inner
  --- handler, change the request, and post-process the response; it must
  --- not read the body of a response that is a Reader, which belongs to the
  --- server.
  type Middleware = function(Handler): Handler

  --- The handler a typed route calls when its input fails: see
  --- [`Web.typed`]. It is given the request and every error the
  --- route's specs found.
  type InvalidHandler = function(Request, Invalid): Response

  --- Cleans up after the server has stopped: what an app's `lifespan`
  --- returns.
  type Shutdown = function()

  --- Something that ends when the server stops: what an app's `hubs`
  --- holds ([`Sse.Hub`] is one). `close` is safe to call twice and never
  --- waits.
  interface Closable
    --- Ends what it holds.
    close: function(Closable)
  end

  --- A typed key into a request's or an app's state: see [`Web.key`]. A key
  --- is its table, so two keys of one name are two keys, and a module
  --- exports the key it owns.
  record Key<T>
    --- The name, for messages.
    name: string
  end

  --- Where the request came from.
  record Client
    --- The numeric address.
    host: string
    --- The port; nil where the address came from a header, which names
    --- none.
    port?: integer
  end

  --- What a request matched, for logs and middleware.
  record RouteInfo
    --- The route's name with its mounts' names before it ("api:item"),
    --- or "" when it has none.
    name: string
    --- The whole pattern, mount prefixes included: "/api/items/:id"; a
    --- mount that serves a handler ends in "/*".
    pattern: string
    --- The methods the route takes; empty for a mount that serves a
    --- handler, which takes every method.
    methods: {string}
    --- The server's body limit for the route: [`RouteOptions.body_limit`];
    --- nil for the server's own.
    body_limit?: integer
  end

  --- What the router does about a trailing "/": see [`Web.RouterOptions`].
  enum TrailingSlash
    "redirect"
    "strict"
  end

  --- What the router decided for a request: see [`Web.Outcome`].
  enum OutcomeKind
    "match"
    "not_found"
    "not_allowed"
    "options"
    "redirect"
    "bad_path"
    "bad_host"
  end

  --- How a request was left unrouted, or how it was routed: the router's
  --- result, read by the terminal handler of [`Web.app`] and by
  --- [`Router.match`].
  record Outcome
    --- "match", "not_found", "not_allowed" (405), "options" (the
    --- automatic OPTIONS), "redirect" (a canonical or trailing-slash 308),
    --- "bad_path" (400) or "bad_host" (400).
    kind: OutcomeKind
    --- What matched; nil unless `kind` is "match".
    route?: RouteInfo
    --- The path parameters, decoded.
    params?: {string:string}
    --- The `Allow` header's value for "not_allowed" and "options".
    allow?: string
    --- Where "redirect" leads: a path starting with one "/", its query
    --- kept.
    location?: string
    --- Why "bad_path" or "bad_host".
    detail?: string
    --- The handler to call: the route's with its stacks of middleware
    --- around it for a match, the terminal inside the middleware of the
    --- innermost mount entered for any other kind.
    handler: Handler
    --- The prefix of the innermost mount entered; "" at the top.
    mount_path: string
  end

  --- One request, as a handler and its middleware see it. It wraps the
  --- server's [`Server.Request`] and is mutable by middleware (`state`,
  --- typed keys) and by the router (`params`, `route`) and nothing else.
  interface Request
    --- The server's request, for anything not lifted below. Its `path` is
    --- as sent: authorization compares `path` or `segments`, never this.
    raw: Server.Request
    --- "GET", "POST", ... as sent. A HEAD stays "HEAD" although the route
    --- matched is the GET's.
    method: string
    --- The canonical path, still %-escaped: rebuilt from `segments`, so it
    --- holds no empty and no "." segment, and ends in "/" only where the
    --- request did and a segment precedes it. "/" for a path the router
    --- refused (400).
    path: string
    --- The decoded segments of `path`: {"items", "a b"} for /items/a%20b.
    segments: {string}
    --- The escaped query string as sent, without its "?".
    query_string: string
    --- Lowercased names; repeated headers joined with ", ", but `cookie`
    --- with "; ".
    headers: {string:string}
    --- Path parameters matched, decoded, all strings. Empty until the
    --- router has matched.
    mut params: {string:string}
    --- The full prefix of the mount serving this request; "" at the top.
    mut mount_path: string
    --- The route matched; nil for a 404, a 405 and the router's other
    --- results.
    mut route?: RouteInfo
    --- The app serving this request.
    app: App
    --- The untyped escape hatch for ad-hoc scratch values; a module
    --- shipping middleware uses a typed [`Web.key`] instead.
    state: {string:any}
    --- The peer, or nil where the connection has none (a unix socket). From
    --- a peer [`AppSpec.trusted_proxy`] names, the address `X-Forwarded-For`
    --- gives.
    client?: Client
    --- "http", or "https" when the request came over TLS or from a peer
    --- [`AppSpec.trusted_proxy`] names that said so.
    scheme: string
    --- The host asked for, as the Host header gives it (with its port),
    --- or, from a peer [`AppSpec.trusted_proxy`] names, `X-Forwarded-Host`;
    --- nil where none was sent.
    host?: string
    --- What the router decided; set before the middleware stack runs.
    mut outcome?: Outcome

    --- Whether the path ended in "/" after its last segment.
    trailing: boolean
    --- The typed values of [`Web.key`], by key.
    slots: {any:any} -- declared: key_type
    --- The stream bodies made for this request ([`Sse.EventStream`]):
    --- the app closes those the final reply does not carry when the
    --- handler returns.
    bodies: mut {Stream.Reader}
    --- What releases what the request made that a reply may still read
    --- (an upload's spooled files): closed when the handler returns, or,
    --- when the reply's body is a Reader, once the server has closed that.
    cleanups: mut {Stream.Reader}
    --- The body once read, nil until then.
    mut body_text?: string
    --- Why reading the body failed, nil until it did: the server's
    --- failure, whose `code` is 413 past its limit and kind "timeout"
    --- where the body came too slowly.
    mut body_failure?: Failure

    --- The first value of header `name`, matched in any case; nil when
    --- the request has none.
    header: function(self: Request, name: string): string?
    --- The body, read whole once and kept; also put back as
    --- `raw.body`, so a later reader of it sees the same bytes. Nil and
    --- why when the read fails (the server then responds 413, 400 or 408
    --- in place of the handler's reply), so a handler may `assert` it.
    bytes: function(self: Request): string?, string
    --- The body as text: the `bytes` when they are valid UTF-8, else
    --- nil and why.
    text: function(self: Request): string?, string
    --- The query string decoded by [`Url.decode_query`], once and kept;
    --- nil and why for a malformed escape, which is a 400. A query is not
    --- read leniently.
    query: function(self: Request): Url.Query?, string
    --- The offer the request's Accept header likes best, ties going to
    --- the offer earlier in `offers`; the first offer where the request
    --- sent no Accept; nil when it accepts none.
    accepts: function(self: Request, offers: {string}): string?
    --- The URL of the route named `name`: see [`App.url_for`].
    url_for: function(self: Request, name: string, params?: {string: string | integer},
        query?: {string:string}): string?, string
    --- The value `req:set` stored under `key`, or nil.
    get: function<T>(self: Request, key: Key<T>): T?
    --- Stores `value` under `key` for the rest of the request.
    set: function<T>(self: Request, key: Key<T>, value: T)
    --- "scheme://host[:port]" for building an absolute URL, only where the
    --- app has `trusted_hosts` (the Host header is the client's: a link made
    --- from it is open to host-header injection). It is made from the host
    --- and port the header was validated to hold, lowercase. Nil and why
    --- otherwise.
    base_url: function(self: Request): string?, string
  end

  --- Where an app writes its lines, and what [`Web.stderr_sink`] makes.
  record Sink
    --- Writes `text` as one line; the sink adds the newline.
    line: function(self: Sink, text: string)
  end

  --- One route or mount: plain data that [`Web.router`] and [`Web.app`]
  --- build their tables from.
  record Route
    --- The methods taken, uppercase; empty for a mount.
    methods: {string}
    --- The pattern; a mount's prefix.
    pattern: string
    --- The leaf's handler; nil for a mount.
    handler?: Handler
    --- The name [`App.url_for`] finds it by; "" for none.
    name: string
    --- Its own middleware, outermost first.
    middleware: {Middleware}
    --- A mount's routes; nil for a leaf and for a mount of a handler.
    routes?: {Route}
    --- A mount of a handler: everything under the prefix is sent to it.
    fallback?: Handler
    --- A mount's reverse resolver: see [`Web.MountOptions.reverse`].
    reverse?: function(prefix: string, params: {string:string}): string?, string
    --- The server's body limit for the leaf: [`RouteOptions.body_limit`].
    body_limit?: integer
    --- What a typed route binds, erased of its types; nil for a plain
    --- route and for a mount.
    mut input?: RouteInput
  end

  --- What [`Web.route`] and the method constructors take beside the handler.
  record RouteOptions
    --- The name [`App.url_for`] finds the route by, unique in its router.
    name?: string
    --- The route's own middleware, outermost first; inside the mount's and
    --- the app's.
    middleware?: {Middleware}
    --- For a typed route ([`Web.typed`]): responds to input that fails
    --- the route's specs in place of the default problem or error page.
    on_invalid?: InvalidHandler
    --- For a typed route: the body limit, the names left out of a
    --- re-render and the rest of [`Input.Options`].
    input_options?: InputOptions
    --- The most bytes of a request body the server reads for this route,
    --- in place of [`Web.serve`]'s `limits.body_bytes` (1 MiB): so an
    --- upload route takes more than the rest, or a form route less. The
    --- server refuses a larger body with 413 before the handler runs. It
    --- bounds what the server reads; a reader's own `max_bytes` still
    --- bounds what the handler takes. An integer from 0. A request to a
    --- host outside `trusted_hosts`, or in the clear under `acme`, keeps
    --- the server's limit; one that middleware turns away may still have
    --- this much read and dropped, so raise it only on routes that take
    --- large bodies. A mount of a handler ([`Web.mount_handler`]) keeps
    --- the server's limit.
    body_limit?: integer
  end

  --- What [`Web.mount`] and [`Web.mount_handler`] take.
  record MountOptions
    --- The mount's name: its routes are named "name:inner", and a
    --- handler mount resolves `url_for(name, ...)` through `reverse`.
    --- Without one the routes keep their own names.
    name?: string
    --- The mount's middleware, outermost first, around its whole router,
    --- so a 404 or 405 raised inside passes through it.
    middleware?: {Middleware}
    --- Resolves `url_for(<mount name>, params)` for a handler mount: the
    --- full URL, given the mount's full prefix (outer mounts included)
    --- and the params as strings. Nil and why for params it cannot
    --- resolve.
    reverse?: function(prefix: string, params: {string:string}): string?, string
  end

  --- What [`Web.router`] takes.
  record RouterOptions
    --- "redirect" (default): a request that differs from a route's
    --- spelling only by a trailing "/" gets a 308 to the spelling;
    --- "strict": it is a 404.
    trailing_slash?: TrailingSlash
  end

  --- The type of an absent slot of [`Web.input`]: a path, query or body
  --- the route does not read. A handler is given an empty one for it.
  record None
  end

  --- One refused field of an input, as [`Input.Invalid`] lists it and as a
  --- problem body's `errors` repeats it.
  record FieldError
    --- Where the value came from: "path", "query", "form" or "body". (Not
    --- `in`, OpenAPI's word: it is a Lua keyword.)
    source: string
    --- The field: "email", "address.city", "tags.0", or "" for the whole
    --- body.
    field: string
    --- For a JSON body only: the JSON Pointer of the failing value
    --- ("/address/city", "" for the whole body); nil for the other sources.
    pointer?: string
    --- Plain text for a person ("must be a whole number"); it holds no
    --- more of the submitted value than a JSON type error names.
    message: string
    --- A stable code for a program: "required", "integer", "number",
    --- "boolean", "one_of", "type", "unknown", "repeated" and "invalid" (a
    --- handler's own, [`Input.fail`]) for a value that fails its spec, and
    --- "json", "utf8", "too_large", "content_type" and "malformed" for
    --- input that cannot be read.
    code: string
  end

  --- Input that was refused: data, not a response. [`Web.typed`]
  --- turns it into a problem body or an error page, or gives it to the
  --- route's `on_invalid`.
  record Invalid
    --- 400 for input that cannot be decoded, 408 for a body that came too
    --- slowly, 413 over the limit, 415 for a wrong Content-Type and 422 for
    --- a value that decodes but fails its spec.
    status: integer
    --- One line: the first error, and how many more there are.
    message: string
    --- Every error of the source that failed, in the spec's field order.
    errors: {FieldError}
    --- The values submitted, for re-rendering a form; the names in
    --- [`Input.Options.secret`] are left out. Nil for a JSON body.
    submitted?: Url.Query
  end

  --- What a reader or binder of cosmic.web.input returns: the value, or
  --- why there is none: `invalid` is set exactly when `value` is nil.
  record Parsed<T>
    --- What was read or bound; nil when `invalid` is set.
    value?: T
    --- Why not; nil when the input was read.
    invalid?: Invalid
  end

  --- What the readers and binders of cosmic.web.input take; every
  --- field is optional.
  record InputOptions
    --- The largest body read, in bytes (64 KiB; 16 MiB for
    --- [`Input.multipart`]). The server's own `limits.body_bytes` (1 MiB)
    --- comes first where it is lower: a larger upload needs [`Web.serve`]
    --- given a higher `limits.body_bytes`, for every route
    --- (see [`Input.multipart`]).
    max_bytes?: integer
    --- Field names left out of [`Invalid.submitted`]: passwords, tokens.
    secret?: {string}
    --- The `source` of the errors a binder writes: "form" by default, or
    --- "query" or "path". [`Input.bind_strings`] reads it.
    source?: string
    --- "error" refuses a scalar field sent twice (`code = "repeated"`);
    --- by default the last value wins.
    repeated?: string
    --- For a multipart body (the rest of these too): the largest file part,
    --- in bytes (8 MiB). A file part over it is a 413.
    max_file_bytes?: integer
    --- The largest text part, in bytes as sent (1 MiB).
    max_field_bytes?: integer
    --- Most file parts (10).
    max_files?: integer
    --- Most parts of either kind (100).
    max_parts?: integer
    --- The directory file parts are spooled to, under random names. It must
    --- exist. Without one, a private directory made under the system's temp
    --- directory is removed with its files when the request ends.
    dir?: string
  end

  --- A route's body slot: see [`Web.json_body`], [`Web.form_body`] and
  --- [`Web.multipart_body`].
  record Body<B>
    --- "json", "form", "multipart" or "none".
    kind: string
    --- The body's spec.
    typed: Shape.Typed<B>
  end

  --- A route's three slots, which [`Web.typed`] binds before the
  --- handler runs: see [`Web.input`].
  record Input<P,Q,B>
    --- The path parameters' spec.
    path: Shape.Typed<P>
    --- The query's spec.
    query: Shape.Typed<Q>
    --- The body's.
    body: Body<B>
  end

  --- A handler that reads its request's path, query and body into checked records before it runs: [`Web.typed`]
  --- makes one, and a route takes it where it takes a [`Handler`].
  record TypedHandler
    --- The plain handler for a route taking `methods` at `pattern`, and what it reads; raises, naming the
    --- pattern, where the input does not suit them.
    bind: function(methods: {string}, pattern: string, opts?: RouteOptions): Bound
  end

  --- A [`TypedHandler`] bound to its route.
  record Bound
    --- Reads the input, then runs the typed handler.
    handler: Handler
    --- What it reads.
    input: RouteInput
  end

  --- What handles a route: a plain handler, or one that reads typed input first.
  type Handles = Handler | TypedHandler

  --- What a typed route binds, without the types.
  record RouteInput
    --- The path spec; nil for none.
    path?: Shape.Node
    --- The query spec; nil for none.
    query?: Shape.Node
    --- "json", "form", "multipart" or "none".
    body_kind: string
    --- The body spec; nil for none.
    body?: Shape.Node
    --- The body limit the route enforces.
    max_bytes: integer
  end

  --- One segment of a pattern: a literal, `:name`, or `*name`.
  record Segment
    --- "literal", "param" or "rest".
    kind: string
    --- The literal's text, or the parameter's name.
    text: string
  end

  --- One route at a node of the trie, for one method.
  record Terminal
    --- The route's description.
    info: RouteInfo
    --- The names of its parameters, in the order they appear.
    names: {string}
    --- Whether its pattern ends in "/".
    slash: boolean
    --- The handler with every middleware folded around it.
    handler: Handler
  end

  --- The routes that end at one node, by method.
  record Methods
    --- The terminal of each method.
    by_method: mut {string: Terminal}
  end

  --- What a mount makes of the segments after its prefix.
  record Mount
    --- The mount's full prefix: "/api".
    prefix: string
    --- Its description, for a mount that serves a handler.
    mut info?: RouteInfo
    --- A mount of a handler: the handler with its middleware folded in.
    mut handler?: Handler
    --- A mount of routes: their router.
    mut router?: Router
  end

  --- One node of the trie of segments.
  record Node
    --- The children matching one literal segment.
    literal: mut {string: Node}
    --- The child matching any one segment, parameter names aside.
    mut param?: Node
    --- The routes whose pattern ends here.
    mut exact?: Methods
    --- The routes whose pattern ends here in `*name`.
    mut wild?: Methods
    --- A mount at this prefix; it has no other content.
    mut mount?: Mount
  end

  --- How [`url_for`] finds a name.
  record ReverseEntry
    --- The segments of the whole pattern; nil for a mount.
    segments?: {Segment}
    --- Whether the pattern ends in "/".
    slash?: boolean
    --- A mount's prefix.
    prefix?: string
    --- Whether the name is a mount's.
    mount?: boolean
    --- A mount's resolver.
    resolve?: function(prefix: string, params: {string:string}): string?, string
  end

  --- Routes compiled for matching: see [`Web.router`].
  interface Router
    --- What an app would do with a request of `method` for `path`, as the
    --- client sent it, without running a handler. "match" has the route and
    --- params; "not_allowed" and "options" have `allow`; "redirect" the
    --- `location`; "bad_path" the `detail`.
    match: function(self: Router, method: string, path: string): Outcome
    --- The URL of the route named `name`, filled with `params`, with
    --- `query` appended in name order; nil and why for an unknown name, a
    --- missing or extra parameter, or a mount without a reverse. A `:param`
    --- is escaped as [`Html.url_part`] does, a `*rest` split on "/" and
    --- each piece escaped.
    reverse: function(self: Router, name: string, params?: {string: string | integer},
        query?: {string:string}): string?, string

    --- The root of the trie.
    root: Node
    --- The trailing-slash policy.
    policy: TrailingSlash
    --- The names of the whole tree, mounts' included.
    names: {string: ReverseEntry}
    --- Every method any route of the tree takes.
    verbs: {string:boolean}
    --- The handler for a request this router cannot route: the terminal
    --- inside the middleware of the mount that holds the router.
    miss: Handler
    --- The prefix of the mount that holds the router; "" at the top.
    mount_path: string
  end

  --- What [`Web.app`] takes. A field not named here raises, naming it.
  record AppSpec
    --- The routes; order does not matter.
    routes?: {Route}
    --- The app's middleware, outermost first.
    middleware?: {Middleware}
    --- Called once before the listeners open, in a task of the server's
    --- event loop, so it may wait on [`cosmic.poll`] (an HTTP fetch, a
    --- child); returns the function that cleans up after the server
    --- stops, or nil for none. Nil and why stops [`Web.serve`] before it
    --- listens. A task it spawns (a sweep on a timer) must end once the
    --- app stops, by `app:on_stop` or `app:stopping()`: the server's
    --- run, and so [`Web.serve`], waits for it, and the cleanup runs
    --- only after.
    lifespan?: function(app: App): Shutdown?, string
    --- Responds to a fault with a page holding its message and stack
    --- (false by default, never taken from the environment): it
    --- exposes source paths and values.
    debug?: boolean
    --- "redirect" (default) or "strict": see [`Web.RouterOptions`].
    trailing_slash?: TrailingSlash
    --- Hosts the app responds to, each a name (or an IPv6 literal in
    --- brackets) without a port: an entry with a port, or that is no host,
    --- raises when the app is made. `"loopback"` is reserved: never a
    --- host's own name, it is every name of this
    --- machine by [`Url.loopback`]'s rule: 127/8, `[::1]`, mapped
    --- loopback addresses, `localhost` and names under `.localhost`. A
    --- request for another host, at any port, or whose Host header is
    --- not `host[:port]` whole, is a 400.
    mut trusted_hosts?: {string}
    --- The peers that are the app's proxy, whose `X-Forwarded-Proto`,
    --- `X-Forwarded-Host` and `X-Forwarded-For` give the request's
    --- scheme, host and client (none by default). Each entry is an
    --- address (`"10.0.0.2"`, `"::1"`), a prefix (`"10.0.0.0/8"`,
    --- `"fd00::/8"`), `"loopback"` (127/8 and ::1), or `"unix"`, a
    --- connection to a unix-socket listener; [`Web.app`] raises for any
    --- other, `true` among them. A request from another peer keeps its
    --- own scheme, host and address, whatever it sends. Only the last
    --- entry of `X-Forwarded-Proto` and `X-Forwarded-Host` is read, the
    --- one the proxy next to the app added. The client is the right-most
    --- entry of `X-Forwarded-For` that is none of these peers, since the
    --- entries before it are the client's to write; it is the peer where
    --- every entry is a proxy's or one before it is no bare address. An
    --- IPv4 address mapped into IPv6 (`::ffff:10.0.0.2`) is matched as
    --- IPv4, so an IPv6 prefix, `::/0` among them, never holds it.
    trusted_proxy?: {string}
    --- The handler for a status in place of the default error page, by status.
    error_pages?: {integer: Handler}
    --- Makes the page of an error that has no entry in `error_pages`: the
    --- request, the status and the detail.
    error_view?: function(Request, integer, string): Response
    --- Where the app's lines go; [`Web.stderr_sink`] by default.
    sink?: Sink
    --- Serve htmx and its SSE extension under `/_web/` (true by default),
    --- ahead of the routes: a catch-all route cannot shadow them, and no
    --- route may be at or under `/_web/`. A path there that is none of
    --- these files is a 404. With false the app handles `/_web/` paths as
    --- any other, and a page that loads [`Htmx.head`] serves the files itself.
    builtin?: boolean
    --- Closed when the server begins to stop, in order, after the
    --- functions of `app:on_stop`: a hub's streams end at once, not at
    --- the grace. None by default.
    hubs?: {Closable}
    --- The most event streams ([`Sse.EventStream`]) and WebSockets
    --- ([`Web.websocket`]) open at once, counted together: one more gets
    --- a 503. Half of the server's connection limit by default, so
    --- ordinary requests keep the other half; the server holds WebSockets
    --- to its own `limits.upgrades` besides.
    max_streams?: integer
    --- The most of these one client may hold open at once, so that
    --- one cannot take every slot of `max_streams`: a quarter of
    --- `max_streams` by default (at least 1); 0 refuses every counted
    --- client. A client is its address (`req.client`, which honors
    --- `trusted_proxy`), an IPv6 one by its /64. A request with no client
    --- address (a socket file a `trusted_proxy` does not name) or from
    --- the loopback is held only to `max_streams`: behind a proxy on this
    --- machine that `trusted_proxy` does not name, every visitor is the
    --- loopback.
    max_streams_per_client?: integer
    --- Set by [`Dev.app`] for an app in development mode: [`Web.serve`]
    --- refuses (nil and why) a listener beyond the loopback, a socket
    --- file (so Tailscale Serve too) and a `trusted_proxy`, since such an app shows a fault's stack and reloads
    --- pages, and logs one line saying so. The guard is in [`Web.serve`]:
    --- an app served through [`Server.serve`] directly skips it. Only
    --- [`Dev.app`] reads `COSMIC_WEB_DEV`; a [`Web.app`] ignores it. False
    --- by default.
    dev?: boolean
  end

  --- A built app: [`Web.app`] derives the router and the handler.
  interface App
    --- The app's configuration, as given.
    spec: AppSpec
    --- Resource of the lifespan, by [`Web.key`]: `app.state[KEY] = db`.
    state: {any:any} -- declared: key_type
    --- The compiled routes.
    router: Router
    --- Responds to one request of the server: the server's entry point
    --- alone ([`Web.serve`] and the test clients call it), taking the
    --- whole [`Server.Request`] and the full path; middleware and handlers
    --- are not called with it.
    mut handle: function(raw: Server.Request): Response
    --- [`Router.reverse`] on the app's routes.
    url_for: function(self: App, name: string, params?: {string: string | integer},
        query?: {string:string}): string?, string
    --- True once the server has begun to stop; false again when
    --- [`Web.serve`] starts. A long-lived response polls it.
    stopping: function(self: App): boolean
    --- Registers `fn`, run in registration order when the server begins to
    --- stop (before the caller's [`on_stop`]). An error in it goes to the
    --- sink and the rest still run.
    on_stop: function(self: App, fn: function())

    --- Whether the server has begun to stop.
    mut stopped: boolean
    --- The functions [`on_stop`] registered.
    stoppers: mut {function()}
    --- The open event streams: how to end each, by a key of its own. For
    --- [`Sse.EventStream`] alone.
    streams: {any: function()} -- declared: key_type
    --- How many event streams, which `streams` holds, and WebSockets are
    --- open.
    mut stream_count: integer
    --- The most [`stream_count`] may reach: the app's `max_streams`, else
    --- half the connections [`Web.serve`] is given.
    mut stream_limit: integer
    --- The open event streams and WebSockets of each client, by its key: see
    --- [`AppSpec.max_streams_per_client`].
    client_streams: mut {string: integer}
    --- The most a client's count in `client_streams` may reach.
    mut client_stream_limit: integer
    --- The unix socket [`Web.serve`] listens at for the daemon's Serve,
    --- from when it files the configuration (the daemon may pass a
    --- request on before it responds) while it serves
    --- `tailnet = { via = "serve" }`: [`Web.tailnet`]
    --- trusts the identity headers of a request that came to it, and of
    --- no other socket but the one its `socket` names.
    mut serve_socket?: string
    --- The capabilities the daemon's Serve passes on to `serve_socket`,
    --- which [`Web.tailnet`] reads from its header there, and no others.
    mut serve_caps?: {string}
    --- The listener (by the table itself) each connection names that
    --- came through [`ServeOptions.listening`] (a stack's, such as a
    --- [`cosmic.tailnet`] node's): [`Web.tailnet`] with no `node` names no
    --- one who came in at one, as the machine's daemon knows nothing of a
    --- stack's addresses. Weak keys.
    stack_listeners: mut {Net.Address: boolean}
    --- The peers of [`AppSpec.trusted_proxy`], as [`Web.app`] read them;
    --- nil where it names none.
    proxies?: Proxies
  end

  --- An address prefix of [`Proxies`].
  record ProxyPrefix
    --- The prefix's address, its bits past `bits` zero: 4 bytes for
    --- IPv4, 16 for IPv6.
    bytes: string
    --- How many leading bits of `bytes` an address must share.
    bits: integer
  end

  --- The peers [`AppSpec.trusted_proxy`] names.
  record Proxies
    --- Whether a connection to a unix-socket listener is the proxy's.
    unix: boolean
    --- The address prefixes; an address is a prefix of all its bits.
    prefixes: {ProxyPrefix}
  end

  --- What [`Web.serve`] takes.
  --- How [`ServeOptions.tailnet`] serves the app to the tailnet; every
  --- field is optional.
  --- How [`TailnetServe`] reaches the tailnet.
  enum TailnetVia
    --- The server listens at each of the node's tailnet addresses (but
    --- one the host has no interface for, or IPv6 where the kernel has
    --- it off) and presents the node's certificate itself (the default).
    "listen"
    --- The machine's tailscaled serves HTTPS on the node's name and
    --- passes each request to the server at a unix socket of a private
    --- directory, saying who sent it ([`cosmic.tailscale.Client.serve`]):
    --- pair it with [`Web.tailnet`], which reads who at that socket.
    "serve"
    --- As "serve", and open to the internet as well (Funnel). A request
    --- from the internet has no identity: see [`Web.tailnet_funnel`].
    "funnel"
  end

  record TailnetServe
    --- The daemon to ask: [`Tailscale.connect`]'s by default.
    client?: Tailscale.Client
    --- How the app reaches the tailnet: "listen" by default.
    via?: TailnetVia
    --- The port (443). With "listen", the port at each tailnet address,
    --- 0 for one the kernel chooses for each; otherwise the port of the
    --- node's name, which Funnel takes at 443, 8443 or 10000 only.
    port?: integer
    --- With "serve" or "funnel", the capabilities the daemon passes on
    --- for [`Web.require_cap`], by name.
    caps?: {string}
    --- The name to serve, one of [`cosmic.tailscale.node.Status.cert_domains`]:
    --- the node's first by default.
    domain?: string
  end

  record ServeOptions
    --- Where to listen, as [`Server.ServeSpec.listeners`]; nil, or more
    --- besides, with `tailnet`.
    listeners?: {Net.Address}
    --- Listeners already open, as [`Server.ServeSpec.listening`]: a
    --- [`cosmic.netstack`] stack's, to serve the app over a tunnel.
    listening?: {Net.Acceptor}
    --- How each of `listeners` and `clear` is listened at, as
    --- [`Server.ServeSpec.listen`]: a socket file only its owner may
    --- reach, which takes the name of a stale one a server of its own
    --- left, is `{ mode = 0x180, stale = "replace" }`.
    listen?: Net.ListenOptions
    --- Serves HTTPS, as [`Server.ServeSpec.tls`].
    tls?: Tls.Certs
    --- Serves the app to the tailnet over HTTPS: at each of the node's
    --- tailnet addresses, port 443, with the certificate the machine's
    --- tailscaled gets for its `ts.net` name and renews
    --- ([`cosmic.tailscale.Client.certs`]); `true` for the defaults, or a
    --- [`TailnetServe`]. The node's addresses and name are read once,
    --- as the server starts: a daemon that cannot be asked, or a tailnet
    --- without HTTPS, fails [`Web.serve`], saying why. With `tls` too it
    --- raises. Pair it with [`Web.tailnet`] to know who each request
    --- comes from.
    tailnet?: boolean | TailnetServe
    --- Serves HTTPS with a certificate from an ACME CA, kept current
    --- ([`Acme.auto`]): its certificate is the server's `tls`, and each
    --- request in the clear is the CA's http-01 check, responded to, or is
    --- redirected to HTTPS (308). With no `listeners` the app listens at
    --- port 443 of every IPv4 address, and with no `clear` at port 80.
    --- With `tls` or `tailnet` too it raises.
    acme?: Acme.Auto
    --- Where to serve plain HTTP beside `listeners`, as
    --- [`Server.ServeSpec.clear`]; it needs `tls`, `tailnet` or `acme`.
    clear?: {Net.Address}
    --- As [`Server.ServeSpec.limits`].
    limits?: Server.ServeSpec.Limits
    --- As [`Server.ServeSpec.timeout_ns`].
    timeout_ns?: integer
    --- As [`Server.ServeSpec.idle_ns`].
    idle_ns?: integer
    --- As [`Server.ServeSpec.head_ns`].
    head_ns?: integer
    --- As [`Server.ServeSpec.body_ns`].
    body_ns?: integer
    --- Compresses replies for the request's `Accept-Encoding`, as
    --- [`Server.ServeSpec.compress`]: `true` for the defaults, or a
    --- [`Server.Compression`]. Read what it says first: of secrets beside
    --- reflected input (BREACH), and of a slow [`Web.stream`] of a text
    --- type, which the compressor holds back until it has a block.
    compress?: boolean | Server.Compression
    --- How long requests in flight have to finish once the server stops
    --- (10 seconds): the server's own default waits for every request,
    --- and an event stream never ends.
    grace_ns?: integer
    --- As [`Server.ServeSpec.on_ready`].
    on_ready?: function({Net.Address}, Net.Server)
    --- As [`Server.ServeSpec.on_listen`]: before `acme` first issues.
    on_listen?: function({Net.Address}, Net.Server)
    --- Called when the server begins to stop, after `app:stopping()` is
    --- true and the functions of `app:on_stop` have run.
    on_stop?: function(Net.Server)
  end

  --- What a constructor takes beside its body.
  record ResponseOptions
    --- Replaces the constructor's status.
    status?: integer
    --- Added to the constructor's headers, replacing one of the same name
    --- in any case; a list writes one line per element.
    headers?: {string: string | {string}}
    --- Close the connection after the reply.
    close?: boolean
    --- The size of a [`Web.stream`] body, when it is known.
    length?: integer
  end

  --- What a test client's request takes.
  record TestOptions
    --- Request headers.
    headers?: {string:string}
    --- Appended to the path's query, in name order; a list repeats the
    --- name.
    query?: {string: string | {string}}
    --- An urlencoded form body.
    form?: {string: string | {string}}
    --- A JSON body, with its Content-Type.
    json?: Json.Value
    --- A body as it is, with `content_type`.
    body?: string | Stream.Reader
    --- The Content-Type of `body`.
    content_type?: string
    --- Follow 301, 302, 303, 307 and 308 (false): the first three turn a
    --- POST into a GET.
    follow_redirects?: boolean
    --- Cookies for this request alone, beside the client's jar.
    cookies?: {string:string}
    --- Leave a Reader body unread in `stream` (false: it is read whole
    --- into `body`).
    stream?: boolean
    --- Where the request comes from: a numeric TCP address, as the server
    --- names a connection's far end (127.0.0.1, port 50000, by default).
    peer?: Net.Address
    --- The listener the request came to, as [`Server.Request.listener`]
    --- names it; none by default.
    listener?: Net.Address
    --- The user who connected, as [`Server.Request.peer_user`] names
    --- them; this process's own by default where `peer` is a unix
    --- address, and nil elsewhere.
    peer_user?: integer
  end

  --- A reply as a test client saw it.
  interface TestResponse
    --- The status.
    status: integer
    --- By lowercased name; repeated headers joined with ", ".
    headers: {string:string}
    --- Every line of a header by lowercased name, in order: Set-Cookie
    --- is read here.
    lines: {string:{string}}
    --- The body; "" for a stream, a HEAD and a status with none.
    body: string
    --- The unread Reader, only where the request asked for `stream`.
    mut stream?: Stream.Reader
    --- Whether the status is from 200 to 299.
    ok: boolean
    --- The Location header of a redirect; nil for any other reply.
    mut redirect_location?: string

    --- Every line of header `name`, in order; `{}` when it has none.
    header_list: function(self: TestResponse, name: string): {string}
    --- The body as text.
    text: function(self: TestResponse): string
    --- The body decoded as JSON; nil and a Failure when it is none.
    json: function(self: TestResponse): (Json.Value) | (nil, Failure)
  end
end

return Types
