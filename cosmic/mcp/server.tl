--- A Model Context Protocol server ([`cosmic.mcp`], revision 2026-07-28):
--- the tools, resources and prompts a program offers, reached over
--- stdio ([`McpServer.Instance.serve_stdio`]) or Streamable HTTP ([`McpServer.Instance.handler`],
--- under [`cosmic.http.server`]).
---
---     local Mcp = require("cosmic.mcp")
---     local McpServer = require("cosmic.mcp.server")
---     local Shape = require("cosmic.shape")
---
---     local record Add
---       a: integer
---       b: integer
---     end
---     local server = McpServer.new{
---       info = { name = "adder", version = "1.0.0" },
---       tools = {
---         McpServer.tool(Shape.record_of("Add"), {
---           name = "add",
---           description = "Adds two integers.",
---           call = function(args: Add, _: McpServer.Call): (Mcp.ToolResult) | (nil, Failure)
---             return Mcp.result({ tostring(args.a + args.b) })
---           end,
---         }),
---       },
---     }
---     assert(server:serve_stdio())
---
--- [`McpServer.tool`] builds a tool from a record, using the record as both the argument type and the schema. Write a
--- [`McpServer.ToolSpec`] with its own schema when arguments are known only at run time.
---
--- The protocol is stateless, so each request gets its own response. Every request must include its protocol version
--- and client capabilities in `_meta`. The server refuses requests that omit them or name a version other than
--- [`Mcp.VERSION`]. `server/discover` responds with the server's description. The server refuses `initialize` from
--- earlier revisions and reports the version it supports.
---
--- [`McpServer.new`] compiles each tool's `inputSchema` ([`cosmic.jsonschema`]) and raises if it cannot check a
--- schema. The server validates arguments against `inputSchema` before calling the tool's handler. Invalid arguments
--- get a result with `isError` explaining where they fail, and the handler is not called. An argument sent as `null`
--- is [`Json.null`] for both the schema and the handler, not absent: `{"x": null}` is not `{}`. When a handler runs
--- and returns a failure, the client receives a result with `isError` for the model to read. When a handler raises,
--- the client receives an internal error, and the error text goes to [`McpServer.Spec.on_error`] instead of the
--- client. A tool with an `outputSchema` must return `structuredContent` matching that schema ([`Mcp.structured`]) in
--- every non-error result. If it does not, the client receives an internal error so it never reads a structure the
--- tool did not promise.
---
--- Security: over HTTP, every request must pass `authorize` or `oauth`, and the handler's spec must state one of
--- them. [`McpServer.bearer`] checks a token, and [`McpServer.anyone`] lets every caller in. `oauth` makes the
--- endpoint an OAuth 2.1 resource server whose access tokens [`McpServer.jwt`] checks, verifying a tool's `scopes` on
--- each call. Before anything else, the server refuses any request whose `Origin` is not in `origins` with 403, so a
--- web page cannot reach a local server through DNS rebinding. Bind a local server to 127.0.0.1, not every address.
--- Over stdio, the client that started the process is the only caller. Start any server you did not write under a
--- [`cosmic.sandbox`] policy (`cosmic docs cosmic.mcp.client`). A tool's handler runs inside the server with all of
--- the server's access. A tool made by [`McpServer.command`] runs a program under its own policy instead, so each
--- call reaches only what that policy grants, whatever the client asks.
--- @public

local Child = require("cosmic.child")
local Cipher = require("cosmic.cipher")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Errors = require("cosmic.errors")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Ip = require("cosmic.net.ip")
local Jose = require("cosmic.jose")
local Json = require("cosmic.json")
local JsonSchema = require("cosmic.jsonschema")
local Mcp = require("cosmic.mcp")
local McpJson = require("cosmic.mcp.json")
local Net = require("cosmic.net")
local Origin = require("cosmic.web.origin")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Sandbox = require("cosmic.sandbox")
local Shape = require("cosmic.shape")
local Sse = require("cosmic.http.sse")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Url = require("cosmic.url")
local wire = require("cosmic.mcp.wire")
local type HttpServer = require("cosmic.http.server")

local record McpServer
  --- What a handler knows of the request it handles.
  record Call
    --- How the client names itself, nil where it does not. Nothing
    --- verifies it: show it, log it, never decide by it.
    client?: Mcp.Implementation
    --- The capabilities the client declares for this request.
    capabilities: {string: Json.Value}
    --- The HTTP request this call arrived on, or nil over stdio. Its headers show what `authorize` let in.
    http?: HttpServer.Request
    --- Who the request's access token represents and what it grants when the endpoint is a resource server
    --- ([`HttpSpec.oauth`]), or nil otherwise.
    grant?: Grant
    --- Reports request progress to the client when the request includes a `progressToken` in `_meta` over a transport
    --- that carries notices before the response: [`McpServer.Instance.serve_stdio`], or an HTTP request that accepts
    --- `text/event-stream`. Elsewhere this does nothing. `progress` must increase with each call. Calls that do not
    --- increase `progress`, pass a non-finite value, or run after the response is sent or the request is cancelled
    --- send nothing. A `message` past 4 KiB is omitted. Over HTTP, a new notice replaces an unread previous notice.
    progress: function(progress: number, total?: number, message?: string)
    --- Returns whether the client has cancelled the request (with `notifications/cancelled` over stdio, or by closing
    --- the response stream over HTTP). Cancellation also cancels the handler's task, so waits inside it (such as on a
    --- child or socket) fail with [`Poll.CANCELLED`]. Anything the handler returns afterward is not sent.
    cancelled: function(): boolean
    --- Returns the user's reply to `elicitation`, keyed by `key` (1 to 64 bytes, one for each thing the handler
    --- asks). A tool call, prompt get, or resource read can ask the client for input before returning. If the request
    --- carries the reply (as on a client retry), this returns it, with an accepted form's content validated against
    --- `requestedSchema`. Otherwise it returns nil and a Failure that the handler returns unchanged
    --- (`return nil, why`). The server then responds that it needs input with each elicitation the handler asked for,
    --- and the client retries with the replies.
    ---
    --- If the client does not support that mode, this returns a distinct Failure. The handler can work around it or
    --- return it unchanged, in which case the server refuses the request with MissingRequiredClientCapability
    --- (-32021) and names the mode.
    ---
    --- Because the protocol is stateless, the handler runs from the start on each retry; pass anything it must carry
    --- over to `keep`. The reply comes from the client, which may send one unasked. An `accept` of a `url` means only
    --- that the user says they are done there, so verify completion at the far end (such as the sign-in or payment).
    --- Raises if a form is not flat or a URL is not http or https.
    elicit: function(key: string, elicitation: Mcp.Elicitation): (Mcp.Elicited) | (nil, Failure)
    --- The state the handler passed to `keep` in the previous round, or nil in the first round. The server verifies
    --- that it sealed the state for this method, name, arguments, and caller ([`HttpSpec.principal`]) within
    --- [`Spec.state_ttl_ns`]. The client sees none of it. A client may send it back more than once within that time,
    --- so a handler whose step must happen once must record that itself.
    state?: string
    --- Passes `state` (at most 64 KiB) to the next round, sealed (encrypted and authenticated) under the server's
    --- key.
    keep: function(state: string)
  end

  --- A tool, and what calls it.
  record ToolSpec
    --- The tool, as `tools/list` lists it.
    tool: Mcp.Tool
    --- Runs the tool on `arguments` after validating them against the tool's `inputSchema`. A returned failure is
    --- sent as a result with `isError` for the model to read.
    call: function(arguments: {string: Json.Value}, call: Call): (Mcp.ToolResult) | (nil, Failure)
    --- The scopes an access token must grant to call the tool when the endpoint is a resource server
    --- ([`HttpSpec.oauth`]). A call without them gets 403 listing all required scopes so the client can ask for more.
    --- Not checked over stdio or over HTTP without `oauth`.
    scopes?: {string}
  end

  --- A tool whose arguments have record type `A` and whose handler returns `R`. [`McpServer.tool`] and
  --- [`McpServer.structured_tool`] turn this into a [`ToolSpec`].
  record TypedTool<A is Some, R is Some>
    --- 1 to 128 characters from `A-Z a-z 0-9 _ - .`, unique on its server.
    name: string
    --- Its name for people.
    title?: string
    --- What it does, for the model to read.
    description?: string
    --- What the tool says about its behavior, as on [`Mcp.Tool`].
    annotations?: Mcp.ToolAnnotations
    --- Pictures that stand for it.
    icons?: {Mcp.Icon}
    --- JSON Schema keywords per argument that a type cannot express, as accepted by [`JsonSchema.of`]:
    --- `{ text = { minLength = 1 } }`.
    limits?: {string: Json.Value}
    --- As [`ToolSpec`]'s.
    scopes?: {string}
    --- Runs the tool on `arguments` after validating them against its schema. A returned failure is sent as in
    --- [`ToolSpec`].
    call: function(arguments: A, call: Call): (R) | (nil, Failure)
  end

  --- A tool backed by a sandboxed program. [`McpServer.command`] turns this into a [`ToolSpec`].
  record CommandSpec
    --- The tool, as `tools/list` lists it.
    tool: Mcp.Tool
    --- The program and its arguments. It reads the call's arguments, a JSON object, on stdin.
    argv: {string}
    --- The sandbox policy for the program ([`Child.Options.policy`]). The program cannot reach anything the policy
    --- does not grant, including the server's own files, sockets, and environment. Required: pass `{}` for a tool
    --- that needs nothing (this program starts with no grant of its own), or
    --- `{ grants = { { profile = "system" } } }` for a host program.
    policy: Sandbox.Policy
    --- Maximum runtime for one call (default 60 seconds). A call that exceeds it is ended and gets an error response.
    timeout_ns?: integer
    --- Maximum bytes of output kept per call (default 1 MiB). A call with more gets an error response.
    output_limit?: integer
    --- Absolute working directory for the program, whether or not `policy` grants it. Defaults to this process's
    --- working directory when nil.
    cwd?: string
    --- Maximum calls that may run at once (default 4). Extra calls get an error response.
    concurrency?: integer
  end

  --- A resource, and what reads it.
  record ResourceSpec
    --- The resource, as `resources/list` lists it.
    resource: Mcp.Resource
    --- Reads it, for the caller of `call`.
    read: function(call: Call): ({Mcp.ResourceContents}) | (nil, Failure)
  end

  --- A prompt, and what fills it in.
  record PromptSpec
    --- The prompt, as `prompts/list` lists it.
    prompt: Mcp.Prompt
    --- Fills in the prompt from `arguments`, which includes every argument the prompt requires.
    get: function(arguments: {string: string}, call: Call): (Mcp.PromptResult) | (nil, Failure)
  end

  --- Who may share a list response from the server: "private" for the caller alone, or "public" for intermediate
  --- caches too.
  enum CacheScope
    "public"
    "private"
  end

  --- A feature a server may offer before it has any.
  enum Feature
    "tools"
    "resources"
    "prompts"
  end

  --- What [`McpServer.new`] serves.
  record Spec
    --- How the server names itself, in `server/discover` and in each
    --- result's `_meta`.
    info: Mcp.Implementation
    --- Words for the model on how to use the server.
    instructions?: string
    --- The tools it offers, listed in this order.
    tools?: {ToolSpec}
    --- The resources it lists, in this order.
    resources?: {ResourceSpec}
    --- Families of resources, listed for the client; `read` reads them.
    templates?: {Mcp.ResourceTemplate}
    --- Reads a resource `resources` does not hold, by its URI. Returns false if the resource does not belong to the
    --- server.
    read?: function(uri: string, call: Call): ({Mcp.ResourceContents} | false) | (nil, Failure)
    --- The prompts it offers, in this order.
    prompts?: {PromptSpec}
    --- Features the server offers while empty, so an [`McpServer.Instance.update`] that adds items later is announced
    --- to a subscription. Until then, each list is empty.
    offers?: {Feature}
    --- Values for one argument of a prompt or one variable of a resource template, as typed so far
    --- (`completion/complete`). The server first checks that the prompt or template belongs to it and names the
    --- argument. It responds with at most [`Mcp.MAX_COMPLETIONS`] values and indicates whether more exist.
    --- `asked.context` holds what the client sent, unchecked. A completion may not ask the person for input:
    --- `call.elicit` fails.
    complete?: function(asked: Mcp.Completing, call: Call): (Mcp.Completion) | (nil, Failure)
    --- The most items of a list in one page (100).
    page_size?: integer
    --- How long a client may keep a list or a read before asking
    --- again, in nanoseconds, sent as whole milliseconds (0: ask each time).
    ttl_ns?: integer
    --- Who may keep a list or `server/discover` ("private"); a read is
    --- always "private", as what a resource holds may be one caller's.
    cache_scope?: CacheScope
    --- Called with what a handler raised and its stack. When nil, the server writes it to stderr.
    on_error?: function(trouble: string)
    --- The key that seals what handlers `keep` between the rounds of a request that needs input:
    --- [`Cipher.key_length`] bytes nobody can guess. Servers that share a client's requests (behind a load balancer)
    --- share one key. When nil, the server generates a random key, so the client's retry must reach this process.
    state_key?: string
    --- How long sealed state stays good, in nanoseconds, at least a
    --- millisecond (10 minutes).
    state_ttl_ns?: integer
  end

  --- What [`McpServer.Instance.handler`] serves over HTTP.
  record HttpSpec
    --- Whether the request may go on: a request it returns false for gets 401.
    --- [`McpServer.bearer`] checks a token; [`McpServer.anyone`] lets each in.
    --- One of `authorize` and `oauth` is given, not both.
    authorize?: function(HttpServer.Request): boolean
    --- Makes the endpoint an OAuth 2.1 resource server. Each request needs an access token that `verify` accepts. A
    --- request without one gets 401 with a `WWW-Authenticate` header pointing to the protected resource metadata,
    --- which lists the authorization servers. That metadata is served at `/.well-known/oauth-protected-resource` and
    --- the endpoint's path.
    oauth?: OAuth
    --- The origins a browser's request may come from. Each entry is an http or https `scheme://host[:port]`; any
    --- other form raises when the handler is created. A request whose `Origin` does not match one (compared using
    --- [`Origin.normalize`]) is refused with 403. Set to nil or an empty list to allow no origins. A request with no
    --- `Origin` (which a browser always sends where it matters) passes through to `authorize`.
    origins?: {string}
    --- The endpoint's path ("/mcp"); any other is 404.
    path?: string
    --- Identifies the caller of an authorized request. State that a handler `keep`s is bound to this identity, so
    --- another caller cannot send it back. When nil, state binds to the [`Grant`]'s issuer and subject under `oauth`,
    --- or to the request's `Authorization` header under `authorize`. Provide this function if the server identifies
    --- callers another way (such as a cookie, a client certificate, or a shared token).
    principal?: function(HttpServer.Request): string
  end

  --- Who a request's access token stands for, and what it grants: what
  --- [`OAuth.verify`] returns.
  record Grant
    --- The authorization server that issued the token (`iss`).
    issuer: string
    --- Who the token is about (`sub`), as named by `issuer`. Together with `issuer`, this is what handler state is
    --- bound to unless [`HttpSpec.principal`] overrides it.
    subject: string
    --- The scopes it grants.
    scopes: {string}
    --- When the token expires, in seconds since the epoch (`exp`). Any event stream it opened ends at that time. When
    --- nil, the stream runs until it ends on its own.
    expires?: integer
  end

  --- What makes an endpoint a resource server ([`HttpSpec.oauth`]).
  record OAuth
    --- This endpoint's canonical URI, which tokens must name as their audience (for example,
    --- `https://mcp.example.com/mcp`, using the endpoint's path). http is accepted only for a loopback host.
    resource: string
    --- The issuers of the authorization servers whose tokens it takes,
    --- at least one.
    authorization_servers: {string}
    --- The scopes a client asks for to use the server at all
    --- (`scopes_supported`), named in a 401's challenge. Each is a
    --- scope token of RFC 6749: printable ASCII, no space, `"` or `\`.
    scopes?: {string}
    --- Returns the grant for `token`, or nil and a failure explaining why it is refused. It must refuse tokens that
    --- are not signed by a listed authorization server, are expired, or have an audience other than `resource` (the
    --- endpoint's [`resource`]). [`McpServer.jwt`] builds a verifier for JWT access tokens.
    verify: function(token: string, resource: string): (Grant) | (nil, Failure)
    --- Checks whether `granted` covers the scope `needed`, for scopes where a broader scope includes narrower ones.
    --- When nil, only `needed` itself matches.
    covers?: function(granted: {string}, needed: string): boolean
  end

  --- What [`McpServer.jwt`] checks a JWT access token against.
  record JwtSpec
    --- The `iss` a token must hold: an authorization server's issuer.
    issuer: string
    --- The authorization server's signing keys ([`Jose.keys`] of its JWKS).
    keys: {Jose.Jwk}
    --- How far the issuer's clock may be from this one, in seconds (60).
    leeway_seconds?: integer
    --- The `typ` header a token must have ("at+jwt", as RFC 9068 says), so an ID token signed by the issuer is not
    --- accepted as an access token.
    typ?: string
  end

  --- What [`McpServer.Instance.answer`] makes of one message: the text to
  --- send back, nil for a notification, and the HTTP status it goes with.
  record Answer
    --- The response's text, nil for a notification.
    body?: string
    --- The HTTP status it goes with: 200, 202, or what the refusal is.
    status: integer
  end

  --- A server [`McpServer.new`] made.
  interface Instance
    --- Returns the response to `text`, one JSON-RPC message, as either transport sends it. The result holds the
    --- response text (nil for a notification) and its HTTP status. `http` is the HTTP request the message arrived on.
    answer: function(Instance, text: string, http?: HttpServer.Request): Answer
    --- Serves the protocol over stdio, reading one message per line from `input` (default stdin) and writing one
    --- response per line to `output` (default stdout). Returns true once `input` ends and all in-flight requests
    --- finish. Each request runs in its own task, up to 32 at once. Responses may arrive out of order, progress
    --- notices go out as handlers send them, and `notifications/cancelled` cancels the named request. If called
    --- outside a [`Poll.run`], it starts its own. A line longer than [`Mcp.MAX_MESSAGE_BYTES`], or a read or write
    --- error, stops the server and returns nil and a failure. Write nothing else to stdout while serving; send logs
    --- to stderr.
    serve_stdio: function(Instance, input?: Stream.Reader, output?: Stream.Writer): (true) | (nil, Failure)
    --- Returns a handler for [`cosmic.http.server`] that speaks Streamable HTTP at `spec.path`: one POST per message,
    --- with each response as `application/json`. Raises if `spec` gives neither or both of `authorize` and `oauth`.
    ---
    --- With `spec.oauth`, a non-GET request to the protected-resource metadata path is refused with 405 first. Then,
    --- in order, a request is refused with:
    ---
    --- - 403 for an `Origin` not in `spec.origins`.
    --- - 404 for another path.
    --- - 405 for a method other than POST.
    --- - 401 when `spec.authorize` returns false, or (with `spec.oauth`) when no access token accepted by `verify` is
    ---   present.
    --- - 415 for a body that is not `application/json`.
    --- - 406 for an `Accept` header that accepts no JSON (a weight of 0 accepts none).
    --- - 400 when the body cannot be read.
    --- - 413 for a body larger than [`Mcp.MAX_MESSAGE_BYTES`].
    --- - 400 for a body that is not a JSON-RPC message.
    --- - 400 for headers that disagree with the body (`MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name`, and each
    ---   `Mcp-Param-` a tool's schema names), or for params that cannot be read to compare them.
    ---
    --- With `spec.oauth`, a `tools/call` whose token lacks a scope the tool needs gets 403 `insufficient_scope`,
    --- listing every scope to ask for. A notification gets 202.
    ---
    --- A request with a `progressToken`, or a `subscriptions/listen`, from a client whose `Accept` includes
    --- `text/event-stream` gets an event stream: each progress notice as an event, followed by the response. Closing
    --- the stream cancels the request. The server detects this at the next event it writes, sending a comment every 5
    --- seconds when idle.
    ---
    ---     local Net = require("cosmic.net")
    ---     local Http = require("cosmic.http.server")
    ---     local token = assert(os.getenv("MCP_TOKEN"))
    ---     assert(Http.serve{
    ---       listeners = { Net.tcp("127.0.0.1", 8080) },
    ---       handle = server:handler{ authorize = McpServer.bearer(token) },
    ---     })
    handler: function(Instance, spec: HttpSpec): function(HttpServer.Request): HttpServer.Reply
    --- Runs the server as a program's main using `argv` starting at `from` (default 1), and returns the exit status:
    --- 0 when stdin ends or the server stops, 1 when serving fails, and 2 for an invalid command line (with the
    --- reason on stderr). With no options, it serves stdio ([`McpServer.Instance.serve_stdio`]).
    ---
    --- Options:
    ---
    --- - `--http host:port`: serves Streamable HTTP instead ([`McpServer.Instance.handler`]). `host` must be numeric,
    ---   and port 0 picks any free port. Prints the endpoint's URL to stderr once listening. Requires one of
    ---   `--token-env` and `--anyone`.
    --- - `--token-env NAME`: requires each HTTP request to carry the bearer token in environment variable `NAME` (at
    ---   least 16 bytes).
    --- - `--anyone`: lets every HTTP request in instead of requiring a token; allowed only on a loopback host.
    --- - `--origin O`: allows browser requests from origin `O`. May be repeated.
    --- - `--path P`: sets the endpoint path ("/mcp").
    --- - `--help`: prints the options.
    ---
    ---     return function(argv: {string}): integer
    ---       return server:main(argv)
    ---     end
    ---
    --- Run as `cosmic server.tl` for stdio, or
    --- `MCP_TOKEN=... cosmic server.tl --http 127.0.0.1:8080 --token-env MCP_TOKEN` for HTTP.
    main: function(Instance, argv: {string}, from?: integer): integer
    --- Replaces each list of tools, resources, templates, or prompts given in `changes` as a whole. Each list is
    --- checked as in [`McpServer.new`]; an invalid list raises and leaves everything unchanged. Subscriptions
    --- watching a changed list are notified (`notifications/tools/list_changed` and the others). In-flight requests
    --- continue with the lists they started with.
    update: function(Instance, changes: Changes)
    --- Notifies each subscription for the resource `uri` that the resource changed
    --- (`notifications/resources/updated`), so the subscriber can read it again.
    resource_updated: function(Instance, uri: string)
    --- Ends every open subscription with a graceful end so each client knows not to listen again at once. Use this
    --- when the server is about to stop.
    end_subscriptions: function(Instance)
  end

  --- What [`McpServer.Instance.update`] replaces. Each given list replaces the whole list.
  record Changes
    --- The tools in place of [`Spec.tools`].
    tools?: {ToolSpec}
    --- The resources in place of [`Spec.resources`].
    resources?: {ResourceSpec}
    --- The families of resources in place of [`Spec.templates`].
    templates?: {Mcp.ResourceTemplate}
    --- The prompts in place of [`Spec.prompts`].
    prompts?: {PromptSpec}
  end
end

--- The options [`McpServer.Instance.main`] reads.
local MAIN_OPTIONS <const>: {string: Flags.Option} = {
  ["--http"] = { value = "host:port", about = "serve Streamable HTTP there, not stdio; the host numeric, port 0 for any" },
  ["--token-env"] = { value = "name", about = "http: the variable that holds the bearer token each request carries, " ..
      "at least 16 bytes" },
  ["--anyone"] = { about = "http: let every request in, with no token; only on a loopback host" },
  ["--origin"] = { value = "origin", about = "http: an origin a browser's request may come from; may be repeated" },
  ["--path"] = { value = "path", about = "http: the endpoint's path (default /mcp)" },
}

--- One server: its spec, read once, and its lists in order.
--- What a subscription asked to be told, as far as the server agreed.
local record Filter
  tools: boolean
  prompts: boolean
  resources: boolean
  --- Resource URIs whose updates this subscription receives.
  uris: mut {string: boolean}
end

--- An open `subscriptions/listen` subscription.
local record Listener
  filter: Filter
  --- The request's id as a JSON value. Each notice carries it.
  id: Json.Value
  send: function(text: string)
  wake: Poll.Notifier
  --- True when the server ended the subscription, so the client receives a graceful end.
  mut ended: boolean
end

--- Open subscriptions that receive the server's changes.
local record Hub
  listeners: mut {Listener}
end

--- A tool and the values built from its schemas. A request checks and runs one entry even if an update replaces the
--- tool meanwhile.
local record Tool
  spec: McpServer.ToolSpec
  --- The headers that mirror its arguments.
  mirrors: {Mcp.Mirror}
  --- Its `inputSchema`, compiled.
  input: JsonSchema.Schema
  --- Its `outputSchema`, compiled, where it has one.
  output?: JsonSchema.Schema
end

local record State
  mut spec: McpServer.Spec
  mut tools: {McpServer.ToolSpec}
  mut by_tool: {string: Tool}
  mut resources: {McpServer.ResourceSpec}
  mut by_uri: {string: McpServer.ResourceSpec}
  mut templates: {Mcp.ResourceTemplate}
  mut prompts: {McpServer.PromptSpec}
  mut by_prompt: {string: McpServer.PromptSpec}
  --- The features [`McpServer.Spec.offers`] lists.
  offered: {string: boolean}
  page_size: integer
  ttl_ms: integer
  cache_scope: McpServer.CacheScope
  hub: Hub
  --- The key that seals handler state and how long that state remains valid.
  state_key: string
  state_ttl_ns: integer
end

local TOOL_NAME <const> = "^[%w_%-.]+$"

local META_VERSION <const> = "io.modelcontextprotocol/protocolVersion"
local META_CAPABILITIES <const> = "io.modelcontextprotocol/clientCapabilities"
local META_CLIENT <const> = "io.modelcontextprotocol/clientInfo"
local META_SERVER <const> = "io.modelcontextprotocol/serverInfo"

--- Raises an error for an invalid spec at the caller of [`McpServer.new`].
local function refuse(why: string): never
  error("mcp: " .. why, 4)
end

--- The state of a server of `spec`. A tool named twice or outside `A-Z a-z 0-9
--- _ - .`, one whose schema names an `x-mcp-header` the transport
--- refuses, a resource's URI or a prompt's name given twice, raises.
--- Whether `scope` is a scope token of RFC 6749: one or more of %x21 / %x23-5B / %x5D-7E.
local function is_scope(scope: string): boolean
  if #scope < 1 then return false end
  for i = 1, #scope do
    local b = assert(scope:byte(i))
    if b < 0x21 or b > 0x7E or b == 0x22 or b == 0x5C then return false end
  end
  return true
end

local function state_of(spec: McpServer.Spec): State
  local by_tool: mut {string: Tool} = {}
  for _, t in ipairs(spec.tools or {}) do
    local name = t.tool.name
    if #name < 1 or #name > 128 or name:find(TOOL_NAME) == nil then
      refuse("tool name " .. Json.quote(name) .. " must be 1 to 128 characters from A-Z, a-z, 0-9, _, - or .")
    end
    if by_tool[name] ~= nil then refuse("tool " .. name .. " is named twice") end
    for _, scope in ipairs(t.scopes or {}) do
      if not is_scope(scope) then
        refuse("tool " .. name .. ": scope " .. Json.quote(scope) .. " is not a scope token")
      end
    end
    if t.tool.inputSchema["type"] ~= "object" then
      refuse("tool " .. name .. ": inputSchema must have \"type\": \"object\"")
    end
    local found, why = Mcp.mirrors(t.tool.inputSchema)
    if found == nil then refuse("tool " .. name .. ": " .. tostring(why)) end
    local input, iwhy = JsonSchema.compile(t.tool.inputSchema)
    if input == nil then refuse("tool " .. name .. ": inputSchema: " .. tostring(iwhy)) end
    local output: JsonSchema.Schema? = nil
    local out = t.tool.outputSchema
    if out ~= nil then
      if out["type"] ~= "object" then
        refuse("tool " .. name .. ": outputSchema must have \"type\": \"object\"")
      end
      local compiled, owhy = JsonSchema.compile(out)
      if compiled == nil then refuse("tool " .. name .. ": outputSchema: " .. tostring(owhy)) end
      output = compiled
    end
    by_tool[name] = { spec = t, mirrors = found, input = input, output = output }
  end
  local by_uri: mut {string: McpServer.ResourceSpec} = {}
  for _, r in ipairs(spec.resources or {}) do
    if by_uri[r.resource.uri] ~= nil then
      refuse("resource " .. r.resource.uri .. " is named twice")
    end
    by_uri[r.resource.uri] = r
  end
  local by_prompt: mut {string: McpServer.PromptSpec} = {}
  for _, p in ipairs(spec.prompts or {}) do
    if by_prompt[p.prompt.name] ~= nil then
      refuse("prompt " .. p.prompt.name .. " is named twice")
    end
    by_prompt[p.prompt.name] = p
  end
  local offered: mut {string: boolean} = {}
  for _, feature in ipairs(spec.offers or {}) do
    offered[feature] = true
  end
  local page_size = spec.page_size or 100
  if page_size < 1 then refuse("page_size must be at least 1") end
  local ttl_ns = spec.ttl_ns or 0
  if ttl_ns < 0 then refuse("ttl_ns must not be negative") end
  local state_key = spec.state_key
  if state_key == nil then
    local made, why = Rand.entropy(Cipher.key_length)
    if made == nil then refuse("making a state key: " .. tostring(why)) end
    state_key = made
  end
  if #state_key ~= Cipher.key_length then
    refuse("state_key must be " .. String.counted(Cipher.key_length, "byte"))
  end
  local state_ttl_ns = spec.state_ttl_ns or Clock.minutes(10)
  if state_ttl_ns < Clock.ms(1) then refuse("state_ttl_ns must be at least a millisecond") end
  return {
    spec = spec, tools = spec.tools or {}, by_tool = by_tool,
    resources = spec.resources or {}, by_uri = by_uri, templates = spec.templates or {}, offered = offered,
    prompts = spec.prompts or {}, by_prompt = by_prompt, page_size = page_size, ttl_ms = ttl_ns // Clock.ms(1),
    cache_scope = spec.cache_scope or "private", hub = { listeners = {} },
    state_key = state_key, state_ttl_ns = state_ttl_ns,
  }
end

-- What a request's params hold, as the protocol names them.

--- The params every request has: its `_meta`.
local record Params
  _meta: any
end

--- The protocol's own keys of a request's `_meta`, read apart: their
--- names are not identifiers.
local record CallParams
  name: string
  arguments: any
end

local record ReadParams
  uri: string
end

local record PromptParams
  name: string
  arguments?: {string: string}
end

local record PageParams
  cursor?: string
end

local PARAMS <const>: Shape.Typed<Params> = Shape.record_of("Params")
local CALL_PARAMS <const>: Shape.Typed<CallParams> = Shape.record_of("CallParams")
local READ_PARAMS <const>: Shape.Typed<ReadParams> = Shape.record_of("ReadParams")
local PROMPT_PARAMS <const>: Shape.Typed<PromptParams> = Shape.record_of("PromptParams")
local PAGE_PARAMS <const>: Shape.Typed<PageParams> = Shape.record_of("PageParams")

--- A request refusal: the JSON-RPC error code, message, and optional protocol data.
local record Refusal
  code: integer
  message: string
  data?: Json.Value
end

local function refusal(code: integer, message: string, data?: Json.Value): Refusal
  return { code = code, message = message, data = data }
end

--- Returns the tool name, prompt name, or resource URI that `params` names for `method`. Reads `params` with the same
--- shape the method uses, so name checks match what runs. Returns false if `method` names nothing, or nil and a
--- refusal if `params` are invalid.
local function named_of(method: string, params: any): (string | false) | (nil, Refusal)
  local name: string? = nil
  local why: Failure? = nil
  if method == "tools/call" then
    local p, bad = CALL_PARAMS:into(params)
    if p ~= nil then name = p.name else why = bad end
  elseif method == "prompts/get" then
    local p, bad = PROMPT_PARAMS:into(params)
    if p ~= nil then name = p.name else why = bad end
  elseif method == "resources/read" then
    local p, bad = READ_PARAMS:into(params)
    if p ~= nil then name = p.uri else why = bad end
  else
    return false
  end
  if name == nil then return nil, refusal(Mcp.INVALID_PARAMS, method .. ": " .. tostring(why)) end
  return name
end

--- Returns the `tools/call` arguments from `params`, an empty table if none are present, or nil and a refusal.
local function arguments_of(params: any): ({string: Json.Value}) | (nil, Refusal)
  local p, why = CALL_PARAMS:into(params)
  if p == nil then return nil, refusal(Mcp.INVALID_PARAMS, "tools/call: " .. tostring(why)) end
  if p.arguments == nil then return {} end
  local a, awhy = Json.to_object(p.arguments)
  if a == nil or Json.is_array(p.arguments) then
    return nil, refusal(Mcp.INVALID_PARAMS, "tools/call: arguments must be an object" .. (if a == nil then ": " .. tostring(awhy) else "" end))
  end
  return a
end

--- Returns the HTTP status for JSON-RPC error `code`.
local function status_of(code: integer): integer
  if code == Mcp.METHOD_NOT_FOUND then return 404 end
  if code == Mcp.INTERNAL_ERROR then return 500 end
  return 400
end

--- What a request's `_meta` says: the version it speaks and the
--- capabilities it declares, read apart from the params.
local record Meta
  version: string
  capabilities: {string: Json.Value}
  client?: Mcp.Implementation
  --- The `progressToken`, a string or an integer, where the request has one.
  progress_token?: Json.Value
end

--- Returns the `_meta` from `params`, or nil and a refusal if a required key is missing (-32602) or the protocol
--- version is unsupported (-32022).
local function meta_of(params: any): (Meta) | (nil, Refusal)
  local p, _ = PARAMS:into(params)
  local meta: {string: Json.Value}? = nil
  if p ~= nil and p._meta ~= nil then
    local m, _ = Json.to_object(p._meta)
    meta = m
  end
  if meta == nil then
    return nil, refusal(Mcp.INVALID_PARAMS, "the request has no _meta: every request names " .. META_VERSION .. " and " .. META_CAPABILITIES)
  end
  local version = meta[META_VERSION]
  if not version is string then
    return nil, refusal(Mcp.INVALID_PARAMS, "_meta has no " .. META_VERSION)
  end
  if version ~= Mcp.VERSION then
    return nil, refusal(Mcp.UNSUPPORTED_VERSION, "Unsupported protocol version " .. Json.quote(version) .. "; this server speaks " .. Mcp.VERSION,
      { supported = McpJson.strings({ Mcp.VERSION }), requested = version })
  end
  local raw_capabilities = meta[META_CAPABILITIES]
  local capabilities: {string: Json.Value}? = nil
  if raw_capabilities ~= nil and not Json.is_array(raw_capabilities) then
    local c, _ = Json.to_object(raw_capabilities)
    capabilities = c
  end
  if capabilities == nil then
    return nil, refusal(Mcp.INVALID_PARAMS, "_meta has no " .. META_CAPABILITIES .. " object")
  end
  local client: Mcp.Implementation? = nil
  local raw_client = meta[META_CLIENT]
  if raw_client ~= nil then
    client = wire.implementation_of(raw_client)
  end
  local token = meta["progressToken"]
  local progress_token: Json.Value? = nil
  if token is string or math.type(token) == "integer" then progress_token = token end
  return { version = version, capabilities = capabilities, client = client, progress_token = progress_token }
end

--- Returns `fields` as a complete result with `resultType` and the server info in `_meta`.
local function result(self: State, fields: {string: Json.Value}): Json.Value
  local out: mut {string: Json.Value} = {}
  for k, v in pairs(fields) do
    out[k] = v
  end
  out["resultType"] = "complete"
  out["_meta"] = { [META_SERVER] = McpJson.implementation(self.spec.info) }
  return out
end

--- Returns `fields` as a result a client may cache for `ttl_ms`.
local function cacheable(self: State, fields: {string: Json.Value}, scope?: McpServer.CacheScope): Json.Value
  local out: mut {string: Json.Value} = {}
  for k, v in pairs(fields) do
    out[k] = v
  end
  out["ttlMs"] = self.ttl_ms
  out["cacheScope"] = scope or self.cache_scope
  return result(self, out)
end

--- Returns the page of `count` items starting at the cursor in `params`: the first and last item indexes, and the
--- next page's cursor (nil on the last page). Returns nil and a refusal if the cursor is invalid.
local record Window
  first: integer
  last: integer
  next?: string
end

local function window(self: State, params: any, count: integer): (Window) | (nil, Refusal)
  local p, why = PAGE_PARAMS:into(params)
  if p == nil then return nil, refusal(Mcp.INVALID_PARAMS, "the cursor: " .. tostring(why)) end
  local first = 1
  local cursor = p.cursor
  if cursor ~= nil then
    local n = if cursor:find("^%d+$") ~= nil and #cursor <= 12 then math.tointeger(tonumber(cursor)) else nil end
    if n == nil or n < 1 or n > count + 1 then
      return nil, refusal(Mcp.INVALID_PARAMS, "no such cursor: " .. Json.quote(cursor))
    end
    first = n
  end
  local last = math.min(count, first + self.page_size - 1)
  return { first = first, last = last, next = if last < count then tostring(last + 1) else nil end }
end

--- Returns whether the server offers tools, either because it has some or because its spec declares them.
local function has_tools(self: State): boolean
  return #self.tools > 0 or self.offered["tools"] == true
end

local function has_prompts(self: State): boolean
  return #self.prompts > 0 or self.offered["prompts"] == true
end

local function has_resources(self: State): boolean
  return #self.resources > 0 or #self.templates > 0 or self.spec.read ~= nil or self.offered["resources"] == true
end

--- The capabilities `server/discover` responds with.
local function capabilities(self: State): Json.Value
  local c: mut {string: Json.Value} = {}
  if has_tools(self) then c["tools"] = { listChanged = true } end
  if has_resources(self) then
    c["resources"] = { listChanged = true, subscribe = true }
  end
  if has_prompts(self) then c["prompts"] = { listChanged = true } end
  if self.spec.complete ~= nil then
    local none: {string: Json.Value} = {}
    c["completions"] = none
  end
  return c
end

--- Calls `f` and catches any error it raises. Returns true on success, or false and the error message with its stack
--- trace.
local function traced(f: function()): (true) | (false, string)
  local ok, trouble = xpcall(f, function(err: any): string
    return Errors.trace(tostring(err), 2)
  end)
  if ok then return true end
  return false, if trouble is string then trouble else "error" end
end

--- Reports what a handler raised.
local function report(self: State, what: string, trouble: string)
  local on_error = self.spec.on_error
  if on_error ~= nil then
    on_error(what .. ": " .. trouble)
  else
    local _, _ = Fs.stderr:write("mcp: " .. what .. ": " .. trouble .. "\n")
  end
end

local raised <const> = refusal(Mcp.INTERNAL_ERROR, "the server failed to answer")

-- Multi round-trip requests: a handler that needs input.

--- The most a handler may keep for the next round, and the most it may ask for in one.
local MAX_KEPT <const> = 64 * 1024
local MAX_ASKED <const> = 16

--- State for a request that may need input: the client's replies, what the handler asks for, and what it keeps.
local record Inputs
  --- The client's replies, by key, as the retry carries them.
  given: {string: Json.Value}
  --- The elicitations asked this round, by key, as they are sent.
  asked: mut {string: Json.Value}
  mut count: integer
  mut kept?: string
  --- The failure `elicit` returns when a reply is not yet present. If the handler returns it, the server asks the
  --- client for input.
  needed: Failure
  --- Maps each failure `elicit` returned for an undeclared elicitation mode to that mode. If the handler returns one,
  --- the server refuses the request with -32021.
  missing: mut {Failure: Mcp.ElicitMode}
  --- What the sealed state is bound to: the method, what it names, and who asks.
  context: string
end

--- The params a retry adds.
local record RetryParams
  inputResponses?: any
  requestState?: any
  arguments?: any
end

local RETRY_PARAMS <const>: Shape.Typed<RetryParams> = Shape.record_of("RetryParams")

--- Seals `state` for `context` with its expiry time, returning text the client can carry.
local function seal(self: State, context: string, state: string): string
  local nonce, why = Rand.entropy(Cipher.nonce_length)
  if nonce == nil then error("mcp: sealing state: " .. tostring(why)) end
  local plain = string.pack(">i8", Clock.now_ns() + self.state_ttl_ns) .. state
  return Codec.base64url(nonce .. Cipher.seal("chacha20-poly1305", self.state_key, nonce, plain, context))
end

--- Unseals `text` for `context`. Returns the state, or nil and a reason if it was not sealed by this server for this
--- request or has expired.
local function unseal(self: State, context: string, text: string): (string) | (nil, string)
  local bytes, _ = Codec.unbase64url(text)
  if bytes == nil or #bytes < Cipher.nonce_length then return nil, "it is not this server's" end
  local nonce, sealed = bytes:sub(1, Cipher.nonce_length), bytes:sub(Cipher.nonce_length + 1)
  local plain, _ = Cipher.open("chacha20-poly1305", self.state_key, nonce, sealed, context)
  if plain == nil or #plain < 8 then
    return nil, "it is not this server's, or not for this request"
  end
  local expiry = string.unpack(">i8", plain)
  if Clock.now_ns() > expiry then return nil, "it is past its time: ask again from the start" end
  return plain:sub(9)
end

--- Returns whether the client declares support for elicitation in `mode`. A client that lists neither mode supports
--- forms.
local function elicits(declared: {string: Json.Value}, mode: Mcp.ElicitMode): boolean
  local raw = declared["elicitation"]
  if raw == nil then return false end
  local e = Json.object_of(raw)
  if e == nil then return false end
  if mode == "url" then return e["url"] ~= nil end
  return e["form"] ~= nil or e["url"] == nil
end

--- The types a form's field may be.
local FIELD_TYPES <const>: {string: boolean} = { string = true, number = true, integer = true, boolean = true }

--- Returns why `schema` is not a flat form a client can show, or "" if it is valid. A valid form is an object whose
--- properties are each a string, number, integer, boolean, or enum, with no nesting.
local function flat_form(schema: {string: Json.Value}): string
  if schema["type"] ~= "object" then return "its type must be \"object\"" end
  local properties = Json.object_of(schema["properties"])
  if properties == nil then return "it has no properties object" end
  for name, raw in pairs(properties) do
    local field = Json.object_of(raw)
    local kind = if field ~= nil then field["type"] else nil end
    local listed = if field ~= nil then Json.array_of(field["enum"]) else nil end
    if not (kind is string and FIELD_TYPES[kind] == true) and listed == nil then
      return "the field " .. Json.quote(name) .. " is not a string, a number, an integer, a boolean or an enum"
    end
  end
  return ""
end

--- Returns the client's reply to `elicitation`, or nil and a failure if none is available yet, as
--- [`McpServer.Call.elicit`] describes.
local function elicit(inputs: Inputs, declared: {string: Json.Value}, key: string,
                      elicitation: Mcp.Elicitation): (Mcp.Elicited) | (nil, Failure)
  if #key < 1 or #key > 64 then error("mcp: elicit: key must be 1 to 64 bytes", 3) end
  -- Check the elicitation before sending it so an invalid form is never filled in.
  local compiled: JsonSchema.Schema? = nil
  if elicitation.mode == "form" then
    local schema = elicitation.requestedSchema
    if schema == nil then error("mcp: elicit: a form needs a requestedSchema", 3) end
    local flat = flat_form(schema)
    if flat ~= "" then error("mcp: elicit: requestedSchema: " .. flat, 3) end
    local made, cwhy = JsonSchema.compile(schema)
    if made == nil then error("mcp: elicit: requestedSchema: " .. tostring(cwhy), 3) end
    compiled = made
  else
    local url = elicitation.url or ""
    if url:find("^https?://[^%s]+$") == nil then
      error("mcp: elicit: a url must be http or https", 3)
    end
  end
  if not elicits(declared, elicitation.mode) then
    local missing = Failure.new("mcp: the client cannot be asked for input in a " .. elicitation.mode)
    inputs.missing[missing] = elicitation.mode
    return nil, missing
  end
  local raw = inputs.given[key]
  if raw ~= nil then
    local answer, _ = wire.elicited_of(raw)
    local fits = answer ~= nil
    local content = if answer ~= nil then answer.content else nil end
    if answer ~= nil and answer.action == "accept" and compiled ~= nil then
      local held, _ = compiled:check(content or {})
      fits = held == true
    end
    -- Ask again if the reply does not match the schema, as the protocol requires.
    if answer ~= nil and fits then return answer end
  end
  if inputs.asked[key] == nil then
    if inputs.count >= MAX_ASKED then
      return nil, Failure.new("mcp: a handler may ask for at most " .. String.counted(MAX_ASKED, "input") .. " at once")
    end
    inputs.count = inputs.count + 1
    local request = wire.elicitation(elicitation)
    inputs.asked[key] = { method = request.method, params = request.params }
  end
  return nil, inputs.needed
end

--- The result that asks the client for what `inputs` gathered.
local function input_required(self: State, inputs: Inputs): Json.Value
  local out: mut {string: Json.Value} = { resultType = "input_required",
    _meta = { [META_SERVER] = McpJson.implementation(self.spec.info) } }
  if inputs.count > 0 then out["inputRequests"] = inputs.asked end
  local kept = inputs.kept
  if kept ~= nil then out["requestState"] = seal(self, inputs.context, kept) end
  return out
end

--- Returns a refusal if `failure` came from `elicit` for a mode the client lacks, or nil otherwise.
local function lacking(inputs: Inputs, failure?: Failure): Refusal?
  if failure == nil then return nil end
  local mode = inputs.missing[failure]
  if mode == nil then return nil end
  local none: {string: Json.Value} = {}
  return refusal(Mcp.MISSING_CAPABILITY, failure.message, { requiredCapabilities = { elicitation = { [mode] = none } } })
end

local function list_tools(self: State, params: any): (Json.Value) | (nil, Refusal)
  local w, wrong = window(self, params, #self.tools)
  if w == nil then return nil, wrong end
  local out: mut {Json.Value} = {}
  for i = w.first, w.last do
    out[#out + 1] = McpJson.tool(assert(self.tools[i]).tool)
  end
  local fields: mut {string: Json.Value} = { tools = Json.array(out) }
  if w.next ~= nil then fields["nextCursor"] = w.next end
  return cacheable(self, fields)
end

--- Returns the tool named `name`, or false if none exists.
local function tool_named(self: State, name: string): Tool | false
  local t = self.by_tool[name]
  return if t ~= nil then t else false end
end

--- Runs the tool named in `params`. Pass `found` when the transport already looked up the tool for its checks (or
--- false if none existed), so the same tool runs.
local function call_tool(self: State, params: any, call: McpServer.Call, inputs: Inputs,
                         found?: Tool | false): (Json.Value) | (nil, Refusal)
  local p, why = CALL_PARAMS:into(params)
  if p == nil then return nil, refusal(Mcp.INVALID_PARAMS, "tools/call: " .. tostring(why)) end
  local t = if found ~= nil then found else tool_named(self, p.name) end
  if t == false then
    return nil, refusal(Mcp.INVALID_PARAMS, "no such tool: " .. Json.quote(p.name))
  end
  local arguments, misfit = arguments_of(params)
  if arguments == nil then return nil, misfit end
  local held, unheld = t.input:check(arguments)
  if not held then
    return result(self, McpJson.tool_result(Mcp.result({ "the arguments do not hold to the tool's inputSchema: " .. tostring(unheld) }, { failed = true })))
  end
  local answered: Mcp.ToolResult? = nil
  local failure: Failure? = nil
  local ok, trouble = traced(function()
    local value, failed = t.spec.call(arguments, call)
    answered, failure = value, failed
  end)
  if not ok then
    if not call.cancelled() then report(self, "tool " .. p.name, trouble) end
    return nil, raised
  end
  if answered == nil and rawequal(failure, inputs.needed) then
    return input_required(self, inputs)
  end
  local lacks = if answered == nil then lacking(inputs, failure) else nil end
  if lacks ~= nil then return nil, lacks end
  local done = answered
  if done == nil then
    done = Mcp.result({ if failure ~= nil then tostring(failure) else "the tool failed" end }, { failed = true })
  end
  local output = t.output
  if output ~= nil and done.isError ~= true then
    local structured = done.structuredContent
    if structured == nil then
      report(self, "tool " .. p.name, "its result has no structuredContent, though the tool has an outputSchema")
      return nil, raised
    end
    local fits, unfit = output:check(structured)
    if not fits then
      report(self, "tool " .. p.name, "its structuredContent does not hold to its outputSchema: " .. tostring(unfit))
      return nil, raised
    end
  end
  return result(self, McpJson.tool_result(done))
end

local function list_resources(self: State, params: any): (Json.Value) | (nil, Refusal)
  local w, wrong = window(self, params, #self.resources)
  if w == nil then return nil, wrong end
  local out: mut {Json.Value} = {}
  for i = w.first, w.last do
    out[#out + 1] = McpJson.resource(assert(self.resources[i]).resource)
  end
  local fields: mut {string: Json.Value} = { resources = Json.array(out) }
  if w.next ~= nil then fields["nextCursor"] = w.next end
  return cacheable(self, fields)
end

local function list_templates(self: State, params: any): (Json.Value) | (nil, Refusal)
  local w, wrong = window(self, params, #self.templates)
  if w == nil then return nil, wrong end
  local out: mut {Json.Value} = {}
  for i = w.first, w.last do
    out[#out + 1] = McpJson.template(assert(self.templates[i]))
  end
  local fields: mut {string: Json.Value} = { resourceTemplates = Json.array(out) }
  if w.next ~= nil then fields["nextCursor"] = w.next end
  return cacheable(self, fields)
end

local function read_resource(self: State, params: any, call: McpServer.Call, inputs: Inputs): (Json.Value) | (nil, Refusal)
  local p, why = READ_PARAMS:into(params)
  if p == nil then return nil, refusal(Mcp.INVALID_PARAMS, "resources/read: " .. tostring(why)) end
  local uri = p.uri
  local r = self.by_uri[uri]
  local read = self.spec.read
  local contents: ({Mcp.ResourceContents} | false)? = false
  local failure: Failure? = nil
  local ok, trouble = traced(function()
    if r ~= nil then
      local value, failed = r.read(call)
      contents, failure = value, failed
    elseif read ~= nil then
      local value, failed = read(uri, call)
      contents, failure = value, failed
    end
  end)
  if not ok then
    if not call.cancelled() then report(self, "resource " .. uri, trouble) end
    return nil, raised
  end
  local got = contents
  if got == nil and rawequal(failure, inputs.needed) then return input_required(self, inputs) end
  local lacks = if got == nil then lacking(inputs, failure) else nil end
  if lacks ~= nil then return nil, lacks end
  if got == nil then
    report(self, "resource " .. uri, if failure ~= nil then tostring(failure) else "failed" end)
    return nil, raised
  end
  if got is boolean then
    return nil, refusal(Mcp.INVALID_PARAMS, "Resource not found", { uri = uri })
  end
  -- Resource contents may be private to the caller, so reads are never marked for a shared cache regardless of the
  -- list cache scope.
  return cacheable(self, { contents = McpJson.list(got, McpJson.contents) }, "private")
end

local function list_prompts(self: State, params: any): (Json.Value) | (nil, Refusal)
  local w, wrong = window(self, params, #self.prompts)
  if w == nil then return nil, wrong end
  local out: mut {Json.Value} = {}
  for i = w.first, w.last do
    out[#out + 1] = McpJson.prompt(assert(self.prompts[i]).prompt)
  end
  local fields: mut {string: Json.Value} = { prompts = Json.array(out) }
  if w.next ~= nil then fields["nextCursor"] = w.next end
  return cacheable(self, fields)
end

local function get_prompt(self: State, params: any, call: McpServer.Call, inputs: Inputs): (Json.Value) | (nil, Refusal)
  local p, why = PROMPT_PARAMS:into(params)
  if p == nil then return nil, refusal(Mcp.INVALID_PARAMS, "prompts/get: " .. tostring(why)) end
  local spec = self.by_prompt[p.name]
  if spec == nil then
    return nil, refusal(Mcp.INVALID_PARAMS, "no such prompt: " .. Json.quote(p.name))
  end
  local arguments = p.arguments or {}
  for _, a in ipairs(spec.prompt.arguments or {}) do
    if a.required == true and arguments[a.name] == nil then
      return nil, refusal(Mcp.INVALID_PARAMS, "prompt " .. p.name .. " requires the argument " .. a.name)
    end
  end
  local answered: Mcp.PromptResult? = nil
  local failure: Failure? = nil
  local ok, trouble = traced(function()
    local value, failed = spec.get(arguments, call)
    answered, failure = value, failed
  end)
  if not ok then
    if not call.cancelled() then report(self, "prompt " .. p.name, trouble) end
    return nil, raised
  end
  local done = answered
  if done == nil and rawequal(failure, inputs.needed) then return input_required(self, inputs) end
  local lacks = if done == nil then lacking(inputs, failure) else nil end
  if lacks ~= nil then return nil, lacks end
  if done == nil then
    report(self, "prompt " .. p.name, if failure ~= nil then tostring(failure) else "failed" end)
    return nil, raised
  end
  return result(self, McpJson.prompt_result(done))
end

--- Returns why `asked` does not match a known argument (unknown prompt, template, or argument), or nil if it is
--- valid.
local function unknown(self: State, asked: Mcp.Completing): string?
  local prompt, template = asked.prompt, asked.template
  if prompt ~= nil then
    local spec = self.by_prompt[prompt]
    if spec == nil then return "no such prompt: " .. Json.quote(prompt) end
    for _, a in ipairs(spec.prompt.arguments or {}) do
      if a.name == asked.argument then return nil end
    end
    return "prompt " .. prompt .. " takes no argument " .. Json.quote(asked.argument)
  end
  local uri = assert(template)
  for _, t in ipairs(self.templates) do
    if t.uriTemplate == uri then
      for _, name in ipairs(wire.template_variables(uri)) do
        if name == asked.argument then return nil end
      end
      return "the template " .. uri .. " has no variable " .. Json.quote(asked.argument)
    end
  end
  return "no such resource template: " .. Json.quote(uri)
end

local function complete(self: State, params: any, call: McpServer.Call): (Json.Value) | (nil, Refusal)
  local asked, why = wire.completing_of(params)
  if asked == nil then return nil, refusal(Mcp.INVALID_PARAMS, why) end
  local wrong = unknown(self, asked)
  if wrong ~= nil then return nil, refusal(Mcp.INVALID_PARAMS, "completion/complete: " .. wrong) end
  local handler = assert(self.spec.complete)
  local answered: Mcp.Completion? = nil
  local failure: Failure? = nil
  local ok, trouble = traced(function()
    local value, failed = handler(asked, call)
    answered, failure = value, failed
  end)
  local what = "completion of " .. asked.argument .. " of " ..
    (if asked.prompt ~= nil then "prompt " .. assert(asked.prompt) else "template " .. assert(asked.template) end)
  if not ok then
    if not call.cancelled() then report(self, what, trouble) end
    return nil, raised
  end
  local done = answered
  if done == nil then
    report(self, what, if failure ~= nil then tostring(failure) else "failed" end)
    return nil, raised
  end
  return result(self, wire.completion(done))
end

local function discover(self: State): Json.Value
  local fields: mut {string: Json.Value} = {
    supportedVersions = McpJson.strings({ Mcp.VERSION }),
    capabilities = capabilities(self),
  }
  local instructions = self.spec.instructions
  if instructions ~= nil then fields["instructions"] = instructions end
  return cacheable(self, fields)
end

--- What an earlier revision's `initialize` names.
local record Legacy
  protocolVersion?: string
end

local LEGACY <const>: Shape.Typed<Legacy> = Shape.record_of("Legacy")

--- Returns whether the server handles `method`: always true for discovery, and true for each enabled feature's
--- methods.
local function offers(self: State, method: string): boolean
  if method == "server/discover" then return true end
  if method == "tools/list" or method == "tools/call" then return has_tools(self) end
  if method == "resources/list" or method == "resources/templates/list" or method == "resources/read" then
    return has_resources(self)
  end
  if method == "prompts/list" or method == "prompts/get" then return has_prompts(self) end
  if method == "completion/complete" then return self.spec.complete ~= nil end
  if method == "subscriptions/listen" then
    return has_tools(self) or has_prompts(self) or has_resources(self)
  end
  return false
end

--- State of an in-flight request: its notification settings and whether the client cancelled it.
local record Flight
  --- Sends a notice for the request, or nil if the transport sends nothing before the response. A `lossy` notice
  --- (progress) may be replaced by the next if the client has not read it yet.
  mut emit?: function(text: string, lossy: boolean)
  --- The `progressToken` its `_meta` names.
  mut token?: Json.Value
  --- The last progress sent.
  mut last?: number
  --- True once the response is sent or the request is cancelled; no further notices are sent.
  mut done: boolean
  mut cancelled: boolean
  --- The caller's identity from [`McpServer.HttpSpec.principal`], which handler state is bound to. Nil over stdio,
  --- where there is only one client.
  principal?: string
  --- What the request's access token grants, over a resource server.
  grant?: McpServer.Grant
  --- The tool a `tools/call` runs, as looked up by the transport for its checks, or false if none exists. Nil if the
  --- transport does not check tools.
  tool?: Tool | false
end

--- Whether `n` is a number JSON can hold: not NaN, not infinite.
local function finite(n: number): boolean
  return n == n and n ~= math.huge and n ~= -math.huge
end

--- The longest `message` a notice of progress carries; a longer one is left out.
local MAX_PROGRESS_MESSAGE <const> = 4096

--- [`McpServer.Call.progress`] for `flight`.
local function progress_of(flight: Flight): function(progress: number, total?: number, message?: string)
  return function(progress: number, total?: number, message?: string)
    local token, emit, last = flight.token, flight.emit, flight.last
    if token == nil or emit == nil or flight.done or not finite(progress) then return end
    if last ~= nil and progress <= last then return end
    flight.last = progress
    local params: mut {string: Json.Value} = { progressToken = token, progress = progress }
    if total ~= nil and finite(total) then params["total"] = total end
    if message ~= nil and #message <= MAX_PROGRESS_MESSAGE and utf8.len(message) ~= nil then
      params["message"] = message
    end
    emit(wire.notification("notifications/progress", params), true)
  end
end

--- The most subscriptions a server holds open at once.
local MAX_LISTENERS <const> = 64

--- Maximum resources one subscription may list, and the maximum length of each URI.
local MAX_SUBSCRIBED <const> = 256
local MAX_URI_BYTES <const> = 2048

local META_SUBSCRIPTION <const> = wire.META_SUBSCRIPTION

--- The params of `subscriptions/listen`.
local record ListenParams
  notifications?: Asked
end

--- The notifications a `subscriptions/listen` request asks for.
local record Asked
  toolsListChanged?: boolean
  promptsListChanged?: boolean
  resourcesListChanged?: boolean
  resourceSubscriptions?: {string}
end

local LISTEN_PARAMS <const>: Shape.Typed<ListenParams> = Shape.record_of("ListenParams")

--- Returns a notification for `method` and `params` for `listener`, with its id in `_meta`.
local function notice(listener: Listener, method: string, params?: {string: Json.Value}): string
  local out: mut {string: Json.Value} = {}
  for k, v in pairs(params or {}) do
    out[k] = v
  end
  out["_meta"] = { [META_SUBSCRIPTION] = listener.id }
  return wire.notification(method, out)
end

--- Sends a `method` notification with `params` to each subscription where `wants` returns true.
local function announce(self: State, wants: function(Filter): boolean, method: string, params?: {string: Json.Value})
  -- Iterate over a copy because a send may wait, and a subscription that ends meanwhile is removed from the list.
  local now: {Listener} = table.move(self.hub.listeners, 1, #self.hub.listeners, 1, {})
  for _, listener in ipairs(now) do
    if not listener.ended and wants(listener.filter) then
      listener.send(notice(listener, method, params))
    end
  end
end

--- Handles `subscriptions/listen`. Sends an acknowledgment, then each requested notice until the client cancels
--- (sending no response) or the server ends the subscription with a graceful end.
local function listen(self: State, params: any, flight: Flight, id: string): (Json.Value) | (nil, Refusal)
  local emit = flight.emit
  if emit == nil then
    return nil, refusal(Mcp.INVALID_REQUEST,
      "subscriptions/listen needs a stream to send its notices on: over HTTP, Accept text/event-stream")
  end
  local p, why = LISTEN_PARAMS:into(params)
  if p == nil then
    return nil, refusal(Mcp.INVALID_PARAMS, "subscriptions/listen: " .. tostring(why))
  end
  local asked: Asked = p.notifications or {}
  local uris = asked.resourceSubscriptions or {}
  if #uris > MAX_SUBSCRIBED then
    return nil, refusal(Mcp.INVALID_PARAMS, "subscriptions/listen lists more than " .. String.counted(MAX_SUBSCRIBED, "resource"))
  end
  if #self.hub.listeners >= MAX_LISTENERS then
    return nil, refusal(Mcp.INTERNAL_ERROR, "the server holds " .. String.counted(MAX_LISTENERS, "subscription") .. " already")
  end
  local resources = has_resources(self)
  local filter: Filter = {
    tools = asked.toolsListChanged == true and has_tools(self),
    prompts = asked.promptsListChanged == true and has_prompts(self),
    resources = asked.resourcesListChanged == true and resources,
    uris = {},
  }
  local agreed_uris: mut {Json.Value} = {}
  if resources then
    for _, uri in ipairs(uris) do
      if #uri <= MAX_URI_BYTES and utf8.len(uri) ~= nil and filter.uris[uri] == nil then
        filter.uris[uri] = true
        agreed_uris[#agreed_uris + 1] = uri
      end
    end
  end
  local decoded_id, _ = Json.decode(id)
  local id_value: Json.Value = id
  if decoded_id ~= nil then id_value = decoded_id end
  local listener: Listener = { filter = filter, id = id_value, wake = Poll.notifier(), ended = false,
    send = function(text: string) emit(text, false) end }
  local agreed: mut {string: Json.Value} = {}
  if filter.tools then agreed["toolsListChanged"] = true end
  if filter.prompts then agreed["promptsListChanged"] = true end
  if filter.resources then agreed["resourcesListChanged"] = true end
  if #agreed_uris > 0 then agreed["resourceSubscriptions"] = Json.array(agreed_uris) end
  -- Register the listener before sending the acknowledgment, because sending may wait. Any change meanwhile is sent
  -- after the acknowledgment in order, and the subscription limit still holds.
  local listeners = self.hub.listeners
  listeners[#listeners + 1] = listener
  listener.send(notice(listener, "notifications/subscriptions/acknowledged", { notifications = agreed }))
  while not listener.ended and not flight.cancelled do
    local ok, _ = listener.wake:wait()
    if not ok then break end
  end
  for i, each in ipairs(listeners) do
    if each == listener then
      table.remove(listeners, i)
      break
    end
  end
  if not listener.ended then
    return nil, refusal(Mcp.INTERNAL_ERROR, "the subscription was cancelled")
  end
  return {
    resultType = "complete",
    _meta = { [META_SERVER] = McpJson.implementation(self.spec.info), [META_SUBSCRIPTION] = listener.id },
  }
end

--- The response to the request of `method` with `params`.
local function dispatch(self: State, method: string, params: any, flight: Flight, id: string,
                        http?: HttpServer.Request): (Json.Value) | (nil, Refusal)
  -- Each refusal of initialize lists the versions the server supports. Over HTTP, an unimplemented method returns 404
  -- with -32601; over stdio, the code is the implementation's.
  if method == "initialize" then
    local legacy, _ = LEGACY:into(params)
    local requested = if legacy ~= nil then legacy.protocolVersion or "" else "" end
    return nil, refusal(if http ~= nil then Mcp.METHOD_NOT_FOUND else Mcp.UNSUPPORTED_VERSION end,
      "this server speaks MCP " .. Mcp.VERSION .. " only, which has no initialize: send each request with its _meta",
      { supported = McpJson.strings({ Mcp.VERSION }), requested = requested })
  end
  if not offers(self, method) then
    return nil, refusal(Mcp.METHOD_NOT_FOUND, "Method not found: " .. method)
  end
  local meta, wrong = meta_of(params)
  if meta == nil then return nil, wrong end
  flight.token = meta.progress_token
  local retry, unread = RETRY_PARAMS:into(params)
  if retry == nil then
    return nil, refusal(Mcp.INVALID_PARAMS, method .. ": " .. tostring(unread))
  end
  local name, unnamed = named_of(method, params)
  if name == nil then return nil, unnamed end
  local given: {string: Json.Value} = {}
  local state: string? = nil
  local may_ask = method == "tools/call" or method == "prompts/get" or method == "resources/read"
  -- The state is bound to the request it was kept for: its method, what it names, its arguments, and who asks.
  local digest = ""
  if retry.arguments ~= nil then
    -- Canonical text of these arguments as the handler receives them: members sorted and integers kept exact
    -- ([`Json.canonical`] reads integers past 2^53 as doubles). Here 1.0 differs from 1, so the client must send them
    -- unchanged.
    local text, untold = Json.encode_any(retry.arguments)
    if text == nil then
      return nil, refusal(Mcp.INVALID_PARAMS, method .. ": arguments cannot be read: " .. tostring(untold))
    end
    digest = Hash.sha256(text)
  end
  local context = method .. "\0" .. Hash.sha256(if name ~= false then name else "" end) .. Hash.sha256(flight.principal or "") .. digest
  if may_ask then
    local raw = retry.inputResponses
    if raw ~= nil then
      local answers, _ = Json.to_object(raw)
      if answers == nil or Json.is_array(raw) then
        return nil, refusal(Mcp.INVALID_PARAMS, method .. ": inputResponses must be an object")
      end
      given = answers
    end
    local sealed = retry.requestState
    if sealed ~= nil and not sealed is string then
      return nil, refusal(Mcp.INVALID_PARAMS, method .. ": requestState must be a string")
    end
    if sealed is string then
      local opened, why = unseal(self, context, sealed)
      if opened == nil then
        return nil, refusal(Mcp.INVALID_PARAMS, method .. ": requestState is not valid: " .. why)
      end
      state = opened
    end
  end
  local inputs: Inputs = { given = given, asked = {}, count = 0, context = context, missing = {},
    needed = Failure.new("mcp: the client is asked for input first") }
  local declared = meta.capabilities
  local call: McpServer.Call = { client = meta.client, capabilities = declared, http = http, grant = flight.grant,
    progress = progress_of(flight), cancelled = function(): boolean return flight.cancelled end,
    state = state,
    elicit = function(key: string, elicitation: Mcp.Elicitation): (Mcp.Elicited) | (nil, Failure)
      if not may_ask then return nil, Failure.new("mcp: " .. method .. " may not ask for input") end
      return elicit(inputs, declared, key, elicitation)
    end,
    keep = function(kept: string)
      if #kept > MAX_KEPT then
        error("mcp: keep: at most " .. String.counted(MAX_KEPT, "byte"), 2)
      end
      inputs.kept = kept
    end }
  if method == "server/discover" then return discover(self) end
  if method == "tools/list" and has_tools(self) then return list_tools(self, params) end
  if method == "tools/call" and has_tools(self) then
    return call_tool(self, params, call, inputs, flight.tool)
  end
  local resources = has_resources(self)
  if method == "resources/list" and resources then return list_resources(self, params) end
  if method == "resources/templates/list" and resources then
    return list_templates(self, params)
  end
  if method == "resources/read" and resources then
    return read_resource(self, params, call, inputs)
  end
  if method == "prompts/list" and has_prompts(self) then return list_prompts(self, params) end
  if method == "prompts/get" and has_prompts(self) then
    return get_prompt(self, params, call, inputs)
  end
  if method == "completion/complete" and self.spec.complete ~= nil then
    return complete(self, params, call)
  end
  if method == "subscriptions/listen" then return listen(self, params, flight, id) end
  return nil, refusal(Mcp.METHOD_NOT_FOUND, "Method not found: " .. method)
end

--- Returns the response to `message`, using `http` when called over HTTP.
local function answer_message(self: State, message: wire.Message, http?: HttpServer.Request, flight?: Flight): McpServer.Answer
  local method = message.method
  if method == nil then
    return { body = wire.error(message.id, Mcp.INVALID_REQUEST, "a client sends requests and notifications, not responses"),
      status = 400 }
  end
  local id = message.id
  if id == nil then
    -- Notification. In this revision the client only sends notifications/cancelled, which serve_stdio handles before
    -- reaching here; over HTTP, the client cancels by closing the stream.
    return { body = nil, status = 202 }
  end
  local running: Flight = flight or { done = false, cancelled = false }
  local answered, refused_with = dispatch(self, method, message.params, running, id, http)
  running.done = true
  if answered == nil then
    return { body = wire.error(id, refused_with.code, refused_with.message, refused_with.data), status = status_of(refused_with.code) }
  end
  local body = wire.response(id, answered)
  if body == nil then
    -- A string a handler returned is not UTF-8, which JSON cannot hold.
    report(self, method, "the answer could not be encoded as JSON")
    return { body = wire.error(id, Mcp.INTERNAL_ERROR, raised.message), status = 500 }
  end
  return { body = body, status = 200 }
end

--- The response to `text`, one JSON-RPC message.
local function answer(self: State, text: string, http?: HttpServer.Request): McpServer.Answer
  local message, why = wire.message(text)
  if message == nil then
    local code = why.code or Mcp.INVALID_REQUEST
    return { body = wire.error(nil, code, why.message), status = 400 }
  end
  return answer_message(self, message, http)
end

--- Maximum concurrent requests for a stdio server. Further lines wait until an active request finishes.
local MAX_IN_FLIGHT <const> = 32

--- A Reader for `fd` that waits for readability when called in a task so other tasks keep running. Reading a blocking
--- descriptor directly would stall all tasks.
local class WaitingReader is Stream.Reader
  inner: Stream.Reader
  fd: integer

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if Poll.in_task() then
      local ok, why = Poll.readable(self.fd)
      if not ok then return nil, why end
    end
    return self.inner:read(max_bytes)
  end

  function close(self): (true) | (nil, Failure) return self.inner:close() end
end

--- A request a stdio server is running.
local record Entry
  message: wire.Message
  --- Whether it takes one of the [`MAX_IN_FLIGHT`] places: a subscription, which runs until it is cancelled, does not.
  counted: boolean
  --- Its id, as the message holds it.
  key: string
  flight: Flight
  --- Its task, once it runs: nil while it waits for a place.
  mut task?: Poll.Task
end

--- The params of `notifications/cancelled`.
local record CancelParams
  requestId: any
  reason?: string
end

local CANCEL_PARAMS <const>: Shape.Typed<CancelParams> = Shape.record_of("CancelParams")

--- Returns the JSON text for a `requestId` as [`wire.Message`] holds it, or nil if the value is not a string or an
--- integer.
local function id_text(id: any): string?
  if id is string then return Json.quote(id) end
  if math.type(id) == "integer" then return tostring(id) end
  return nil
end

--- The most lines read ahead of the requests they start; past it, reading waits.
local MAX_INBOX <const> = 64

--- The most requests that wait for one of the [`MAX_IN_FLIGHT`] to end; one more is refused at once.
local MAX_PENDING <const> = 1024

--- Serves `lines` in a task and writes to `writer`. Each request runs in its own task so progress notices go out as
--- they are made and `notifications/cancelled` ends the request it names. A separate task reads `lines` so a cancel
--- is read while requests run. A failed write ends the server at once.
local function serve_lines(self: State, lines: Stream.Lines, writer: Stream.Writer): (true) | (nil, Failure)
  local running: mut {string: Entry} = {}
  local pending: mut {Entry} = {}
  local count = 0
  local wake = Poll.notifier()
  local failure: Failure? = nil
  local inbox: mut {string} = {}
  local ended = false
  local read_trouble = ""
  -- Writes one whole line at a time under a shield, so cancelling a request mid-write does not tear its line. A
  -- failed write or a killed task may leave a partial line, so no line follows it.
  local output = Poll.lock("mcp: another line is being written")
  local function send(text: string)
    if not output:acquire() then return end
    local trouble: Failure? = nil
    local _release <close> = Defer.new(function()
      if trouble ~= nil then
        failure = trouble
        wake:notify_all()
      end
      output:release()
    end)
    if failure ~= nil then return end
    -- What a kill, or a raise of the writer, leaves standing.
    trouble = Failure.new("mcp: a line to the client was cut off as it was written, so no line can follow it")
    Poll.shielded(function()
      local wrote, why = writer:write(text .. "\n")
      trouble = if wrote then nil else Failure.new("mcp: " .. tostring(why)) end
    end)
  end
  local function start(entry: Entry)
    if entry.counted then count = count + 1 end
    entry.task = Poll.spawn(function()
      local said = answer_message(self, entry.message, nil, entry.flight)
      if running[entry.key] == entry then running[entry.key] = nil end
      if entry.counted then count = count - 1 end
      if not entry.flight.cancelled and said.body ~= nil then send(said.body) end
      -- The loop starts the next one waiting.
      wake:notify_all()
    end)
  end
  local function launch()
    while count < MAX_IN_FLIGHT and #pending > 0 do
      local waiting = assert(table.remove(pending, 1))
      if not waiting.flight.cancelled then start(waiting) end
    end
  end
  local function cancel(params: any)
    local p, _ = CANCEL_PARAMS:into(params)
    if p == nil then return end
    local key = id_text(p.requestId)
    if key == nil then return end
    local entry = running[key]
    if entry == nil then return end
    running[key] = nil
    entry.flight.cancelled = true
    entry.flight.done = true
    local task = entry.task
    if task ~= nil then task:cancel() end
  end
  local function handle(line: string)
    if line:find("%S") == nil then return end
    local message, why = wire.message(line)
    if message == nil then
      send(wire.error(nil, why.code or Mcp.INVALID_REQUEST, why.message))
    elseif message.method == "notifications/cancelled" and message.id == nil then
      cancel(message.params)
    elseif message.method ~= nil and message.id ~= nil then
      if #pending >= MAX_PENDING then
        send(wire.error(message.id, Mcp.INTERNAL_ERROR, "the server is running too many requests: try again"))
        return
      end
      if running[message.id] ~= nil then
        -- Another with this id runs: a cancel could not tell them apart.
        send(wire.error(message.id, Mcp.INVALID_REQUEST, "a request with this id is running"))
        return
      end
      local entry: Entry = { message = message, key = message.id,
        counted = message.method ~= "subscriptions/listen",
        flight = { emit = function(text: string, _: boolean) send(text) end, done = false, cancelled = false } }
      running[entry.key] = entry
      if entry.counted then
        pending[#pending + 1] = entry
        launch()
      else
        start(entry)
      end
    else
      local said = answer_message(self, message)
      if said.body ~= nil then send(said.body) end
    end
  end
  local reader = Poll.spawn(function()
    while true do
      while #inbox >= MAX_INBOX and failure == nil do
        local ok, _ = wake:wait()
        if not ok then return end
      end
      local line, trouble = lines:next()
      if line == nil or line == false then
        ended, read_trouble = true, if line == nil then tostring(trouble) else "" end
        wake:notify_all()
        return
      end
      inbox[#inbox + 1] = line
      wake:notify_all()
    end
  end)
  -- However the serving ends, a kill of this task included. Where the client is gone, so are its subscriptions: what
  -- runs then is one of them.
  local _ended <close> = Defer.new(function()
    reader:cancel()
    for _, entry in pairs(running) do
      entry.flight.cancelled = true
      local task = entry.task
      if task ~= nil then task:cancel() end
    end
  end)
  while failure == nil do
    launch()
    if #inbox > 0 then
      handle(assert(table.remove(inbox, 1)))
      wake:notify_all()
    elseif ended and count == 0 and #pending == 0 then
      break
    else
      local ok, why = wake:wait()
      if not ok then failure = Failure.new("mcp: " .. tostring(why)) end
    end
  end
  local failed = failure
  if failed ~= nil then return nil, failed end
  if read_trouble ~= "" and read_trouble ~= Poll.CANCELLED then
    return nil, Failure.new("mcp: " .. read_trouble)
  end
  return true
end

--- Serves the protocol over stdio, in a run of its own where it is called outside one.
local function serve_stdio(self: State, input?: Stream.Reader, output?: Stream.Writer): (true) | (nil, Failure)
  local stdin: WaitingReader = { inner = Stream.from_fd(0), fd = 0, skip = nil }
  local reader: Stream.Reader = input or stdin
  local writer = output or Stream.to_fd(1)
  local lines = Stream.lines(reader, Mcp.MAX_MESSAGE_BYTES)
  if Poll.in_task() then return serve_lines(self, lines, writer) end
  local served: Failure? = nil
  local ok = false
  Poll.run(function()
    local done, why = serve_lines(self, lines, writer)
    ok, served = done == true, why
  end)
  if not ok then return nil, served or Failure.new("mcp: the server ended") end
  return true
end

-- Streamable HTTP.

--- Returns a reply that refuses an HTTP request with `status`. If `code` is given, the body is a JSON-RPC error with
--- no id.
local function refused(status: integer, code?: integer, message?: string): HttpServer.Reply
  if code == nil then return { status = status } end
  return { status = status, headers = { ["Content-Type"] = "application/json" },
    body = wire.error(nil, code, message or "") }
end

--- Whether the media type `header` names is `want`, its parameters
--- aside.
local function media_is(header: string?, want: string): boolean
  return Fields.media_type(header).essence == want
end

--- Whether a range of an Accept header is given a weight of 0: not acceptable (RFC 9110 12.4.2).
local function refuses(range: Fields.MediaType): boolean
  return Fields.qvalue(range.params["q"] or "1") == 0
end

--- Returns whether `accept` matches `want`, directly or by a wildcard. The most specific matching range decides;
--- between two equally specific ranges, one that accepts `want` wins.
local function accepts(accept: string?, want: string): boolean
  if accept == nil then return true end
  local major = want:match("^[^/]+") or want
  local levels: {string:integer} = { [want] = 3, [major .. "/*"] = 2, ["*/*"] = 1 }
  local best, taken = 0, false
  for item in accept:gmatch("[^,]+") do
    local range = Fields.media_type(item)
    local level = levels[range.essence] or 0
    if level > best or (level > 0 and level == best and not taken) then
      best, taken = level, not refuses(range)
    end
  end
  return taken
end

--- The refusal of a request whose headers disagree with its body, for `why`.
local function disagrees(why: string): Refusal
  return refusal(Mcp.HEADER_MISMATCH, why)
end

--- Returns a refusal if the headers of `req` disagree with its body `message` or the body cannot be read to compare
--- them, or nil if they agree. `tool` is the tool a `tools/call` runs, or false if there is none.
local function mismatch(req: HttpServer.Request, message: wire.Message, tool: Tool | false): Refusal?
  local method = message.method or ""
  local header_method = req.headers["mcp-method"]
  if header_method == nil then return disagrees("the request has no Mcp-Method header") end
  if header_method ~= method then
    return disagrees("Header mismatch: Mcp-Method header value " .. Json.quote(header_method) .. " does not match body value " .. Json.quote(method))
  end
  local params, _ = PARAMS:into(message.params)
  local version = req.headers["mcp-protocol-version"]
  local said: string? = nil
  if params ~= nil and params._meta ~= nil then
    local meta, _ = Json.to_object(params._meta)
    if meta ~= nil then
      local v = meta[META_VERSION]
      if v is string then said = v end
    end
  end
  if said ~= nil and version ~= said then
    return disagrees("Header mismatch: MCP-Protocol-Version header value " .. Json.quote(version or "") .. " does not match body value " .. Json.quote(said))
  end
  local body_name, unnamed = named_of(method, message.params)
  if body_name == nil then return unnamed end
  if body_name ~= false then
    local header_name = req.headers["mcp-name"]
    if header_name == nil then return disagrees("the request has no Mcp-Name header") end
    local decoded = Mcp.header_read(header_name)
    if decoded ~= body_name then
      return disagrees("Header mismatch: Mcp-Name header value does not match body value " .. Json.quote(body_name))
    end
  end
  if tool ~= false then
    local arguments, misfit = arguments_of(message.params)
    if arguments == nil then return misfit end
    for _, m in ipairs(tool.mirrors) do
      local field = "mcp-param-" .. m.header:lower()
      local value, bad = Mcp.mirror_value(arguments, m.path)
      if value == nil then
        return disagrees("argument " .. table.concat(m.path, ".") .. ": " .. tostring(bad))
      end
      local header = req.headers[field]
      if value == false and header ~= nil then
        -- Stricter than the protocol requires: an intermediary may still route by a header even when the server does
        -- not use its value.
        return disagrees("Header mismatch: Mcp-Param-" .. m.header .. " is sent for an argument the body does not hold")
      end
      if value is string then
        if header == nil then
          return disagrees("the request has no Mcp-Param-" .. m.header .. " header")
        end
        local decoded = Mcp.header_read(header)
        local same = decoded == value
        if not same and decoded ~= nil and value:find("^%-?%d+$") ~= nil then
          -- An integer written with a zero fraction ("42.0") is the same
          -- integer; nothing else (hex, exponents) is.
          local whole = decoded:match("^(%-?%d+)%.0+$")
          same = whole ~= nil and math.tointeger(tonumber(whole)) == math.tointeger(tonumber(value))
        end
        if not same then
          return disagrees("Header mismatch: Mcp-Param-" .. m.header .. " header value does not match body value")
        end
      end
    end
  end
  return nil
end

--- Returns whether the `Origin` header `origin` is in `allowed`, a set of normalized origins ([`Origin.normalize`]).
--- Matches the web framework's CORS and CSRF checks: `https://Example.com:443` matches `https://example.com`. Returns
--- false for a non-origin header such as "null" or a repeated header.
local function allowed_origin(origin: string, allowed: {string:boolean}): boolean
  local normal = Origin.normalize(origin)
  return normal ~= nil and allowed[normal] == true
end

--- How long an idle event stream waits before sending a comment to keep intermediate proxies from closing the
--- connection.
local KEEPALIVE_NS <const> = 5 * 1000000000

--- The most unread notices an event stream buffers for a client. Past this limit the stream closes so a slow client
--- starts again.
local MAX_QUEUED <const> = 256

--- The body of a streamed response: its notices, then the response, then the end. A new progress notice replaces an
--- unread one so a slow client buffers at most one. Other notices (from subscriptions) are queued up to
--- [`MAX_QUEUED`]. Closing the stream before the response (because the client left or the server stopped) cancels the
--- request.
local class EventReader is Stream.Reader
  notifier: Poll.Notifier
  flight: Flight
  mut queue: mut {integer: string}
  --- The first queued notice not yet read, and the next free place.
  mut head: integer
  mut tail: integer
  mut latest?: string
  mut answer?: string
  mut task?: Poll.Task
  mut finished: boolean
  --- When the stream ends because its grant expired, in nanoseconds since the epoch, or nil if it has no time limit.
  ends_ns?: integer

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    while true do
      local latest, final = self.latest, self.answer
      local queued = self.queue[self.head]
      if queued ~= nil then
        self.queue[self.head] = nil
        self.head = self.head + 1
        return Sse.format({ event = "message", data = queued })
      end
      if latest ~= nil then
        self.latest = nil
        return Sse.format({ event = "message", data = latest })
      end
      if final ~= nil then
        self.answer = nil
        self.finished = true
        return Sse.format({ event = "message", data = final })
      end
      if self.finished then return false end
      -- A client that leaves has the server close the stream, which wakes this wait.
      local quiet_ns = Clock.monotonic_ns() + KEEPALIVE_NS
      while true do
        local wait_ns = quiet_ns - Clock.monotonic_ns()
        local ends_ns = self.ends_ns
        if ends_ns ~= nil then
          local left = ends_ns - Clock.now_ns()
          if left <= 0 then
            -- The token it was opened with is past its time: the client asks again with a new one.
            local _, _ = self:close()
            return false
          end
          if left < wait_ns then wait_ns = left end
        end
        local ok, why = self.notifier:wait(math.max(wait_ns, 0))
        if ok then break end
        if why.kind ~= "timeout" then return nil, why end
        if Clock.monotonic_ns() >= quiet_ns then return ": working\n\n" end
      end
    end
  end

  function close(self): (true) | (nil, Failure)
    if not self.finished then
      self.finished = true
      self.flight.cancelled = true
      self.flight.done = true
      local task = self.task
      if task ~= nil then task:cancel() end
      -- A read waiting for a notice sees the end.
      self.notifier:notify_all()
    end
    self.queue, self.head, self.tail, self.latest, self.answer = {}, 1, 1, nil, nil
    return true
  end
end

--- Runs the handler for `message` in its own task and returns its response as an event stream.
local function streamed(self: State, message: wire.Message, req: HttpServer.Request, flight: Flight): HttpServer.Reply
  local notifier = Poll.notifier()
  local grant = flight.grant
  local expires = if grant ~= nil then grant.expires else nil end
  local body: EventReader = { notifier = notifier, flight = flight, queue = {}, head = 1, tail = 1, finished = false,
    latest = nil, answer = nil, task = nil, skip = nil,
    ends_ns = if expires ~= nil then Clock.seconds(math.max(0, math.min(expires, math.maxinteger // 1000000000))) else nil end }
  flight.emit = function(text: string, lossy: boolean)
    if body.finished then return end
    if lossy then
      body.latest = text
    elseif body.tail - body.head >= MAX_QUEUED then
      local _, _ = body:close()
    else
      body.queue[body.tail] = text
      body.tail = body.tail + 1
    end
    notifier:notify_all()
  end
  body.task = Poll.spawn(function()
    local said = answer_message(self, message, req, flight)
    if flight.cancelled then return end
    -- A response always comes: a request with none (a notification) is not streamed.
    body.answer = said.body or wire.error(message.id, Mcp.INTERNAL_ERROR, raised.message)
    notifier:notify_all()
  end)
  return { status = 200, headers = { ["Content-Type"] = "text/event-stream", ["Cache-Control"] = "no-cache, no-transform" },
    body = body, until_gone = true }
end

--- Whether `accept` names `want` itself, not by a wildcard: a client that asks for an event stream says so.
local function names(accept: string?, want: string): boolean
  if accept == nil then return false end
  for item in accept:gmatch("[^,]+") do
    local range = Fields.media_type(item)
    if range.essence == want and not refuses(range) then return true end
  end
  return false
end

--- What a resource server publishes beside its endpoint: where its metadata is, and the metadata.
local record Protected
  oauth: McpServer.OAuth
  --- The path the metadata is served at, and its whole URL.
  path: string
  url: string
  --- The metadata's JSON text.
  body: string
end

--- Builds the protected resource metadata for `oauth` at `path`. Raises if `oauth` is invalid.
local function protected(oauth: McpServer.OAuth, path: string): Protected
  local parts, why = Url.parse(oauth.resource)
  if parts == nil then error("mcp: handler: oauth.resource: " .. tostring(why), 4) end
  if not Url.secure(parts, { browser = true }) then
    error("mcp: handler: oauth.resource must be https (http only for loopback)", 4)
  end
  if parts.query ~= nil or parts.fragment ~= nil or parts.userinfo ~= nil then
    error("mcp: handler: oauth.resource has a query, a fragment or a user: a canonical URI has none", 4)
  end
  local at = if parts.path == "" then "/" else parts.path end
  if at ~= path then
    error("mcp: handler: oauth.resource's path " .. Json.quote(at) .. " does not match the endpoint path " .. Json.quote(path), 4)
  end
  if #oauth.authorization_servers < 1 then
    error("mcp: handler: oauth.authorization_servers is empty", 4)
  end
  local origin = Url.origin(parts.scheme, parts.host, parts.port)
  local metadata_path = "/.well-known/oauth-protected-resource" .. (if at == "/" then "" else at end)
  local doc: mut {string: Json.Value} = { resource = oauth.resource,
    authorization_servers = McpJson.strings(oauth.authorization_servers),
    bearer_methods_supported = McpJson.strings({ "header" }) }
  local scopes = oauth.scopes
  if scopes ~= nil then
    for _, scope in ipairs(scopes) do
      if not is_scope(scope) then
        error("mcp: handler: oauth.scopes: " .. Json.quote(scope) .. " is not a scope token", 4)
      end
    end
    doc["scopes_supported"] = McpJson.strings(scopes)
  end
  local body, bad = Json.encode(doc)
  if body == nil then error("mcp: handler: oauth: " .. tostring(bad), 4) end
  return { oauth = oauth, path = metadata_path, url = origin .. metadata_path, body = body }
end

--- `text` as the value of a challenge's parameter: quoted, its quotes and backslashes escaped.
local function quoted(text: string): string
  return '"' .. text:gsub('[\\"]', "\\%0") .. '"'
end

--- Returns a challenge reply: 401 for a missing or refused token, 403 for insufficient scopes. `scopes` lists the
--- scopes to request.
local function challenge(p: Protected, status: integer, err?: string, scopes?: {string}, words?: string): HttpServer.Reply
  local parts: mut {string} = { "resource_metadata=" .. quoted(p.url) }
  if err ~= nil then parts[#parts + 1] = "error=" .. quoted(err) end
  if scopes ~= nil and #scopes > 0 then
    local named = "scope=" .. quoted(table.concat(scopes, " "))
    parts[#parts + 1] = named
  end
  local reply = refused(status, Mcp.INVALID_REQUEST, words or (if status == 403 then "Forbidden" else "Unauthorized" end))
  local headers: mut {string: string} = { ["Content-Type"] = "application/json" }
  headers["WWW-Authenticate"] = "Bearer " .. table.concat(parts, ", ")
  reply.headers = headers
  return reply
end

--- The access token of an `Authorization` header (`Bearer <token>`, the scheme in any case), or nil.
local function bearer_token(header?: string): string?
  if header == nil then return nil end
  local scheme, credentials = header:match("^(%S+) +(%S+)%s*$")
  if scheme == nil or credentials == nil or scheme:lower() ~= "bearer" then return nil end
  return credentials
end

--- Whether `granted` holds `needed`, as `oauth` reads scopes.
local function holds(oauth: McpServer.OAuth, granted: {string}, needed: string): boolean
  local covers = oauth.covers
  if covers ~= nil then return covers(granted, needed) end
  for _, g in ipairs(granted) do
    if g == needed then return true end
  end
  return false
end

--- The reply that refuses the request `message` with `why`.
local function refused_request(message: wire.Message, why: Refusal): HttpServer.Reply
  return { status = status_of(why.code), headers = { ["Content-Type"] = "application/json" },
    body = wire.error(message.id, why.code, why.message, why.data) }
end

--- The handler [`McpServer.Instance.handler`] returns.
local function handler(self: State, spec: McpServer.HttpSpec): function(HttpServer.Request): HttpServer.Reply
  local path = spec.path or "/mcp"
  local origins = Origin.set(spec.origins, "mcp: handler: origins", { level = 2 })
  local authorize = spec.authorize
  local oauth = spec.oauth
  if (authorize == nil) == (oauth == nil) then
    error("mcp: handler: give one of authorize and oauth", 3)
  end
  local resource = if oauth ~= nil then protected(oauth, path) else nil end
  local given_principal = spec.principal
  local function principal_of(req: HttpServer.Request, grant?: McpServer.Grant): string
    if given_principal ~= nil then return given_principal(req) end
    if grant ~= nil then return "iss " .. grant.issuer .. "\0sub " .. grant.subject end
    return req.headers["authorization"] or ""
  end
  return function(req: HttpServer.Request): HttpServer.Reply
    if resource ~= nil and req.path == resource.path then
      if req.method ~= "GET" then
        local reply = refused(405)
        reply.headers = { Allow = "GET" }
        return reply
      end
      return { status = 200, headers = { ["Content-Type"] = "application/json", ["Access-Control-Allow-Origin"] = "*" },
        body = resource.body }
    end
    local origin = req.headers["origin"]
    if origin ~= nil and not allowed_origin(origin, origins) then
      return refused(403, Mcp.INVALID_REQUEST, "Forbidden: origin " .. Json.quote(origin) .. " is not allowed")
    end
    if req.path ~= path then return refused(404) end
    if req.method ~= "POST" then
      local reply = refused(405)
      reply.headers = { Allow = "POST" }
      return reply
    end
    local grant: McpServer.Grant? = nil
    if resource ~= nil then
      local token = bearer_token(req.headers["authorization"])
      if token == nil then return challenge(resource, 401, nil, resource.oauth.scopes) end
      local granted, _ = resource.oauth.verify(token, resource.oauth.resource)
      if granted == nil then
        return challenge(resource, 401, "invalid_token", resource.oauth.scopes)
      end
      grant = granted
    elseif authorize ~= nil and not authorize(req) then
      return refused(401, Mcp.INVALID_REQUEST, "Unauthorized")
    end
    if not media_is(req.headers["content-type"], "application/json") then
      return refused(415, Mcp.INVALID_REQUEST, "the body must be application/json")
    end
    if not accepts(req.headers["accept"], "application/json") then
      return refused(406, Mcp.INVALID_REQUEST, "this server returns application/json")
    end
    local text, over = Stream.read_at_most(req.body, Mcp.MAX_MESSAGE_BYTES)
    if text == nil then return refused(400, Mcp.PARSE_ERROR, tostring(over)) end
    if over then
      return refused(413, Mcp.INVALID_REQUEST, "the message is too large")
    end
    local message, bad = wire.message(text)
    if message == nil then return refused(400, bad.code or Mcp.INVALID_REQUEST, bad.message) end
    -- Looked up once: no other tool than the one checked here runs, whatever an update does meanwhile.
    local tool: Tool | false = false
    if message.method ~= nil and message.id ~= nil and message.method ~= "initialize" then
      if req.headers["mcp-protocol-version"] == nil then
        return { status = 400, headers = { ["Content-Type"] = "application/json" },
          body = wire.error(message.id, Mcp.HEADER_MISMATCH, "the request has no MCP-Protocol-Version header") }
      end
      if message.method == "tools/call" then
        local name, unnamed = named_of("tools/call", message.params)
        if name == nil then return refused_request(message, unnamed) end
        if name ~= false then tool = tool_named(self, name) end
      end
      -- Check headers before _meta's version, so an unsupported version that disagrees with the header is refused as
      -- a mismatch.
      local p, _ = PARAMS:into(message.params)
      if p ~= nil and p._meta ~= nil then
        local wrong = mismatch(req, message, tool)
        if wrong ~= nil then return refused_request(message, wrong) end
      end
    end
    if resource ~= nil and tool ~= false then
      local granted = assert(grant).scopes
      local needs = tool.spec.scopes or {}
      for _, needed in ipairs(needs) do
        if not holds(resource.oauth, granted, needed) then
          -- Request every scope the tool needs at once so one authorization gets them all, and include already
          -- granted scopes so the new token does not drop them.
          local wanted: mut {string} = {}
          local seen: mut {string: boolean} = {}
          for _, list in ipairs({ granted, needs }) do
            for _, each in ipairs(list) do
              if seen[each] == nil and is_scope(each) then
                seen[each] = true
                wanted[#wanted + 1] = each
              end
            end
          end
          return challenge(resource, 403, "insufficient_scope", wanted,
            "Forbidden: the tool " .. tool.spec.tool.name .. " needs the scopes " .. table.concat(needs, " "))
        end
      end
    end
    local flight: Flight = { done = false, cancelled = false, principal = principal_of(req, grant), grant = grant,
      tool = tool }
    if message.method ~= nil and message.id ~= nil and names(req.headers["accept"], "text/event-stream") and
        Poll.in_task() then
      local meta, _ = meta_of(message.params)
      if meta ~= nil and (meta.progress_token ~= nil or message.method == "subscriptions/listen") then
        return streamed(self, message, req, flight)
      end
    end
    local said = answer_message(self, message, req, flight)
    if said.body == nil then return { status = said.status } end
    return { status = said.status, headers = { ["Content-Type"] = "application/json" }, body = said.body }
  end
end

--- Says `line` on stderr.
local function say(line: string)
  local _, _ = Fs.stderr:write(line .. "\n")
end

--- `text` (`host:port`, `[v6]:port`) as a TCP address, or nil and why.
local function listen_address(text: string): (Net.Address) | (nil, Failure)
  local host, port = text:match("^%[([^%]]+)%]:(%d+)$")
  if host == nil then host, port = text:match("^([^:]+):(%d+)$") end
  local number = if port ~= nil and #port <= 5 then math.tointeger(tonumber(port)) else nil end
  if host == nil or number == nil or number > 65535 then
    return nil, Failure.new("--http takes host:port, such as 127.0.0.1:8080, not " .. text)
  end
  return Net.tcp(host, number)
end

--- What `main`'s HTTP options ask for: the spec, and where to listen.
local record Listening
  address: Net.Address
  spec: McpServer.HttpSpec
end

--- The HTTP serving `parsed` asks for, or nil and why it is refused.
local function listening(parsed: Flags.Parsed, at: string): (Listening) | (nil, Failure)
  local address, bad = listen_address(at)
  if address == nil then return nil, bad end
  local token_env = parsed.values["--token-env"]
  local anyone = parsed.set["--anyone"] == true
  local authorize: function(HttpServer.Request): boolean
  if token_env ~= nil and anyone then
    return nil, Failure.new("--token-env and --anyone cannot be used together: give one")
  elseif token_env ~= nil then
    local token = Env.get(token_env)
    if token == nil or #token < 16 then
      return nil, Failure.new("--token-env " .. token_env .. ": $" .. token_env ..
          " must hold a token of at least 16 bytes")
    end
    authorize = McpServer.bearer(token)
  elseif anyone then
    if not Net.loopback(address) then
      return nil, Failure.new("--anyone serves every caller, so it requires a loopback host, not " .. at)
    end
    authorize = McpServer.anyone
  else
    return nil, Failure.new("--http needs --token-env NAME, the variable that holds the bearer token, or --anyone " ..
        "on a loopback host")
  end
  local origins = parsed.all["--origin"]
  -- Level 0 raises at pcall, so the message carries no position: the handler refuses the same entries in the same words.
  local listed, why = pcall(Origin.set, origins, "--origin", { level = 0 })
  if not listed then return nil, Failure.new(tostring(why)) end
  return { address = address, spec = { authorize = authorize, origins = origins, path = parsed.values["--path"] } }
end

--- [`McpServer.Instance.main`], whose help calls the program `called`.
local function main(self: McpServer.Instance, called: string, argv: {string}, from?: integer): integer
  if Flags.asks_help(argv, from or 1, MAIN_OPTIONS) then
    local help = Flags.help({ about = "run an MCP server, over stdio with no options", usage = "[options]", spec = MAIN_OPTIONS },
      called, 100)
    local written, why = Fs.stdout:write(help .. "\n")
    if written == nil then
      say("mcp: " .. tostring(why))
      return 1
    end
    return 0
  end
  local parsed, trouble = Flags.parse(argv, from or 1, MAIN_OPTIONS)
  if parsed == nil then
    say("mcp: " .. tostring(trouble) .. "; --help lists the options")
    return 2
  end
  if #parsed.words > 0 then
    say("mcp: " .. parsed.words[1] .. ": the server takes options only")
    return 2
  end
  for _, name in ipairs({ "--http", "--token-env", "--path" }) do
    local all = parsed.all[name]
    if all ~= nil and #all > 1 then
      say("mcp: " .. name .. " is given more than once")
      return 2
    end
  end
  local path_given = parsed.values["--path"]
  if path_given ~= nil and path_given:sub(1, 1) ~= "/" then
    say("mcp: --path takes a path that starts with /, not " .. path_given)
    return 2
  end
  local at = parsed.values["--http"]
  if at == nil then
    for _, name in ipairs(parsed.given) do
      say("mcp: " .. name .. " is for --http")
      return 2
    end
    local ok, why = self:serve_stdio()
    if not ok then
      say("mcp: " .. tostring(why))
      return 1
    end
    return 0
  end
  local wanted, refused_why = listening(parsed, at)
  if wanted == nil then
    say("mcp: " .. tostring(refused_why))
    return 2
  end
  local path = wanted.spec.path or "/mcp"
  local Http = require("cosmic.http.server")
  local served, why = Http.serve{
    listeners = { wanted.address },
    handle = self:handler(wanted.spec),
    on_ready = function(addresses: {Net.Address}, _: Net.Server)
      for _, bound in ipairs(addresses) do
        say("mcp: serving http://" .. Ip.authority(bound.host or "", bound.port) .. path)
      end
    end,
  }
  if not served then
    say("mcp: " .. tostring(why))
    return 1
  end
  return 0
end

--- A server, over its state.
local class Running is McpServer.Instance
  state: State

  function answer(self, text: string, http?: HttpServer.Request): McpServer.Answer
    return answer(self.state, text, http)
  end

  function serve_stdio(self, input?: Stream.Reader, output?: Stream.Writer): (true) | (nil, Failure)
    return serve_stdio(self.state, input, output)
  end

  function handler(self, spec: McpServer.HttpSpec): function(HttpServer.Request): HttpServer.Reply
    return handler(self.state, spec)
  end

  function main(self, argv: {string}, from?: integer): integer
    local name = self.state.spec.info.name
    return main(self, if name ~= "" then name else "server" end, argv, from)
  end

  function update(self, changes: McpServer.Changes)
    local old = self.state
    local spec = old.spec
    local next_spec: McpServer.Spec = {
      info = spec.info, instructions = spec.instructions, tools = changes.tools or spec.tools,
      resources = changes.resources or spec.resources, templates = changes.templates or spec.templates,
      read = spec.read, prompts = changes.prompts or spec.prompts, offers = spec.offers, complete = spec.complete,
      page_size = spec.page_size,
      ttl_ns = spec.ttl_ns,
      cache_scope = spec.cache_scope, on_error = spec.on_error, state_key = old.state_key,
      state_ttl_ns = spec.state_ttl_ns,
    }
    local fresh = state_of(next_spec)
    old.spec, old.tools, old.by_tool = fresh.spec, fresh.tools, fresh.by_tool
    old.resources, old.by_uri, old.templates = fresh.resources, fresh.by_uri, fresh.templates
    old.prompts, old.by_prompt = fresh.prompts, fresh.by_prompt
    if changes.tools ~= nil then
      announce(old, function(f: Filter): boolean return f.tools end, "notifications/tools/list_changed")
    end
    if changes.resources ~= nil or changes.templates ~= nil then
      announce(old, function(f: Filter): boolean return f.resources end, "notifications/resources/list_changed")
    end
    if changes.prompts ~= nil then
      announce(old, function(f: Filter): boolean return f.prompts end, "notifications/prompts/list_changed")
    end
  end

  function resource_updated(self, uri: string)
    announce(self.state, function(f: Filter): boolean return f.uris[uri] == true end, "notifications/resources/updated",
      { uri = uri })
  end

  function end_subscriptions(self)
    for _, listener in ipairs(self.state.hub.listeners) do
      listener.ended = true
      listener.wake:notify_all()
    end
  end
end

--- Returns a new server from `spec`. Raises if:
--- - a tool name is duplicated or has characters outside `A-Z a-z 0-9 _ - .`
--- - a tool schema is not `"type": "object"` or names an `x-mcp-header` the transport refuses
--- - a resource URI or prompt name is duplicated
function McpServer.new(spec: McpServer.Spec): McpServer.Instance
  local running: Running = { state = state_of(spec) }
  return running
end

--- Returns an `authorize` function that accepts requests whose `Authorization` header is `Bearer <token>` (the scheme
--- is case-insensitive), comparing `token` in constant time. Raises if `token` is shorter than 16 bytes, because a
--- short token could be guessed.
function McpServer.bearer(token: string): function(HttpServer.Request): boolean
  if #token < 16 then error("mcp: bearer: a token must be at least 16 bytes", 2) end
  return function(req: HttpServer.Request): boolean
    local said = req.headers["authorization"]
    if said == nil then return false end
    local scheme, credentials = said:match("^(%S+) +(%S+)%s*$")
    return scheme ~= nil and credentials ~= nil and scheme:lower() == "bearer" and Hash.equal(credentials, token)
  end
end

--- The calls of one command tool now running.
local record CallCount
  mut count: integer
end

--- One call's place among them, given back however the call ends: a return, a raise, or its task ended mid-wait.
local class Slot
  running: CallCount

  function __close(self)
    self.running.count = self.running.count - 1
  end
end

--- Builds a tool from `spec` with argument shape `args` and optional `outputSchema` `output`. `sent` converts the
--- handler's return value into a tool result. Raises at the caller's caller if the limits do not fit.
local function tool_of<A is Some, R is Some>(args: Shape.Typed<A>, spec: McpServer.TypedTool<A, R>,
                                             sent: function(R): Mcp.ToolResult, output?: {string: Json.Value}): McpServer.ToolSpec
  local input, misfit = JsonSchema.of(args, spec.limits)
  if input == nil then error("mcp: tool " .. spec.name .. ": " .. tostring(misfit), 3) end
  local run = spec.call
  return {
    tool = { name = spec.name, title = spec.title, description = spec.description, annotations = spec.annotations,
      icons = spec.icons, inputSchema = input, outputSchema = output },
    scopes = spec.scopes,
    call = function(given: {string: Json.Value}, call: McpServer.Call): (Mcp.ToolResult) | (nil, Failure)
      local held, why = args:into(given)
      if held == nil then return nil, why end
      local answered, failed = run(held, call)
      if answered == nil then return nil, failed end
      return sent(answered)
    end,
  }
end

--- Returns a tool whose arguments are a record. Its `inputSchema` comes from [`JsonSchema.of`] on `args`, so the
--- client's model reads each field's type and doc comment, and the handler receives the typed record. Raises if
--- `limits` do not fit the record. For arguments known only at runtime, write a [`McpServer.ToolSpec`] directly.
---
---     local record Add
---       --- the first of the two
---       a: integer
---       b: integer
---     end
---     local add = McpServer.tool(Shape.record_of("Add"), {
---       name = "add",
---       description = "Adds two integers.",
---       call = function(args: Add, _: McpServer.Call): (Mcp.ToolResult) | (nil, Failure)
---         return Mcp.result({ tostring(args.a + args.b) })
---       end,
---     })
function McpServer.tool<A is Some>(args: Shape.Typed<A>, spec: McpServer.TypedTool<A, Mcp.ToolResult>): McpServer.ToolSpec
  -- Not a tail call, which would leave no frame for the level [`tool_of`] raises at.
  local made = tool_of(args, spec, function(answered: Mcp.ToolResult): Mcp.ToolResult
    return answered
  end)
  return made
end

--- Like [`McpServer.tool`], for a tool whose result is also a record. The handler returns the record, the client
--- receives it via [`Mcp.structured`], and `outputSchema` comes from [`JsonSchema.of`] on `gives`.
function McpServer.structured_tool<A is Some, R is Some>(args: Shape.Typed<A>, gives: Shape.Typed<R>,
                                                         spec: McpServer.TypedTool<A, R>): McpServer.ToolSpec
  local made = tool_of(args, spec, function(answered: R): Mcp.ToolResult
    -- The record's own check marks its lists, so that an empty one is sent as `[]`. What it refuses is the server's fault.
    local fits, unfit = gives:into(answered)
    if fits == nil then error("its result: " .. tostring(unfit), 0) end
    local object, why = Json.to_object(fits)
    if object == nil then error("its result: " .. tostring(why), 0) end
    return Mcp.structured(object)
  end, assert(JsonSchema.of(gives)))
  return made
end

--- The most bytes of a failed call's stderr the client is sent; the rest is cut.
local SAID_LIMIT <const> = 16 * 1024

--- `text` cut to [`SAID_LIMIT`] bytes on a character's boundary, saying so where it is cut.
local function capped(text: string): string
  if #text <= SAID_LIMIT then return text end
  local cut = SAID_LIMIT
  while cut > 0 and utf8.len(text:sub(1, cut)) == nil do cut = cut - 1 end
  return text:sub(1, cut) .. "\n(cut at " .. String.counted(SAID_LIMIT, "byte") .. ")"
end

--- Returns a tool that runs `spec.argv` under `spec.policy` with [`Child.run`] on each call. The program reaches only
--- what `spec.policy` grants and nothing of the server's.
---
--- Arguments go to the program's stdin as a JSON object, and stdout is the result text. An exit status other than 0
--- returns a result with `isError`, using the first 16 KiB of stderr (or stdout if stderr is empty). The client reads
--- that output, so the program must not print anything it would not show the client.
---
--- A call also returns an error result if it runs past `timeout_ns`, sends invalid UTF-8, or exceeds `concurrency`
--- active calls. It also returns an error result if it writes more than `output_limit` to stdout or stderr. Each
--- stream has its own limit, so a call holds up to twice `output_limit`.
---
--- A call raises if the program fails to start or if the server is told to stop while the program runs. The client
--- learns that the server failed, and [`McpServer.Spec.on_error`] receives the cause.
---
--- The program receives nothing about the request beyond its arguments, not the client or HTTP request headers (where
--- a token is). From the server's environment, it receives only what the policy's `env` grants pass on.
---
--- Merges `spec.policy` once with [`Sandbox.union`]. Raises if:
---
--- - [`Sandbox.union`] refuses the policy
--- - a grant or `cwd` is not absolute
--- - `cwd` has a `..` step
--- - `argv` or `cwd` has a NUL byte
--- - `argv` is empty
--- - a limit is below 1
---
---     local tool = McpServer.command{
---       tool = { name = "word_count", inputSchema = Mcp.object_schema({ path = { type = "string" } }) },
---       argv = { "/usr/bin/wc", "-w" },
---       policy = { grants = { { profile = "system" } } },
---     }
function McpServer.command(spec: McpServer.CommandSpec): McpServer.ToolSpec
  local name = spec.tool.name
  local argv: mut {string} = {}
  for _, word in ipairs(spec.argv) do
    argv[#argv + 1] = word
  end
  if argv[1] == nil or argv[1] == "" then
    refuse("command: " .. name .. ": argv names no program")
  end
  for _, word in ipairs(argv) do
    if word:find("\0", 1, true) ~= nil then
      refuse("command: " .. name .. ": a word of argv holds a NUL byte")
    end
  end
  -- Merged now, and so copied: what runs is the policy as it was given, and its profiles' paths as they are now.
  local merged, why = Sandbox.union(spec.policy)
  if merged == nil then refuse("command: " .. name .. ": " .. tostring(why)) end
  local verdict = Sandbox.check(merged)
  if not verdict.ok then refuse("command: " .. name .. ": " .. verdict.why) end
  for _, grant in ipairs(Sandbox.paths(merged)) do
    if grant.path:sub(1, 1) ~= "/" then
      refuse("command: " .. name .. ": grant " .. grant.path .. " is relative: a call would read it from the " ..
          "server's directory as it is then")
    end
  end
  local cwd = spec.cwd
  if cwd ~= nil and cwd:sub(1, 1) ~= "/" then
    refuse("command: " .. name .. ": cwd " .. cwd .. " is relative")
  end
  if cwd ~= nil and (cwd:find("\0", 1, true) ~= nil or ("/" .. cwd .. "/"):find("/../", 1, true) ~= nil) then
    refuse("command: " .. name .. ": cwd must name its directory with no NUL byte and no .. step")
  end
  local timeout_ns = spec.timeout_ns or Clock.seconds(60)
  local limit = spec.output_limit or (1024 * 1024)
  local most = spec.concurrency or 4
  if timeout_ns < 1 or limit < 1 or most < 1 then
    refuse("command: " .. name .. ": a limit must be at least 1")
  end
  local running: CallCount = { count = 0 }
  return {
    tool = spec.tool,
    call = function(arguments: {string: Json.Value}, _: McpServer.Call): (Mcp.ToolResult) | (nil, Failure)
      local input, bad = Json.encode(arguments)
      if input == nil then return nil, bad end
      if running.count >= most then
        return Mcp.result({ "the tool is running " .. String.counted(most, "call") .. " already: try again" }, { failed = true })
      end
      running.count = running.count + 1
      local _slot <close>: Slot = { running = running }
      local ran, trouble = Child.run(argv, { policy = merged, cwd = cwd, input = input, stdout = "capture",
        stderr = "capture", capture_limit = limit, timeout_ns = timeout_ns })
      -- The failure reason (a refused start, or the server stopping while waiting) includes host paths and the
      -- policy's shape. Report it to the server, not the client.
      if ran == nil then
        error("command: " .. name .. ": the program did not start, or did not run to its end: " .. tostring(trouble), 0)
      end
      if ran.timed_out then
        return Mcp.result({ "the tool timed out" }, { failed = true })
      end
      if ran.truncated then
        return Mcp.result({ "the tool printed more than " .. String.counted(limit, "byte") }, { failed = true })
      end
      local out, err = ran.stdout or "", ran.stderr or ""
      -- Only the stream the client is sent must be text.
      if ran.ok then
        if utf8.len(out) == nil then
          return Mcp.result({ "the tool printed bytes that are not UTF-8 text" }, { failed = true })
        end
        return Mcp.result({ out })
      end
      local said = if err ~= "" then err elseif out ~= "" then out else
        (if ran.code ~= nil then "the tool exited " .. tostring(ran.code) else
          "the tool was ended by signal " .. tostring(ran.signal) end) end
      if utf8.len(said) == nil then
        return Mcp.result({ "the tool failed and printed bytes that are not UTF-8 text" }, { failed = true })
      end
      return Mcp.result({ capped(said) }, { failed = true })
    end,
  }
end

--- The scopes a token's claims grant: `scope`, a space-separated string, or `scp`, an array of strings.
local function scopes_of(claims: {string: Json.Value}): {string}
  local out: mut {string} = {}
  local scope = claims["scope"]
  if scope is string then
    for each in scope:gmatch("%S+") do
      out[#out + 1] = each
    end
    return out
  end
  for _, each in ipairs(Json.array_of(claims["scp"]) or {}) do
    if each is string then out[#out + 1] = each end
  end
  return out
end

--- Returns an [`OAuth.verify`] for RFC 9068 JWT access tokens. A valid token is signed by one of `spec.keys` and has
--- `typ` "at+jwt", `iss` equal to `spec.issuer`, and `aud` holding the endpoint's resource. It must also have a `sub`
--- and an `exp`, and be within its time: not expired, and not before its `nbf` or `iat` if it has them. The grant holds
--- `iss`, `sub`, `exp`, and the scopes from `scope` or `scp`. Raises if `spec.keys` is empty.
---
---     local keys = assert(Jose.keys(jwks))
---     local verify = McpServer.jwt{ issuer = "https://auth.example.com", keys = keys }
function McpServer.jwt(spec: McpServer.JwtSpec): function(token: string, resource: string): (McpServer.Grant) | (nil, Failure)
  if #spec.keys < 1 then error("mcp: jwt: spec.keys is empty", 2) end
  local typ = spec.typ or "at+jwt"
  return function(token: string, resource: string): (McpServer.Grant) | (nil, Failure)
    local claims, why = Jose.verify_jwt(token, spec.keys, { issuer = spec.issuer, audience = resource,
      leeway_seconds = spec.leeway_seconds, require_exp = true, typ = typ })
    if claims == nil then return nil, why end
    return { issuer = claims.iss, subject = claims.sub, scopes = scopes_of(claims.claims), expires = claims.exp }
  end
end

--- Returns true for every request. Use it as `authorize` for a loopback server where every caller may use every tool,
--- or behind a proxy that authorizes.
function McpServer.anyone(_: HttpServer.Request): boolean
  return true
end

return McpServer
