--- The Model Context Protocol, revision 2026-07-28: the types its messages carry, its error codes, and the rules both
--- ends share. [`cosmic.mcp.server`] speaks it as a server and [`cosmic.mcp.client`] as a client, each over stdio
--- (one JSON-RPC message a line) or Streamable HTTP (one POST a message).
---
--- This revision is stateless: there is no `initialize` and no session. Every request includes its protocol version
--- and the client's capabilities in its `_meta`, and a server handles each request on its own. A peer that speaks
--- only an earlier revision (2025-11-25 or earlier) cannot talk to these modules. The server refuses its
--- `initialize`: over stdio it names the version it speaks, and over HTTP it returns 404 as an unimplemented method.
--- The client fails on such a server with the reply it got.
---
--- The records here use the protocol's own field names (`inputSchema`, `mimeType`, `isError`), so each field matches
--- the specification. A JSON value of no fixed shape, such as a tool's schemas or its structured result, is a
--- [`Json.Value`].
---
---     local tool: Mcp.Tool = {
---       name = "add",
---       description = "Adds two integers.",
---       inputSchema = Mcp.object_schema({ a = { type = "integer" }, b = { type = "integer" } }, { "a", "b" }),
---     }
---     local said = Mcp.text("3")
---     assert(said.type == "text" and said.text == "3")
--- @public
--- @computes

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Json = require("cosmic.json")
local String = require("cosmic.string")

local record Mcp
  --- Who a message is from in a prompt, or who content is for.
  enum Role
    "user"
    "assistant"
  end

  --- Hints about content, for the client to weigh; the protocol checks
  --- none of them.
  record Annotations
    --- Who the content is meant for.
    audience?: {Role}
    --- How much it matters, from 0 (least) to 1 (most).
    priority?: number
    --- When it last changed, as ISO 8601 writes a time.
    lastModified?: string
  end

  --- A picture that stands for a tool, a prompt, a resource or a peer.
  --- The protocol trusts none: a client that shows one fetches it as
  --- untrusted input, over HTTPS or from a `data:` URI only.
  record Icon
    --- An `https:` or `data:` URI.
    src: string
    --- Its media type, where `src` does not say it.
    mimeType?: string
    --- Sizes such as "48x48", or "any" for a picture that scales.
    sizes?: {string}
    --- "light" or "dark": the background the icon is drawn for.
    theme?: string
  end

  --- A client or a server, as it names itself. Nothing verifies it: it
  --- is for showing and logging, never for deciding what to allow.
  record Implementation
    --- Its name, for programs: "cosmic".
    name: string
    --- Its version, as it writes it.
    version: string
    --- Its name for people, where it differs from `name`.
    title?: string
    --- What it is, in a sentence.
    description?: string
    --- Where to read about it.
    websiteUrl?: string
    --- Pictures that stand for it.
    icons?: {Icon}
  end

  --- What one resource holds: `text`, or `blob` (the bytes in base64).
  record ResourceContents
    --- The URI of the resource read.
    uri: string
    --- Its media type, where known.
    mimeType?: string
    --- What it holds as text, for a resource that is text.
    text?: string
    --- What it holds as bytes, in base64, for one that is not text.
    blob?: string
  end

  --- What kind of [`Mcp.Content`] a block is.
  enum ContentType
    "text"
    "image"
    "audio"
    "resource_link"
    "resource"
  end

  --- One block of content in a tool's result or a prompt's message. Its `type` says which fields it has:
  ---
  --- - "text": `text`.
  --- - "image" and "audio": `data` (base64) and `mimeType`.
  --- - "resource_link": `uri`, `name`, and the rest of a [`Mcp.Resource`].
  --- - "resource": an embedded `resource`.
  ---
  --- [`Mcp.text`] and the others build one.
  record Content
    --- Which kind of block it is, which says the fields it has.
    type: ContentType
    --- The text of a "text" block.
    text?: string
    --- The bytes, in base64, of an "image" or "audio" block.
    data?: string
    --- The media type of an "image" or "audio" block, or of a linked resource.
    mimeType?: string
    --- The URI of the resource a "resource_link" names.
    uri?: string
    --- The name of the resource a "resource_link" names.
    name?: string
    --- The linked resource's name for people.
    title?: string
    --- What the linked resource is.
    description?: string
    --- The linked resource's size in bytes, where known.
    size?: integer
    --- The contents a "resource" block embeds.
    resource?: ResourceContents
    --- Hints about the block, for the client to weigh.
    annotations?: Annotations
  end

  --- What a tool says of its own behaviour. A client trusts none of it
  --- from a server it does not trust.
  record ToolAnnotations
    --- The tool's name for people.
    title?: string
    --- That the tool changes nothing.
    readOnlyHint?: boolean
    --- That the tool may destroy what it changes (when not read-only).
    destructiveHint?: boolean
    --- That calling it again with the same arguments changes nothing more.
    idempotentHint?: boolean
    --- That it reaches what lies outside the server (the web, say).
    openWorldHint?: boolean
  end

  --- A tool a server offers: a name the model calls it by, and the JSON
  --- Schema of its arguments ([`Mcp.object_schema`] writes a simple
  --- one).
  record Tool
    --- 1 to 128 of `A-Z a-z 0-9 _ - .`, unique on its server.
    name: string
    --- Its name for people.
    title?: string
    --- What it does, for the model to read.
    description?: string
    --- A JSON Schema of `"type": "object"`. A property's own schema may
    --- name `"x-mcp-header"`, which mirrors its value into an HTTP
    --- header ([`Mcp.mirrors`]).
    inputSchema: {string: Json.Value}
    --- The JSON Schema `structuredContent` holds to, where the tool
    --- gives one.
    outputSchema?: {string: Json.Value}
    --- What the tool says of its behaviour; trust none of it from a server you do not trust.
    annotations?: ToolAnnotations
    --- Pictures that stand for it.
    icons?: {Icon}
  end

  --- What [`Mcp.result`] says of the call.
  record ResultOptions
    --- The tool ran and failed.
    failed?: boolean
  end

  --- The result of calling a tool. A tool that ran and failed sets `isError` to true so the model can read the error.
  --- A call the server could not make fails the request itself.
  record ToolResult
    --- What the tool gave, block by block.
    content: {Content}
    --- The result as a JSON value, held to the tool's `outputSchema` where it has one.
    structuredContent?: Json.Value
    --- True for a tool that ran and failed; `content` says why.
    isError?: boolean
  end

  --- How far a request has come, as a server tells a client that asked
  --- (`notifications/progress`).
  record Progress
    --- How much is done: more with each notice, whether or not `total` is known.
    progress: number
    --- How much there is to do, where the server knows.
    total?: number
    --- What is happening, for a person to read.
    message?: string
  end

  --- How a server asks the person at the client for input (`elicitation/create`). In `form` mode, the client shows a
  --- form whose fields match `requestedSchema`. In `url` mode, the person opens a URL and finishes there; use it for
  --- input that must not pass through the client (a sign-in, a payment).
  enum ElicitMode
    "form"
    "url"
  end

  --- What a server asks the person for: what [`Mcp.elicit_form`] and
  --- [`Mcp.elicit_url`] make, what a handler's `call.elicit` sends, and
  --- what a client's `elicit` is given.
  record Elicitation
    --- How the person is asked.
    mode: ElicitMode
    --- Why it asks, for the person to read.
    message: string
    --- For a `form`: a JSON Schema of an object whose properties are
    --- each a string, a number, an integer, a boolean or an enum.
    requestedSchema?: {string: Json.Value}
    --- For a `url`: what the person opens.
    url?: string
  end

  --- What the person did with an [`Elicitation`]: `accept`ed it (sent
  --- the form, or finished at the URL), `decline`d it, or `cancel`led it
  --- (dismissed it with no choice).
  enum ElicitAction
    "accept"
    "decline"
    "cancel"
  end

  --- What the person gave for an [`Elicitation`].
  record Elicited
    --- What they did.
    action: ElicitAction
    --- The form's values, for a `form` that was accepted.
    content?: {string: Json.Value}
  end

  --- A resource a server offers to be read by its URI.
  record Resource
    --- The URI it is read by.
    uri: string
    --- Its name, for programs.
    name: string
    --- Its name for people.
    title?: string
    --- What it holds.
    description?: string
    --- Its media type, where known.
    mimeType?: string
    --- Its size in bytes, where known.
    size?: integer
    --- Hints about it, for the client to weigh.
    annotations?: Annotations
    --- Pictures that stand for it.
    icons?: {Icon}
  end

  --- A family of resources, by an RFC 6570 URI template.
  record ResourceTemplate
    --- The RFC 6570 template its resources' URIs fit.
    uriTemplate: string
    --- Its name, for programs.
    name: string
    --- Its name for people.
    title?: string
    --- What its resources hold.
    description?: string
    --- The media type of its resources, where they share one.
    mimeType?: string
    --- Hints about its resources, for the client to weigh.
    annotations?: Annotations
    --- Pictures that stand for it.
    icons?: {Icon}
  end

  --- One argument a prompt takes; every argument is a string.
  record PromptArgument
    --- Its name, the key of `prompts/get`'s arguments.
    name: string
    --- Its name for people.
    title?: string
    --- What it is for.
    description?: string
    --- Whether a get without it is refused.
    required?: boolean
  end

  --- A prompt a server offers: a template of messages filled in from
  --- its arguments.
  record Prompt
    --- Its name, which `prompts/get` asks for.
    name: string
    --- Its name for people.
    title?: string
    --- What it is for.
    description?: string
    --- The arguments it takes.
    arguments?: {PromptArgument}
    --- Pictures that stand for it.
    icons?: {Icon}
  end

  --- One message of a prompt.
  record PromptMessage
    --- Who the message is from.
    role: Role
    --- What it says.
    content: Content
  end

  --- The result of getting a prompt.
  record PromptResult
    --- What the prompt is for.
    description?: string
    --- The messages it fills in, in order.
    messages: {PromptMessage}
  end

  --- What `completion/complete` asks: values for one argument of a
  --- prompt, or one variable of a resource template, as typed so far.
  --- It names exactly one of `prompt` and `template`.
  record Completing
    --- The prompt's name, for one of its arguments.
    prompt?: string
    --- The resource template's `uriTemplate`, for one of its variables.
    template?: string
    --- The argument's or the variable's name.
    argument: string
    --- What is typed of it so far.
    value: string
    --- The values of the other arguments or variables already chosen.
    context?: {string: string}
  end

  --- The result of `completion/complete`: values that fit what is
  --- typed, best first.
  record Completion
    --- At most [`Mcp.MAX_COMPLETIONS`] values.
    values: {string}
    --- How many values fit in all, where the server knows.
    total?: integer
    --- Whether more fit than `values` holds.
    has_more?: boolean
  end

  --- Whether a feature's list can change while the server runs.
  record ListChanged
    --- True where the server tells a subscriber the list changed.
    listChanged?: boolean
  end

  --- Whether the list of resources can change while the server runs, and whether a client may subscribe to one.
  record ResourcesCapability
    --- True where the server tells a subscriber the list changed.
    listChanged?: boolean
    --- True where the server tells a subscriber that a resource the subscriber names changed.
    subscribe?: boolean
  end

  --- What a server can do, as `server/discover` reports. A feature the server has is present, and one it lacks is
  --- nil.
  record ServerCapabilities
    --- Present where the server offers tools.
    tools?: ListChanged
    --- Present where it offers resources.
    resources?: ResourcesCapability
    --- Present where it offers prompts.
    prompts?: ListChanged
    --- Present, and empty, where it completes arguments.
    completions?: {string: any}
  end

  --- The result of `server/discover`: the versions the server speaks,
  --- what it can do, and how it names itself.
  record Discovery
    --- The protocol revisions it speaks.
    supportedVersions: {string}
    --- What it can do.
    capabilities: ServerCapabilities
    --- Instructions for the model on how to use the server.
    instructions?: string
    --- How the server names itself, nil where it does not.
    serverInfo?: Implementation
  end

  --- A tool argument mirrored into an HTTP header: `Mcp-Param-<header>`
  --- holds the value found at `path`, a chain of `properties` keys from
  --- the schema's root.
  record Mirror
    --- The name after `Mcp-Param-`.
    header: string
    --- The `properties` keys from the schema's root to the argument.
    path: {string}
  end

  --- The protocol revision these modules speak, the one they name on
  --- each request and accept on each request: "2026-07-28".
  VERSION: string

  --- JSON-RPC's code for a message that is not JSON.
  PARSE_ERROR: integer
  --- JSON-RPC's code for JSON that is not a valid request.
  INVALID_REQUEST: integer
  --- JSON-RPC's code for a method the server does not offer.
  METHOD_NOT_FOUND: integer
  --- JSON-RPC's code for parameters the method refuses.
  INVALID_PARAMS: integer
  --- JSON-RPC's code for a failure inside the server.
  INTERNAL_ERROR: integer
  --- An HTTP header disagrees with the body it came with, or one the
  --- request needs is missing.
  HEADER_MISMATCH: integer
  --- The request needs a capability the client did not declare.
  MISSING_CAPABILITY: integer
  --- The server does not speak the version the request names.
  UNSUPPORTED_VERSION: integer

  --- The most bytes of one message either end reads (4 MiB): a peer
  --- that sends more is refused, not buffered.
  MAX_MESSAGE_BYTES: integer
  --- The most values one `completion/complete` result holds (100).
  MAX_COMPLETIONS: integer
end

Mcp.VERSION = "2026-07-28"
Mcp.PARSE_ERROR = -32700
Mcp.INVALID_REQUEST = -32600
Mcp.METHOD_NOT_FOUND = -32601
Mcp.INVALID_PARAMS = -32602
Mcp.INTERNAL_ERROR = -32603
Mcp.HEADER_MISMATCH = -32020
Mcp.MISSING_CAPABILITY = -32021
Mcp.UNSUPPORTED_VERSION = -32022
Mcp.MAX_MESSAGE_BYTES = 4 * 1024 * 1024
Mcp.MAX_COMPLETIONS = 100

--- A block of text.
function Mcp.text(text: string): Mcp.Content
  return { type = "text", text = text }
end

--- Returns an image content block of type `mime_type` (for example, "image/png"). `bytes` are raw bytes and are
--- encoded as base64.
function Mcp.image(bytes: string, mime_type: string): Mcp.Content
  return { type = "image", data = Codec.base64(bytes), mimeType = mime_type }
end

--- Returns audio content from raw bytes with type `mime_type`, such as "audio/wav".
--- @entry an MCP server's tool, which returns this kind of content
function Mcp.audio(bytes: string, mime_type: string): Mcp.Content
  return { type = "audio", data = Codec.base64(bytes), mimeType = mime_type }
end

--- A link to the resource `resource`, for the client to read or not.
--- @entry an MCP server's tool, which returns this kind of content
function Mcp.link(resource: Mcp.Resource): Mcp.Content
  return { type = "resource_link", uri = resource.uri, name = resource.name, title = resource.title,
    description = resource.description, mimeType = resource.mimeType, size = resource.size,
    annotations = resource.annotations }
end

--- A resource's contents, embedded in a result.
--- @entry an MCP server's tool, which returns this kind of content
function Mcp.embedded(contents: Mcp.ResourceContents): Mcp.Content
  return { type = "resource", resource = contents }
end

--- Returns a tool result from `content`, turning strings into text blocks and keeping [`Mcp.Content`] blocks as given.
--- Set `opts.failed` to mark a tool that ran and failed.
function Mcp.result(content: {string | Mcp.Content}, opts?: Mcp.ResultOptions): Mcp.ToolResult
  local blocks: mut {Mcp.Content} = {}
  for _, item in ipairs(content) do
    local block = if item is string then Mcp.text(item) else item end
    blocks[#blocks + 1] = block
  end
  return { content = blocks, isError = if opts ~= nil and opts.failed == true then true else nil end }
end

--- Returns a tool result with `value` as `structuredContent` and a text block of its JSON, for clients that read only
--- `content`. If `text` is given, that text block uses `text` instead. Raises if `value` cannot be encoded as JSON.
function Mcp.structured(value: {string: Json.Value}, text?: string): Mcp.ToolResult
  local shown = text
  if shown == nil then
    local encoded, why = Json.encode(value)
    if encoded == nil then error("mcp: structuredContent: " .. tostring(why), 2) end
    shown = encoded
  end
  return { content = { Mcp.text(shown) }, structuredContent = value }
end

--- Returns an elicitation request for a person to fill in a form. `message` explains why, and `schema` (an
--- [`Mcp.object_schema`] of plain fields) defines the form fields.
function Mcp.elicit_form(message: string, schema: {string: Json.Value}): Mcp.Elicitation
  return { mode = "form", message = message, requestedSchema = schema }
end

--- Returns an elicitation request for a person to open `url` and finish there, with `message` explaining why. The
--- client does not see what happens at `url`, so use this for data that must not pass through the client.
function Mcp.elicit_url(message: string, url: string): Mcp.Elicitation
  return { mode = "url", message = message, url = url }
end

--- Returns a JSON Schema for an object with the given `properties` and no other properties. Any property named in
--- `required` must be present. The schema lists the required names in byte order, whatever the order of `required`, so the
--- same tool has the same text in each process. A model's prompt cache depends on that text.
function Mcp.object_schema(properties: {string: Json.Value}, required?: {string}): {string: Json.Value}
  local schema: mut {string: Json.Value} = {
    type = "object",
    properties = properties,
    additionalProperties = false,
  }
  if required ~= nil and #required > 0 then
    local names: mut {string} = {}
    for _, name in ipairs(required) do
      names[#names + 1] = name
    end
    table.sort(names)
    schema["required"] = Json.array(names)
  end
  return schema
end

-- Header values: what is safe as it is, and the base64 sentinel that
-- carries the rest.

local SENTINEL_OPEN <const> = "=?base64?"
local SENTINEL_CLOSE <const> = "?="

--- Whether `text` can be a header's value as it is: visible ASCII,
--- spaces and tabs inside it, none at either end, and not the sentinel's
--- own shape.
local function plain(text: string): boolean
  if text:find("[^\t\32-\126]") ~= nil then return false end
  if text:find("^[ \t]") ~= nil or text:find("[ \t]$") ~= nil then return false end
  if text:sub(1, #SENTINEL_OPEN) == SENTINEL_OPEN and text:sub(-#SENTINEL_CLOSE) == SENTINEL_CLOSE then
    return false
  end
  return true
end

--- Returns `text` formatted as an HTTP header value. Safe values are returned unchanged. Other values are
--- base64-encoded between `=?base64?` and `?=`, as Streamable HTTP uses for names and tool arguments that a header
--- cannot hold.
function Mcp.header_text(text: string): string
  if plain(text) then return text end
  return SENTINEL_OPEN .. Codec.base64(text) .. SENTINEL_CLOSE
end

--- Decodes an HTTP header `value` encoded by [`Mcp.header_text`]. Returns nil if `value` contains a disallowed byte
--- or an invalid base64 sentinel.
function Mcp.header_read(value: string): string?
  if value:find("[^\t\32-\126]") ~= nil then return nil end
  if value:sub(1, #SENTINEL_OPEN) == SENTINEL_OPEN and #value >= #SENTINEL_OPEN + #SENTINEL_CLOSE and
      value:sub(-#SENTINEL_CLOSE) == SENTINEL_CLOSE then
    local inner = value:sub(#SENTINEL_OPEN + 1, #value - #SENTINEL_CLOSE)
    local bytes, _ = Codec.unbase64(inner)
    return bytes
  end
  return value
end

-- `x-mcp-header`: which tool arguments go into headers, and whether a
-- schema names them as the transport allows.

--- The most levels of a schema [`Mcp.mirrors`] walks: a deeper one is
--- refused, not walked.
local SCHEMA_DEPTH <const> = 32

--- The largest integer a mirrored argument may hold: 2^53 - 1.
local SAFE_INTEGER <const> = 9007199254740991

--- Keywords whose values are data, not schemas: a key there named
--- `x-mcp-header` is an instance's, not an annotation.
local DATA_KEYWORDS <const>: {string: boolean} = {
  const = true, default = true, enum = true, examples = true,
}

--- What a walk of a schema has found.
local record Walk
  mirrors: mut {Mcp.Mirror}
  --- Each header's name, lowercased, to refuse a second.
  seen: mut {string: boolean}
end

--- The walk of a schema, its functions calling each other.
local record Schema
end

--- `path` with `step` after it, a copy.
local function extended(path: {string}, step: string): {string}
  local below: mut {string} = {}
  for i, s in ipairs(path) do
    below[i] = s
  end
  below[#below + 1] = step
  return below
end

--- Walks each element of `list`, an array of a schema, none reachable.
function Schema.items(list: {Json.Value}, path: {string}, depth: integer, w: Walk): Failure?
  for _, item in ipairs(list) do
    local why = Schema.walk(item, false, path, depth + 1, w)
    if why ~= nil then return why end
  end
  return nil
end

--- Walks the `properties` of `object`. Each property is reachable if `object` is.
function Schema.properties(props: {string: Json.Value}, reachable: boolean, path: {string}, depth: integer,
                           w: Walk): Failure?
  local names: mut {string} = {}
  for name in pairs(props) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local schema = props[name]
    if schema ~= nil then
      local why = Schema.walk(schema, reachable, extended(path, name), depth + 1, w)
      if why ~= nil then return why end
    end
  end
  return nil
end

--- Walks the schema `node`, at `path` (reached by `properties` alone
--- where `reachable`), noting each `x-mcp-header` in `w`.
function Schema.walk(node: Json.Value, reachable: boolean, path: {string}, depth: integer, w: Walk): Failure?
  if depth > SCHEMA_DEPTH then
    return Failure.new("a schema nested past " .. String.counted(SCHEMA_DEPTH, "level"))
  end
  if node is string or node is number or node is boolean or rawequal(node, Json.null) then
    return nil
  end
  if Json.is_array(node) then
    local list, _ = Json.to_array(node)
    if list == nil then return nil end
    return Schema.items(list, path, depth, w)
  end
  local object, _ = Json.to_object(node)
  if object == nil then return nil end
  local header = object["x-mcp-header"]
  if header ~= nil then
    local at = if #path > 0 then table.concat(path, ".") else "the root" end
    if not reachable or #path == 0 then
      return Failure.new("x-mcp-header at " .. at .. ", which is not reached by properties alone")
    end
    if not header is string or not Fields.token(header) then
      return Failure.new("x-mcp-header at " .. at .. " is not an HTTP header name")
    end
    local lower = header:lower()
    if w.seen[lower] == true then
      return Failure.new("x-mcp-header " .. header .. " is named twice")
    end
    local kind = object["type"]
    if not (kind == "string" or kind == "integer" or kind == "boolean") then
      return Failure.new("x-mcp-header at " .. at .. " is on a property that is not a string, an integer or a boolean")
    end
    w.seen[lower] = true
    local mirror: Mcp.Mirror = { header = header, path = path }
    w.mirrors[#w.mirrors + 1] = mirror
  end
  local keys: mut {string} = {}
  for key in pairs(object) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    local value = object[key]
    local props: {string: Json.Value}? = nil
    if key == "properties" and not Json.is_array(value) then
      local got, _ = Json.to_object(value)
      props = got
    end
    if props ~= nil then
      local why = Schema.properties(props, reachable, path, depth, w)
      if why ~= nil then return why end
    elseif DATA_KEYWORDS[key] == nil and value ~= nil then
      local why = Schema.walk(value, false, path, depth + 1, w)
      if why ~= nil then return why end
    end
  end
  return nil
end

--- Returns the tool arguments from input schema `schema` that go into HTTP headers, ordered by path. Returns nil and
--- a failure if `schema` names a header in a way the transport refuses:
---
--- - on a property that is not a string, an integer or a boolean
--- - under anything other than `properties`
--- - twice
--- - with a name no header can have
---
--- A client drops a refused tool. A server refuses to offer it.
function Mcp.mirrors(schema: {string: Json.Value}): ({Mcp.Mirror}) | (nil, Failure)
  local w: Walk = { mirrors = {}, seen = {} }
  local why = Schema.walk(schema, true, {}, 1, w)
  if why ~= nil then return nil, Failure.new("mcp: " .. why.message) end
  return w.mirrors
end

--- Returns the value at `path` in `arguments`, formatted for a mirrored header before [`Mcp.header_text`]: strings
--- unchanged, integers in decimal, and booleans as "true" or "false". Returns false if the value is missing or null,
--- so the header is omitted. Returns nil and a failure if the value is not a string, integer, or boolean, or is an
--- integer past 2^53 - 1 in either direction.
function Mcp.mirror_value(arguments: {string: Json.Value}, path: {string}): (string | false) | (nil, Failure)
  local node: Json.Value = arguments
  for _, step in ipairs(path) do
    if Json.is_array(node) then return false end
    local object, _ = Json.to_object(node)
    if object == nil then return false end
    local found = object[step]
    if found == nil or rawequal(found, Json.null) then return false end
    node = found
  end
  if node is string then return node end
  if node is boolean then return if node then "true" else "false" end end
  if math.type(node) == "integer" then
    local n = math.tointeger(node) or 0
    if n > SAFE_INTEGER or n < -SAFE_INTEGER then
      return nil, Failure.new("mcp: " .. table.concat(path, ".") .. " is past the integers a header carries")
    end
    return tostring(n)
  end
  return nil, Failure.new("mcp: " .. table.concat(path, ".") .. " is not a string, an integer or a boolean")
end

return Mcp
