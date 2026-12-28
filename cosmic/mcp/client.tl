--- A Model Context Protocol client ([`cosmic.mcp`], revision 2026-07-28). It lists and calls a server's tools, reads
--- its resources and gets its prompts over stdio ([`McpClient.spawn`], [`McpClient.stdio`]) or Streamable HTTP
--- ([`McpClient.http`]).
---
---     local Child = require("cosmic.child")
---     local McpClient = require("cosmic.mcp.client")
---
---     local session = assert(McpClient.spawn({ "./adder" }, { timeout_ns = Child.FOREVER }))
---     for _, tool in ipairs(assert(session:tools())) do print(tool.name) end
---     local said = assert(session:call("add", { a = 1, b = 2 }))
---     print(assert(said.content[1]).text)
---     assert(session:close())
---
--- The protocol is stateless, so there is no handshake. Each request carries the protocol version and the client's
--- capabilities, and a session is only where requests go. A server that speaks another revision responds to the first
--- request with the versions it speaks, which the failure lists.
---
--- Every fallible call returns its value, or nil and a [`Failure`]. `code` holds the JSON-RPC code when the server
--- refuses the request ([`Mcp.METHOD_NOT_FOUND`], [`Mcp.UNSUPPORTED_VERSION`]). `code` is nil when the request gets
--- no response, such as a closed pipe, a refused connection or a timeout. Such a failure keeps the transport's kind
--- and errno: "timeout" when a request exceeds `timeout_ns`, "cancelled" when its task is cancelled, and "system"
--- with the errno when a pipe or socket fails.
---
--- A tool's result, a resource's text and a prompt come from the server and go to a model. Treat them as untrusted
--- input, along with tool descriptions and annotations. A server started with [`McpClient.spawn`] runs with this
--- program's rights unless `opts.policy` restricts it ([`cosmic.sandbox`]). Start any server you did not write under
--- a policy that grants only what it needs.
--- @public

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local JsonSchema = require("cosmic.jsonschema")
local Mcp = require("cosmic.mcp")
local McpJson = require("cosmic.mcp.json")
local McpOAuth = require("cosmic.mcp.oauth")
local Net = require("cosmic.net")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Url = require("cosmic.url")
local Sse = require("cosmic.http.sse")
local wire = require("cosmic.mcp.wire")

local record McpClient
  --- What [`McpClient.http`] takes.
  record HttpOptions
    --- How long one request may take, as [`Http.Options.timeout_ns`].
    timeout_ns: integer
    --- Headers sent with each request, such as `Authorization`. The protocol's own headers are set by the client and
    --- cannot be given. Over plain `http://`, headers go only to a loopback host.
    headers?: {string: string}
    --- How this client names itself (`cosmic`).
    info?: Mcp.Implementation
    --- Asks the person, as [`Options.elicit`] says.
    elicit?: Elicit
    --- If set, a 401 or 403 response triggers sign-in, refresh or step-up as [`cosmic.mcp.oauth`] describes, and
    --- retries the request once after a 401 and once after a 403. `headers` cannot include `Authorization`, and the
    --- URL must use https or http on a loopback address.
    oauth?: McpOAuth.Options
  end

  --- Asks the person what a server's `elicitation/create` requests and returns their response. Show `message` with a
  --- form for `requestedSchema`'s fields, or show `message` with `url` as a link the person chooses to open (never
  --- open it for them). Treat the server's request as untrusted: show which server is asking and let the person
  --- decline.
  type Elicit = function(elicitation: Mcp.Elicitation): (Mcp.Elicited) | (nil, Failure)

  --- What [`McpClient.stdio`] and [`McpClient.spawn`] take.
  record Options
    --- How this client names itself (`cosmic`).
    info?: Mcp.Implementation
    --- If set, the client declares that the server may ask for input in a form or at a URL. When the server asks for
    --- input during a tool call, prompt get or resource read, the client calls `elicit` and retries the request with
    --- each reply. If `elicit` returns a failure, the call fails. If `elicit` is nil, a server request for input
    --- fails the call.
    elicit?: Elicit
  end

  --- How one call of a tool goes.
  record CallOptions
    --- Called with each progress notice in order. Setting this asks the server for progress updates with a
    --- `progressToken`, though a server may send none. Over HTTP, the response arrives as an event stream and is read
    --- as it arrives.
    on_progress?: function(progress: Mcp.Progress)
  end

  --- Changes to subscribe to in [`Session.listen`]. `on_ack` receives what the server agreed to in the same shape.
  record Subscription
    --- That the server's list of tools changed.
    tools?: boolean
    --- That its list of prompts changed.
    prompts?: boolean
    --- That its list of resources, or of their families, changed.
    resources?: boolean
    --- The URIs of resources to watch for updates.
    uris?: {string}
  end

  --- What a notice of a subscription tells of: that the list of
  --- `tools`, `prompts` or `resources` changed, or that a resource was
  --- `updated`.
  enum NoticeKind
    "tools"
    "prompts"
    "resources"
    "updated"
  end

  --- One notice of a subscription.
  record Notice
    --- What changed.
    kind: NoticeKind
    --- The resource that changed, for `updated`.
    uri?: string
  end

  --- Where a client's requests go. Each call sends one request (or one per page for a list) and reads its response
  --- before returning. Multiple tasks in one run may call a session at once. Over stdio, each request waits for its
  --- own response. Over HTTP, each is its own POST. Over stdio, if a request's write fails or its task is killed
  --- mid-write, every later request fails because a partial line may have been sent.
  interface Session
    --- Returns what the server is: the versions it speaks, what it can do and how it names itself.
    discover: function(Session): (Mcp.Discovery) | (nil, Failure)
    --- Returns every tool the server offers, page after page. Over HTTP, tools whose schema names an `x-mcp-header`
    --- the transport refuses are omitted, as the protocol requires. The list is cached for the server's `ttlMs` (the
    --- minimum across pages), up to one day. If the server gives no `ttlMs` or 0, the client fetches it each time. A
    --- `notifications/tools/list_changed` received by [`Session.listen`] clears the cache at once. Because the
    --- session is one connection, lists of either `cacheScope` are cached. Each call returns the cached list
    --- directly, so do not modify it. This list and the ones below fail past 10,000 items, 1,000 pages or 8 MiB.
    tools: function(Session): ({Mcp.Tool}) | (nil, Failure)
    --- Calls the tool `name` with `arguments`, as `opts` specifies. A tool that runs and fails returns a result with
    --- `isError`. A call the server refuses returns a failure. If [`cosmic.mcp.client.Session.tools`] listed the tool
    --- with an `outputSchema` this client can check, a non-error result whose `structuredContent` does not match the
    --- schema also fails. Cancelling the calling task cancels the call. Over stdio, the session sends
    --- `notifications/cancelled`. Over HTTP, the request's connection closes, which the server treats as
    --- cancellation.
    call: function(Session, name: string, arguments?: {string: Json.Value}, opts?: CallOptions): (Mcp.ToolResult) | (nil, Failure)
    --- Returns every resource the server lists.
    resources: function(Session): ({Mcp.Resource}) | (nil, Failure)
    --- Returns every family of resources the server lists.
    templates: function(Session): ({Mcp.ResourceTemplate}) | (nil, Failure)
    --- Returns what the resource `uri` holds.
    read: function(Session, uri: string): ({Mcp.ResourceContents}) | (nil, Failure)
    --- Returns every prompt the server offers.
    prompts: function(Session): ({Mcp.Prompt}) | (nil, Failure)
    --- Returns the prompt `name`, filled in from `arguments`.
    prompt: function(Session, name: string, arguments?: {string: string}): (Mcp.PromptResult) | (nil, Failure)
    --- Returns values for one prompt argument or resource template variable that match what `asked` specifies so far:
    --- `{ prompt = "review", argument = "language", value = "py" }`.
    complete: function(Session, asked: Mcp.Completing): (Mcp.Completion) | (nil, Failure)
    --- Subscribes to the changes `wanted` lists. Calls `on_ack` once first with what the server agreed to (the server
    --- omits what it cannot report), then calls `on_notice` for each notice as it arrives. The request has no time
    --- limit. It returns true when the server ends the subscription, or nil and a Failure of kind "cancelled" when
    --- its task is cancelled. Over stdio, other tasks may call the session while this runs. A notice says only what
    --- changed. List or read again to see the new state.
    listen: function(Session, wanted: Subscription, on_notice: function(Notice),
                     on_ack?: function(agreed: Subscription)): (true) | (nil, Failure)
    --- Ends the session. Over stdio, closes the server's stdin and waits for a spawned server to exit. Over HTTP,
    --- does nothing more. Safe to call more than once.
    close: function(Session): (true) | (nil, Failure)
  end
end

--- Maximum pages the client reads for one list, so a server that returns a cursor forever fails the list.
local MAX_PAGES <const> = 1000

--- Maximum items the client holds for one list, bounding memory across pages.
local MAX_ITEMS <const> = 10000

--- Maximum total bytes across all pages of one list (twice the longest message). Without this limit, held pages could
--- reach [`MAX_PAGES`] times the message limit.
local MAX_LIST_BYTES <const> = 2 * Mcp.MAX_MESSAGE_BYTES

local META_VERSION <const> = "io.modelcontextprotocol/protocolVersion"
local META_CAPABILITIES <const> = "io.modelcontextprotocol/clientCapabilities"
local META_CLIENT <const> = "io.modelcontextprotocol/clientInfo"

local DEFAULT_INFO <const>: Mcp.Implementation = { name = "cosmic", version = "1" }

--- One request as a transport sends it.
local record Request
  id: string
  method: string
  params: {string: Json.Value}
  --- What `Mcp-Name` carries, for a method that names one.
  name?: string
  --- The `Mcp-Param-` headers, name to value, before encoding.
  mirrored?: {string: string}
  --- Given each notice of progress whose token is the request's id.
  on_progress?: function(Mcp.Progress)
  --- Last progress value reported. Non-increasing updates are ignored.
  mut last_progress?: number
  --- Given each notice of the subscription whose id is the request's: a `subscriptions/listen`.
  on_notice?: function(wire.Message)
  --- Whether the request runs until it is ended, with no time limit: a `subscriptions/listen` over HTTP.
  forever: boolean
end

--- What a request takes beside its method and fields.
local record Asking
  name?: string
  mirrored?: {string: string}
  on_progress?: function(Mcp.Progress)
  on_notice?: function(wire.Message)
  forever?: boolean
  --- Whether the server may respond that it needs input: a tool call, a prompt's get, a resource's read.
  may_ask?: boolean
end

--- Sends one request and returns its response, which holds a result,
--- or nil and why.
local type Send = function(Request): (wire.Message) | (nil, Failure)

--- The state of a session.
local record State
  send: Send
  info: Mcp.Implementation
  --- Whether the transport is HTTP, which mirrors arguments into headers.
  http: boolean
  mut next_id: integer
  --- What each tool listed mirrors into headers, by its name.
  mut mirrors: {string: {Mcp.Mirror}}
  --- The `outputSchema` of each tool listed with one this client can check, compiled, by its name.
  mut outputs: {string: JsonSchema.Schema}
  --- The tools last listed, kept until `kept_until` ([`Clock.monotonic_ns`]) as the server's `ttlMs` said; nil for
  --- none kept.
  mut kept_tools?: {Mcp.Tool}
  mut kept_until: integer
  --- Counts tool list requests and list_changed notices. A list is cached only if no newer list request was made and
  --- no notice arrived while it was in flight, so an older list never replaces a newer one.
  mut listing: integer
  --- Ends the transport.
  finish: function(): (true) | (nil, Failure)
  mut closed: boolean
  elicit?: McpClient.Elicit
end

--- Maximum rounds a request retries for input, so a server that asks forever fails the call.
local MAX_ROUNDS <const> = 10

--- Returns a Failure for a server's error response. A server on cosmic.mcp may already prefix the message with
--- `mcp: `.
local function refused(err: wire.Error): Failure
  local message = if err.message:sub(1, 5) == "mcp: " then err.message else "mcp: " .. err.message end
  if err.code == Mcp.UNSUPPORTED_VERSION then
    message = message .. " (this client speaks " .. Mcp.VERSION .. ")"
  end
  return Failure.coded(message, err.code)
end

--- Returns request params combining `fields` with the `_meta` every request carries.
local function params_of(self: State, fields: {string: Json.Value}, token?: integer): {string: Json.Value}
  local out: mut {string: Json.Value} = {}
  for k, v in pairs(fields) do
    out[k] = v
  end
  local capabilities: mut {string: Json.Value} = {}
  if self.elicit ~= nil then
    local form: {string: Json.Value} = {}
    local url: {string: Json.Value} = {}
    capabilities["elicitation"] = { form = form, url = url }
  end
  local meta: mut {string: Json.Value} = {
    [META_VERSION] = Mcp.VERSION,
    [META_CLIENT] = McpJson.implementation(self.info),
    [META_CAPABILITIES] = capabilities,
  }
  if token ~= nil then meta["progressToken"] = token end
  out["_meta"] = meta
  return out
end

--- Sends `method` with `fields`, and returns the result once it is a
--- final one.
--- What the session's `elicit` returns for each request of `needs`, by key; or why there are none.
local function answers(self: State, method: string, needs: wire.Needs): ({string: Json.Value}) | (nil, Failure)
  local out: mut {string: Json.Value} = {}
  for key, request in pairs(needs.requests) do
    local elicit = self.elicit
    if request.method ~= "elicitation/create" or elicit == nil then
      return nil, Failure.new("mcp: " .. method .. ": the server asks for " .. request.method ..
          ", which this client does not give")
    end
    local elicitation, bad = wire.elicitation_of(request.params)
    if elicitation == nil then return nil, bad end
    local answer, why = elicit(elicitation)
    if answer == nil then return nil, why end
    out[key] = wire.elicited(answer)
  end
  return out
end

--- Sends `method` with `fields` and returns the final result. If the server needs input, `elicit` supplies it and the
--- client sends a new request with the replies and the server's state.
local function ask(self: State, method: string, fields: {string: Json.Value}, opts?: Asking): (wire.Message) | (nil, Failure)
  if self.closed then return nil, Failure.new("mcp: the session is closed") end
  local o: Asking = opts or {}
  local sent: {string: Json.Value} = fields
  for _ = 1, MAX_ROUNDS do
    self.next_id = self.next_id + 1
    -- The request's id is its progress token: unique among the requests in flight, as the token must be.
    local token = if o.on_progress ~= nil then self.next_id else nil end
    local req: Request = { id = tostring(self.next_id), method = method, params = params_of(self, sent, token),
      name = o.name, mirrored = o.mirrored, on_progress = o.on_progress, on_notice = o.on_notice,
      forever = o.forever == true }
    local response, why = self.send(req)
    if response == nil then return nil, why end
    if not (o.may_ask == true and self.elicit ~= nil and wire.needs_input(response.result)) then
      local complete, kind = wire.complete(response.result)
      if not complete then return nil, kind end
      return response
    end
    local needs, bad = wire.needs_of(response.result)
    if needs == nil then return nil, bad end
    local given, failed = answers(self, method, needs)
    if given == nil then return nil, failed end
    -- The retry combines the first request and the replies, forwarding the state as received when present.
    local again: mut {string: Json.Value} = {}
    for k, v in pairs(fields) do
      again[k] = v
    end
    if next(given) ~= nil then again["inputResponses"] = given end
    local state = needs.state
    if state ~= nil then again["requestState"] = state end
    sent = again
  end
  return nil, Failure.new("mcp: " .. method .. ": the server asked for input more than " ..
      String.counted(MAX_ROUNDS, "time"))
end

--- The result of `each` for one page of `method`: the next page's cursor (nil on the last page), or why the page
--- failed.
local record Step
  --- The next page's cursor, nil at the last.
  next?: string
  --- Why the page was refused.
  failure?: Failure
end

local function follow(self: State, method: string, each: function(result: any): Step): (true) | (nil, Failure)
  local cursor: string? = nil
  local seen: mut {string: boolean} = {}
  local bytes = 0
  for _ = 1, MAX_PAGES do
    local fields: mut {string: Json.Value} = {}
    if cursor ~= nil then fields["cursor"] = cursor end
    local response, why = ask(self, method, fields)
    if response == nil then return nil, why end
    bytes = bytes + response.bytes
    if bytes > MAX_LIST_BYTES then
      return nil, Failure.new("mcp: " .. method .. " returned more than " .. String.counted(MAX_LIST_BYTES, "byte"))
    end
    local step = each(response.result)
    local failure, following = step.failure, step.next
    if failure ~= nil then return nil, failure end
    if following == nil then return true end
    if seen[following] == true then
      return nil, Failure.new("mcp: " .. method .. " returned the cursor " .. Json.quote(following) .. " twice")
    end
    seen[following] = true
    cursor = following
  end
  return nil, Failure.new("mcp: " .. method .. " returned more than " .. String.counted(MAX_PAGES, "page"))
end

--- Returns a step for a complete page, with `cursor` for the next page or nil on the last.
local function next_of(cursor?: string): Step
  return { next = cursor }
end

--- Returns a failure for a `method` list that exceeds [`MAX_ITEMS`] items.
local function too_many(method: string): Failure
  return Failure.new("mcp: " .. method .. " returned more than " .. String.counted(MAX_ITEMS, "item"))
end

--- Returns a step for a page refused with `why`.
local function stopped(why: Failure): Step
  return { failure = why }
end

--- The longest a list is kept, whatever a server says: a day.
local MAX_TTL_MS <const> = 24 * 60 * 60 * 1000

--- Returns the `ttlMs` from `result` in milliseconds, capped at [`MAX_TTL_MS`]. Returns 0 if `ttlMs` is missing or
--- not a non-negative integer.
local function ttl_of(result: any): integer
  local fields, _ = Json.to_object(result)
  local ttl = if fields ~= nil then math.tointeger(fields["ttlMs"]) else nil end
  if ttl == nil or ttl < 0 then return 0 end
  return math.min(ttl, MAX_TTL_MS)
end

local function tools(self: State, fresh_only?: boolean): ({Mcp.Tool}) | (nil, Failure)
  local kept = self.kept_tools
  if kept ~= nil and not self.closed and fresh_only ~= true and Clock.monotonic_ns() < self.kept_until then
    return kept
  end
  self.kept_tools = nil
  self.listing = self.listing + 1
  local mine = self.listing
  local ttl: integer? = nil
  local out: mut {Mcp.Tool} = {}
  local fresh: mut {string: {Mcp.Mirror}} = {}
  local outputs: mut {string: JsonSchema.Schema} = {}
  local asked = Clock.monotonic_ns()
  local ok, why = follow(self, "tools/list", function(result: any): Step
    local page, bad = wire.tools(result)
    if page == nil then return stopped(bad) end
    local page_ttl, least = ttl_of(result), ttl
    if least == nil or page_ttl < least then ttl = page_ttl end
    for _, raw in ipairs(page.tools) do
      local tool, wrong = wire.tool_of(raw)
      if tool == nil then return stopped(wrong) end
      local mirrors, _ = Mcp.mirrors(tool.inputSchema)
      -- Over HTTP a tool whose headers cannot be sent is left out, as
      -- the protocol says; over stdio there are no headers to send.
      if mirrors ~= nil then fresh[tool.name] = mirrors end
      -- A schema that uses what cosmic.jsonschema does not check is left unchecked rather than refused, because the
      -- server defines the tool.
      local promised = tool.outputSchema
      if promised ~= nil then
        local schema, _ = JsonSchema.compile(promised)
        if schema ~= nil then outputs[tool.name] = schema end
      end
      if mirrors ~= nil or not self.http then out[#out + 1] = tool end
    end
    if #out > MAX_ITEMS then return stopped(too_many("tools/list")) end
    return next_of(page.nextCursor)
  end)
  if not ok then return nil, why end
  -- A newer list request or a list_changed notice arrived while this one was in flight. Return these tools without
  -- updating cached state.
  if self.listing ~= mine then return out end
  -- Replace the tool headers with the current list so removed or changed tools do not send stale headers.
  self.mirrors = fresh
  self.outputs = outputs
  -- Measure the TTL from when the request started, so a slow response is not cached past the server's limit.
  local keep_ms = ttl or 0
  if keep_ms > 0 then
    self.kept_tools, self.kept_until = out, asked + Clock.ms(keep_ms)
  end
  return out
end

--- Validates `answer` as a result of tool `name`. Fails if `answer` is not a tool result, or if it is a non-error
--- result whose `structuredContent` does not match the tool's listed `outputSchema`.
local function checked(self: State, name: string, answer: any): (Mcp.ToolResult) | (nil, Failure)
  local r, why = wire.tool_result_of(answer)
  if r == nil then return nil, why end
  local schema = self.outputs[name]
  if schema == nil or r.isError == true then return r end
  local structured = r.structuredContent
  if structured == nil then
    return nil, Failure.new("mcp: tool " .. Json.quote(name) .. " returned no structuredContent, though it has an outputSchema")
  end
  local fits, unfit = schema:check(structured)
  if not fits then
    return nil, Failure.new("mcp: tool " .. Json.quote(name) .. " returned structuredContent that does not hold to its outputSchema: " .. tostring(unfit))
  end
  return r
end

local function call(self: State, name: string, arguments?: {string: Json.Value},
                    opts?: McpClient.CallOptions): (Mcp.ToolResult) | (nil, Failure)
  local on_progress = if opts ~= nil then opts.on_progress else nil end
  local args: {string: Json.Value} = arguments or {}
  local fields: {string: Json.Value} = { name = name, arguments = args }
  local function mirrored(): ({string: string}) | (nil, Failure)
    local headers: mut {string: string} = {}
    for _, m in ipairs(self.mirrors[name] or {}) do
      local value, why = Mcp.mirror_value(args, m.path)
      if value == nil then return nil, why end
      if value is string then headers[m.header] = value end
    end
    return headers
  end
  local headers, why = mirrored()
  if headers == nil then return nil, why end
  local response, failed = ask(self, "tools/call", fields, { name = name, mirrored = headers, on_progress = on_progress, may_ask = true })
  if response ~= nil then return checked(self, name, response.result) end
  if not (self.http and failed.code == Mcp.HEADER_MISMATCH) then return nil, failed end
  -- The tool's schema may have changed since it was listed. Fetch a fresh list and send its current headers.
  local listed, lwhy = tools(self, true)
  if listed == nil then return nil, lwhy end
  local again, awhy = mirrored()
  if again == nil then return nil, awhy end
  local retried, rwhy = ask(self, "tools/call", fields, { name = name, mirrored = again, on_progress = on_progress, may_ask = true })
  if retried == nil then return nil, rwhy end
  return checked(self, name, retried.result)
end

local function resources(self: State): ({Mcp.Resource}) | (nil, Failure)
  local out: mut {Mcp.Resource} = {}
  local ok, why = follow(self, "resources/list", function(result: any): Step
    local page, bad = wire.resources(result)
    if page == nil then return stopped(bad) end
    for _, r in ipairs(page.resources) do
      out[#out + 1] = r
    end
    if #out > MAX_ITEMS then return stopped(too_many("resources/list")) end
    return next_of(page.nextCursor)
  end)
  if not ok then return nil, why end
  return out
end

local function templates(self: State): ({Mcp.ResourceTemplate}) | (nil, Failure)
  local out: mut {Mcp.ResourceTemplate} = {}
  local ok, why = follow(self, "resources/templates/list", function(result: any): Step
    local page, bad = wire.templates(result)
    if page == nil then return stopped(bad) end
    for _, t in ipairs(page.resourceTemplates) do
      out[#out + 1] = t
    end
    if #out > MAX_ITEMS then return stopped(too_many("resources/templates/list")) end
    return next_of(page.nextCursor)
  end)
  if not ok then return nil, why end
  return out
end

local function prompts(self: State): ({Mcp.Prompt}) | (nil, Failure)
  local out: mut {Mcp.Prompt} = {}
  local ok, why = follow(self, "prompts/list", function(result: any): Step
    local page, bad = wire.prompts(result)
    if page == nil then return stopped(bad) end
    for _, p in ipairs(page.prompts) do
      out[#out + 1] = p
    end
    if #out > MAX_ITEMS then return stopped(too_many("prompts/list")) end
    return next_of(page.nextCursor)
  end)
  if not ok then return nil, why end
  return out
end

local function read(self: State, uri: string): ({Mcp.ResourceContents}) | (nil, Failure)
  local response, why = ask(self, "resources/read", { uri = uri }, { name = uri, may_ask = true })
  if response == nil then return nil, why end
  return wire.read(response.result)
end

local function prompt(self: State, name: string, arguments?: {string: string}): (Mcp.PromptResult) | (nil, Failure)
  local args: mut {string: Json.Value} = {}
  for k, v in pairs(arguments or {}) do
    args[k] = v
  end
  local response, why = ask(self, "prompts/get", { name = name, arguments = args }, { name = name, may_ask = true })
  if response == nil then return nil, why end
  return wire.prompt_result_of(response.result)
end

local function complete(self: State, asked: Mcp.Completing): (Mcp.Completion) | (nil, Failure)
  local params, wrong = wire.completing(asked)
  if params == nil then return nil, wrong end
  local response, why = ask(self, "completion/complete", params)
  if response == nil then return nil, why end
  return wire.completion_of(response.result)
end

--- Returns the subscription the server agreed to in the acknowledgment `params`.
local function agreed_of(params: any): McpClient.Subscription
  local p, _ = Json.to_object(params)
  local n = if p ~= nil then Json.object_of(p["notifications"]) else nil end
  if n == nil then return {} end
  local uris: mut {string} = {}
  for _, uri in ipairs(Json.array_of(n["resourceSubscriptions"]) or {}) do
    if uri is string then uris[#uris + 1] = uri end
  end
  return { tools = n["toolsListChanged"] == true, prompts = n["promptsListChanged"] == true,
    resources = n["resourcesListChanged"] == true, uris = uris }
end

--- Maps each subscription notification `method` to its notice kind.
local NOTICE_KINDS <const>: {string: McpClient.NoticeKind} = {
  ["notifications/tools/list_changed"] = "tools",
  ["notifications/prompts/list_changed"] = "prompts",
  ["notifications/resources/list_changed"] = "resources",
  ["notifications/resources/updated"] = "updated",
}

local function listen(self: State, wanted: McpClient.Subscription, on_notice: function(McpClient.Notice),
                      on_ack?: function(McpClient.Subscription)): (true) | (nil, Failure)
  local asked: mut {string: Json.Value} = {}
  if wanted.tools == true then asked["toolsListChanged"] = true end
  if wanted.prompts == true then asked["promptsListChanged"] = true end
  if wanted.resources == true then asked["resourcesListChanged"] = true end
  local named: mut {string: boolean} = {}
  local uris = wanted.uris or {}
  for _, uri in ipairs(uris) do
    named[uri] = true
  end
  if #uris > 0 then asked["resourceSubscriptions"] = McpJson.strings(uris) end
  local acked = false
  local function heard_notice(message: wire.Message)
    local method = message.method or ""
    if method == "notifications/subscriptions/acknowledged" then
      if acked then return end
      acked = true
      if on_ack ~= nil then on_ack(agreed_of(message.params)) end
      return
    end
    -- Ignore notices that arrive before the acknowledgment or were not requested.
    local kind = NOTICE_KINDS[method]
    if not acked or kind == nil then return end
    if kind == "updated" then
      local p, _ = Json.to_object(message.params)
      local uri = if p ~= nil then p["uri"] else nil end
      if uri is string and named[uri] == true then on_notice({ kind = kind, uri = uri }) end
    elseif (kind == "tools" and wanted.tools == true) or (kind == "prompts" and wanted.prompts == true) or
        (kind == "resources" and wanted.resources == true) then
      -- The tools kept are the old list now.
      if kind == "tools" then self.kept_tools, self.listing = nil, self.listing + 1 end
      on_notice({ kind = kind })
    end
  end
  local response, why = ask(self, "subscriptions/listen", { notifications = asked },
    { on_notice = heard_notice, forever = true })
  if response == nil then return nil, why end
  return true
end

local function discover(self: State): (Mcp.Discovery) | (nil, Failure)
  local response, why = ask(self, "server/discover", {})
  if response == nil then return nil, why end
  return wire.discovery(response.result)
end

--- A session over its state.
local class Running is McpClient.Session
  state: State

  function discover(self): (Mcp.Discovery) | (nil, Failure) return discover(self.state) end
  function tools(self): ({Mcp.Tool}) | (nil, Failure) return tools(self.state) end
  function call(self, name: string, arguments?: {string: Json.Value}, opts?: McpClient.CallOptions): (Mcp.ToolResult) | (nil, Failure)
    return call(self.state, name, arguments, opts)
  end
  function resources(self): ({Mcp.Resource}) | (nil, Failure) return resources(self.state) end
  function templates(self): ({Mcp.ResourceTemplate}) | (nil, Failure)
    return templates(self.state)
  end
  function read(self, uri: string): ({Mcp.ResourceContents}) | (nil, Failure)
    return read(self.state, uri)
  end
  function prompts(self): ({Mcp.Prompt}) | (nil, Failure) return prompts(self.state) end
  function listen(self, wanted: McpClient.Subscription, on_notice: function(McpClient.Notice),
                  on_ack?: function(McpClient.Subscription)): (true) | (nil, Failure)
    return listen(self.state, wanted, on_notice, on_ack)
  end
  function prompt(self, name: string, arguments?: {string: string}): (Mcp.PromptResult) | (nil, Failure)
    return prompt(self.state, name, arguments)
  end
  function complete(self, asked: Mcp.Completing): (Mcp.Completion) | (nil, Failure)
    return complete(self.state, asked)
  end
  function close(self): (true) | (nil, Failure)
    local s = self.state
    if s.closed then return true end
    s.closed = true
    return s.finish()
  end
end

local function session(send: Send, opts?: McpClient.Options, http: boolean,
                       finish: function(): (true) | (nil, Failure)): McpClient.Session
  local o: McpClient.Options = opts or {}
  local running: Running = {
    state = { send = send, info = o.info or DEFAULT_INFO, http = http, next_id = 0, mirrors = {}, outputs = {}, kept_until = 0, listing = 0, finish = finish,
      closed = false, elicit = o.elicit },
  }
  return running
end

--- Delivers `message` to `req` if it belongs to `req`: progress notices go to `on_progress`, and subscription notices
--- go to `on_notice`.
local function heard(req: Request, message: wire.Message)
  if message.method == nil or message.id ~= nil then return end
  local on_notice = req.on_notice
  if on_notice ~= nil and message.method ~= "notifications/progress" then
    if wire.subscription_id(message.params) == req.id then on_notice(message) end
    return
  end
  local on_progress = req.on_progress
  if on_progress == nil or message.method ~= "notifications/progress" then return end
  local progress, token = wire.progress_of(message.params)
  if progress == nil or token ~= req.id then return end
  local last = req.last_progress
  if last ~= nil and progress.progress <= last then return end
  req.last_progress = progress.progress
  on_progress(progress)
end

-- stdio.

--- Maximum queued notices per request. Exceeding this limit fails the request when the server sends notices faster
--- than the caller consumes them.
local MAX_NOTICES <const> = 256

--- A request waiting for its response over stdio.
local record Waiter
  req: Request
  --- Woken when a response, notice, or failure arrives, or when it is this waiter's turn to read. Nil outside a task,
  --- where the caller reads directly.
  wake?: Poll.Notifier
  mut message?: wire.Message
  mut failure?: Failure
  --- Notices read by another task and queued in order for this waiter's task to deliver.
  notices: mut {wire.Message}
  --- True while this task is waiting on `wake`. Only a parked waiter is handed reading, because a notification sent
  --- while no task waits is lost.
  mut parked: boolean
  --- Error raised by a notice callback, re-raised after the request is cleaned up.
  mut raised?: any
end

--- One stdio connection to a server, shared by all tasks in the session. Each request waits for its own response. One
--- waiting task reads at a time, routes each message to its request, and hands reading to another waiter when done.
--- No task reads while no request is waiting, so a run with no request in flight ends.
local record Link
  lines: Stream.Lines
  writer: Stream.Writer
  waiting: mut {string: Waiter}
  --- True while a task is reading.
  mut reading: boolean
  --- The turn to write: a line is written whole, one at a time.
  output: Poll.Lock
  --- Why the link failed, for each request after.
  mut broken?: Failure
  --- Why writing stopped after a partial line write, which would corrupt any following line. Requests already sent
  --- still receive their responses.
  mut cut?: Failure
end

--- Calls `fn` shielded from cancellation when running in a task, and directly otherwise.
local function whole(fn: function())
  if Poll.in_task() then Poll.shielded(fn) else fn() end
end

--- Writes `text` as a complete line on `link`, serialized with other tasks and shielded from cancellation once
--- started. If the write fails, raises, or is killed, the line may be partial, so no further lines are written.
local function write_line(link: Link, text: string): (true) | (nil, Failure)
  local ok, cancel = link.output:acquire()
  if not ok then return nil, cancel end
  local _release <close> = Defer.new(function() link.output:release() end)
  -- An earlier line, or the one this waited for, may have been cut.
  local before = link.cut
  if before ~= nil then return nil, before end
  -- Default failure left in place if the writer raises or the task is killed.
  link.cut = Failure.new("mcp: a line to the server was cut off as it was written, so no line can follow it")
  whole(function()
    local wrote, why = link.writer:write(text .. "\n")
    link.cut = if wrote then nil else Failure.within(why, "mcp: writing to the server") end
  end)
  local cut = link.cut
  if cut ~= nil then return nil, cut end
  return true
end

--- Wakes `w`'s task if it is running in one.
local function woken(w: Waiter)
  local wake = w.wake
  if wake ~= nil then wake:notify_one() end
end

--- Gives `message` to the request it belongs to: a response, a notice of progress, a subscription's notice.
local function route(link: Link, message: wire.Message)
  local key: string? = nil
  if message.method == nil then
    key = message.id
  elseif message.id == nil and message.method == "notifications/progress" then
    local _, token = wire.progress_of(message.params)
    key = token
  elseif message.id == nil then
    key = wire.subscription_id(message.params)
  end
  if key == nil then return end
  local w = link.waiting[key]
  if w == nil then return end
  if message.method == nil then
    w.message = message
  elseif #w.notices >= MAX_NOTICES then
    w.failure = Failure.new("mcp: " .. w.req.method .. ": the server sent more than " ..
        String.counted(MAX_NOTICES, "notice") .. " before they were taken")
  else
    w.notices[#w.notices + 1] = message
  end
  woken(w)
end

--- Fails every request waiting on `link` with `why`, and each after.
local function break_link(link: Link, why: Failure)
  link.broken = why
  for _, w in pairs(link.waiting) do
    w.failure = why
    woken(w)
  end
end

--- Reads one message from `link` and routes it. Returns false if the read was cancelled (leaving the stream intact)
--- or if the link broke because the server closed output or sent an invalid message.
local function read_one(link: Link): boolean
  local line, trouble = link.lines:next()
  if line == nil then
    -- [`Stream.lines`] stays readable only after these two messages. Any other failure (such as a guard's signal)
    -- fails the stream permanently and breaks the link while keeping its failure kind.
    if trouble.message == Poll.CANCELLED or trouble.message == Poll.TIMEOUT then return false end
    break_link(link, Failure.within(trouble, "mcp: reading from the server"))
    return false
  end
  if line == false then
    break_link(link, Failure.new("mcp: the server closed its output"))
    return false
  end
  if line:find("%S") ~= nil then
    local message, bad = wire.message(line)
    if message == nil then
      break_link(link, Failure.new("mcp: the server wrote a line that is not a message: " .. bad.message))
      return false
    end
    route(link, message)
  end
  return true
end

--- Hands reading to a waiting request if no task is reading.
local function hand_on(link: Link)
  if link.reading then return end
  for _, w in pairs(link.waiting) do
    if w.parked then
      woken(w)
      return
    end
  end
end

--- Gives `w`'s request the notices held for it, in order.
local function give(w: Waiter)
  while #w.notices > 0 and w.raised == nil do
    local message = assert(table.remove(w.notices, 1))
    local ok, err = pcall(heard, w.req, message)
    if not ok then
      w.raised = err
      w.failure = Failure.new("mcp: " .. w.req.method .. ": a callback raised")
    end
  end
end

--- Whether `w` is done: its response or its failure is in.
local function done(w: Waiter): boolean
  return w.message ~= nil or w.failure ~= nil
end

--- Waits in a task for `w`'s response, reading for all requests when no other task is reading. Returns false if the
--- task is cancelled.
local function wait_in_task(link: Link, w: Waiter): boolean
  local wake = assert(w.wake)
  local reads = false
  -- A task killed as it reads leaves the reading to another.
  local _reading <close> = Defer.new(function()
    if reads then link.reading = false end
  end)
  while true do
    give(w)
    if done(w) then return true end
    if #w.notices == 0 then
      if not link.reading then
        link.reading, reads = true, true
        local ok = read_one(link)
        link.reading, reads = false, false
        if not ok and link.broken == nil then return false end
      else
        w.parked = true
        local ok, _ = wake:wait()
        w.parked = false
        if not ok then return false end
      end
    end
  end
end

--- Tells the server `req` is cancelled, as stdio has no stream of it to close.
local function cancelled(link: Link, req: Request)
  local note: {string: Json.Value} = { requestId = assert(math.tointeger(tonumber(req.id))), reason = "the caller cancelled" }
  whole(function()
    local _, _ = write_line(link, wire.notification("notifications/cancelled", note))
  end)
end

--- Sends `req` over `link` and returns its response, or why there is none.
local function link_send(link: Link, req: Request): (wire.Message) | (nil, Failure)
  local broken = link.broken
  if broken ~= nil then return nil, broken end
  local in_task = Poll.in_task()
  local wake: Poll.Notifier? = nil
  if in_task then wake = Poll.notifier() end
  local w: Waiter = { req = req, wake = wake, notices = {}, parked = false }
  link.waiting[req.id] = w
  -- Called as soon as the request finishes so a subsequent cancel notice cannot block other waiters. The deferred
  -- close runs it on other exit paths.
  local function put_away()
    if link.waiting[req.id] == nil then return end
    link.waiting[req.id] = nil
    hand_on(link)
  end
  local _away <close> = Defer.new(put_away)
  local wrote, wwhy = write_line(link, wire.request(req.id, req.method, req.params))
  if not wrote then return nil, wwhy end
  if in_task then
    local ok = wait_in_task(link, w)
    put_away()
    if not ok then
      cancelled(link, req)
      return nil, Failure.cancelled("mcp: " .. req.method .. " was cancelled")
    end
  else
    -- Outside a task nothing else runs: the caller reads until its response is in.
    while not done(w) do
      give(w)
      if not read_one(link) and not done(w) then
        w.failure = link.broken or Failure.new("mcp: reading from the server was cut off")
      end
    end
    give(w)
    put_away()
  end
  local failure = w.failure
  if failure ~= nil then
    -- Failed locally (for example, past MAX_NOTICES or a raised callback), so the server may still be running the
    -- request.
    if w.message == nil and link.broken == nil then cancelled(link, req) end
    local raised = w.raised
    if raised ~= nil then error(raised, 0) end
    return nil, failure
  end
  local message = assert(w.message)
  local err = message.error
  if err ~= nil then return nil, refused(err) end
  if message.result == nil then
    return nil, Failure.new("mcp: the server answered " .. req.method .. " with no result")
  end
  return message
end

--- Returns a [`Send`] for a stdio connection over `lines` and `writer`.
local function stdio_send(lines: Stream.Lines, writer: Stream.Writer): Send
  local link: Link = { lines = lines, writer = writer, waiting = {}, reading = false,
    output = Poll.lock("mcp: another line to the server is being written") }
  return function(req: Request): (wire.Message) | (nil, Failure)
    return link_send(link, req)
  end
end

--- Returns a session over a server's output (`reader`) and input (`writer`), with one message per line, such as a
--- child process or a socket. Closing the session closes `writer`, which signals the server to exit.
function McpClient.stdio(reader: Stream.Reader, writer: Stream.Writer, opts?: McpClient.Options): McpClient.Session
  local lines = Stream.lines(reader, Mcp.MAX_MESSAGE_BYTES)
  return session(stdio_send(lines, writer), opts, false,
    function(): (true) | (nil, Failure)
      local ok, why = writer:close()
      if not ok then return nil, Failure.within(why, "mcp") end
      return true
    end)
end

--- Starts the server `argv` via [`Child.start`] with `opts`, using its stdin and stdout for the session
--- ([`McpClient.stdio`]). `opts.stderr` sets stderr and may not be "stdout" or "stream". `opts.stdin`, `opts.stdout`,
--- and `opts.input` must be nil. `opts.policy` holds the server to a policy. Closing the session closes the server's
--- stdin and waits up to 5 seconds for it to exit before terminating it.
function McpClient.spawn(argv: {string}, opts: Child.Options, client_opts?: McpClient.Options): (McpClient.Session) | (nil, Failure)
  if opts.stdin ~= nil or opts.stdout ~= nil or opts.input ~= nil then
    error("mcp: spawn: opts.stdin, opts.stdout and opts.input are the session's; leave them nil", 2)
  end
  if opts.stderr == "stdout" or opts.stderr == "stream" then
    error("mcp: spawn: opts.stderr of \"stdout\" would mix with the session's messages, and one of \"stream\" has no " ..
        "reader: use \"inherit\", \"null\", \"capture\" or a descriptor", 2)
  end
  local given: Child.Options = { ...opts, stdin = "stream", stdout = "stream" }
  local handle, why = Child.start(argv, given)
  if handle == nil then
    return nil, Failure.within(why, "mcp: starting " .. (argv[1] or ""))
  end
  local reader, writer = handle.stdout_stream, handle.stdin_stream
  if reader == nil or writer == nil then return nil, Failure.new("mcp: the server has no pipes") end
  local lines = Stream.lines(reader, Mcp.MAX_MESSAGE_BYTES)
  return session(stdio_send(lines, writer), client_opts, false,
    function(): (true) | (nil, Failure)
      local _, _ = writer:close()
      local result, _ = handle:wait(5 * 1000000000)
      if result == nil then
        local closed, trouble = handle:close()
        if not closed then
          return nil, Failure.within(trouble, "mcp: ending the server")
        end
      end
      return true
    end)
end

-- Streamable HTTP.

--- The protocol's own headers, which `opts.headers` may not name.
local OWN_HEADERS <const>: {string: boolean} = {
  ["content-type"] = true, accept = true, ["mcp-protocol-version"] = true, ["mcp-method"] = true, ["mcp-name"] = true,
}

--- Returns the response to `id` from `messages`, each given as raw text. With `lenient`, invalid messages (such as
--- non-protocol server or proxy events) are skipped. Otherwise, an invalid message fails.
local function response_in(messages: {string}, id: string, lenient: boolean): (wire.Message | false) | (nil, Failure)
  for _, text in ipairs(messages) do
    local message, bad = wire.message(text)
    if message == nil then
      if not lenient then
        return nil, Failure.new("mcp: the server sent something that is not a message: " .. bad.message)
      end
    elseif message.method == nil and message.id == id then
      return message
    end
  end
  return false
end

--- Wraps transport failure `trouble` for `req`, preserving its kind and errno: "cancelled" if the task was cancelled,
--- or "timeout" if it timed out.
local function trouble_of(req: Request, trouble: Failure): Failure
  return Failure.within(trouble, "mcp: " .. req.method)
end

--- Reads the response to `req` from the event stream `response`, delivering each progress notice to `req`'s
--- `on_progress` as it arrives.
local function streamed_response(response: Http.Response, req: Request): (wire.Message | false) | (nil, Failure)
  local found: wire.Message | false = false
  local trouble: Failure? = nil
  local ok = Sse.read(function(): (string | false) | (nil, Failure)
    local chunk, why = response:read()
    if chunk == nil then
      trouble = why
      return nil, why
    end
    return chunk
  end, function(event: Sse.Received): (boolean) | (nil, Failure)
    local message, _ = wire.message(event.data)
    if message ~= nil then
      heard(req, message)
      if message.method == nil and message.id == req.id then
        found = message
        return false
      end
    end
    return true
  end, { max_bytes = Mcp.MAX_MESSAGE_BYTES })
  if ok == nil then
    local failed = trouble
    if failed ~= nil then return nil, trouble_of(req, failed) end
    return nil, Failure.new("mcp: " .. req.method .. ": an event is longer than a message may be")
  end
  return found
end

--- Returns the response message for `id` from `got`, or nil and a failure.
local function http_response(got: Http.Reply, id: string, method: string): (wire.Message) | (nil, Failure)
  local kind = Fields.media_type(got.headers["content-type"]).essence
  local messages: mut {string} = {}
  if kind == "text/event-stream" then
    for _, event in ipairs(Sse.events(got.body)) do
      messages[#messages + 1] = event.data
    end
  elseif kind == "application/json" then
    messages = { got.body }
  end
  local found, bad = response_in(messages, id, kind == "text/event-stream")
  -- A refusal's body may be empty or the server's own JSON. The status is more useful than reporting that the body is
  -- not a message.
  if found == nil and got.status // 100 == 2 then return nil, bad end
  if found is wire.Message then return found end
  if kind == "application/json" and got.status // 100 ~= 2 then
    -- An error with no id: one the server could not tie to the request.
    local message, _ = wire.message(got.body)
    if message ~= nil and message.error ~= nil then return message end
  end
  if got.status // 100 ~= 2 then
    return nil, Failure.new("mcp: " .. method .. ": HTTP " .. tostring(got.status))
  end
  return nil, Failure.new("mcp: " .. method .. ": the server returned no response to the request")
end

--- Returns a session for the MCP endpoint at `url`, sending one POST per request. Redirects are not followed, so a
--- redirect response fails with its status. `opts.headers` are sent with every request. Setting a header owned by the
--- protocol raises. Sending headers to a non-loopback `http://` URL also raises, because they would travel in the
--- clear and could expose a token.
function McpClient.http(url: string, opts: McpClient.HttpOptions): McpClient.Session
  local parts, unread = Url.parse(url)
  if next(opts.headers or {}) ~= nil and parts == nil and url:sub(1, 8):lower() ~= "https://" then
    error("mcp: http: opts.headers requires a valid URL: " .. tostring(unread), 2)
  end
  if parts ~= nil and parts.scheme == "http" and next(opts.headers or {}) ~= nil and not Net.loopback(parts.host) then
    error("mcp: http: opts.headers would go in the clear over http:// to " .. parts.host ..
        "; use an https:// URL, or a loopback host such as 127.0.0.1", 2)
  end
  for name in pairs(opts.headers or {}) do
    local lower = name:lower()
    if OWN_HEADERS[lower] == true or lower:sub(1, 10) == "mcp-param-" then
      error("mcp: http: opts.headers may not name " .. name .. ", which the protocol sets", 2)
    end
    if opts.oauth ~= nil and lower == "authorization" then
      error("mcp: http: opts.headers may not name Authorization with opts.oauth, which sets it", 2)
    end
  end
  local oauth = opts.oauth
  local auth = if oauth ~= nil then McpOAuth.new(url, oauth) else nil end
  -- `refusal` records the status and challenge from an auth refusal so `send` can sign in. Each request uses its own
  -- table so concurrent requests do not overwrite each other.
  local once = function(req: Request, refusal: mut {integer: string}): (wire.Message) | (nil, Failure)
    local headers: mut {string: string} = {}
    for k, v in pairs(opts.headers or {}) do
      headers[k] = v
    end
    if auth ~= nil then
      local authorization = auth.authorization()
      if authorization ~= nil then headers["Authorization"] = authorization end
    end
    headers["Content-Type"] = "application/json"
    headers["Accept"] = "application/json, text/event-stream"
    headers["MCP-Protocol-Version"] = Mcp.VERSION
    headers["Mcp-Method"] = req.method
    if req.name ~= nil then headers["Mcp-Name"] = Mcp.header_text(req.name) end
    for header, value in pairs(req.mirrored or {}) do
      headers["Mcp-Param-" .. header] = Mcp.header_text(value)
    end
    local body = wire.request(req.id, req.method, req.params)
    local got: Http.Reply
    local message: wire.Message
    local timeout_ns = if req.forever then Http.FOREVER else opts.timeout_ns end
    local opened, owhy = Http.open(url, { method = "POST", timeout_ns = timeout_ns, headers = headers,
      body = body, follow = false })
    if opened == nil then return nil, trouble_of(req, owhy) end
    local response <close> = opened
    if auth ~= nil and (response.status == 401 or response.status == 403) then
      refusal[response.status] = response.headers["www-authenticate"] or ""
      return nil, Failure.new("mcp: " .. req.method .. ": HTTP " .. tostring(response.status))
    end
    local kind = Fields.media_type(response.headers["content-type"]).essence
    if kind == "text/event-stream" and response.status // 100 == 2 then
      -- Read as it arrives so each progress notice is delivered right away.
      local found, bad = streamed_response(response, req)
      if found == nil then return nil, bad end
      if not found is wire.Message then
        return nil, Failure.new("mcp: " .. req.method .. ": the server returned no response to the request")
      end
      got = { status = response.status, headers = response.headers, body = "" }
      message = found
    else
      local text, over = Stream.read_at_most(response, Mcp.MAX_MESSAGE_BYTES)
      if text == nil then
        return nil, Failure.within(over, "mcp: " .. req.method)
      end
      if over then
        return nil, Failure.new("mcp: " .. req.method .. ": the response is longer than a message may be")
      end
      got = { status = response.status, headers = response.headers, body = text }
      local found, bad = http_response(got, req.id, req.method)
      if found == nil then return nil, bad end
      message = found
    end
    local err = message.error
    if err ~= nil then
      local failure = refused(err)
      if got.status // 100 ~= 2 then
        failure = Failure.coded(failure.message .. " (HTTP " .. tostring(got.status) .. ")", err.code)
      end
      return nil, failure
    end
    if message.result == nil then
      return nil, Failure.new("mcp: the server answered " .. req.method .. " with no result")
    end
    return message
  end
  local send = function(req: Request): (wire.Message) | (nil, Failure)
    -- A 401 refreshes or signs in, and a 401 after a refresh signs in. A 403 may step up. Each status triggers at
    -- most one sign-in, so the loop ends if the server refuses every token.
    local answered: mut {integer: boolean} = {}
    local may_refresh = true
    while true do
      local refusal: mut {integer: string} = {}
      local said, why = once(req, refusal)
      if said ~= nil then return said end
      if auth == nil then return nil, why end
      local status, header = next(refusal)
      if status == nil or header == nil or answered[status] == true then return nil, why end
      local remedy, awhy = auth.challenged(status, if header ~= "" then header else nil end,
        { may_refresh = may_refresh })
      if remedy == nil then return nil, awhy end
      if remedy == "refreshed" then may_refresh = false else answered[status] = true end
    end
  end
  return session(send, { info = opts.info, elicit = opts.elicit }, true,
    function(): (true) | (nil, Failure) return true end)
end

return McpClient
