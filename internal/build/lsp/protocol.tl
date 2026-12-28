--- The Language Server Protocol as `cosmic lsp` ([`internal.build.lsp`]) speaks it: base-layer framing (a
--- `Content-Length` header followed by a JSON-RPC 2.0 body) and the shapes of the messages it reads and writes. Text
--- positions are handled in [`internal.build.lsp.lines`].

local Json = require("cosmic.json")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local Url = require("cosmic.url")
local plural = require("lang.plural")

local record protocol
  --- A reader of framed messages.
  record Frames
    --- Returns the next message body. Returns nil and "" at end of stream between messages, or nil and an error
    --- message if the stream ends mid-message or has a header the protocol does not allow.
    next: function(Frames): string?, string
    --- Returns the next message body without reading if the buffered bytes already hold a complete message. Otherwise
    --- returns nil and consumes nothing.
    buffered: function(Frames): string?
    --- Returns true if bytes of another message are already buffered or have arrived to be read, checking the
    --- stream's `poll` without waiting.
    waiting: function(Frames): boolean
    --- Returns the buffered bytes not yet consumed as a message, which a process handing off the stream must pass to
    --- its successor first.
    unread: function(Frames): string
  end

  --- Reads bytes that have arrived on a stream without waiting. Returns nil and "" when nothing has arrived, or nil
  --- and an error message if the stream failed.
  type Poll = function(): string?, string

  -- Incoming message types read by the server, each checked against its shape before use.

  --- A message envelope. `id` and `params` are interpreted according to the method.
  record Message
    method: string?
    id: any
    params: any
  end

  record Position
    line: integer
    character: integer
  end

  record DocumentIdentifier
    uri: string
    text: string?
  end

  record ContentChange
    text: string
  end

  --- Parameters for every `textDocument/` method the server reads.
  record DocumentParams
    textDocument: DocumentIdentifier
    position: Position?
    contentChanges: {ContentChange}?
  end

  record WorkspaceFolder
    uri: string
  end

  record General
    positionEncodings: {string}?
  end

  record DynamicRegistration
    dynamicRegistration: boolean?
  end

  record WorkspaceCapabilities
    didChangeWatchedFiles: DynamicRegistration?
  end

  --- What the client does with a completion item: whether it takes a snippet as the text to insert, and which properties of
  --- an item it asks `completionItem/resolve` for.
  record ResolveSupport
    properties: {string}?
  end

  record CompletionItemCapabilities
    snippetSupport: boolean?
    resolveSupport: ResolveSupport?
  end

  record CompletionCapabilities
    completionItem: CompletionItemCapabilities?
  end

  record TextDocumentCapabilities
    completion: CompletionCapabilities?
  end

  record ClientCapabilities
    general: General?
    workspace: WorkspaceCapabilities?
    textDocument: TextDocumentCapabilities?
  end

  record InitializeParams
    rootUri: string?
    rootPath: string?
    workspaceFolders: {WorkspaceFolder}?
    capabilities: ClientCapabilities?
  end

  -- What the server sends, encoded as it is.

  record SaveOptions
    includeText: boolean
  end

  record SyncOptions
    openClose: boolean
    change: integer
    save: SaveOptions
  end

  record CompletionOptions
    triggerCharacters: {string}
    resolveProvider: boolean
  end

  record ServerCapabilities
    positionEncoding: string
    textDocumentSync: SyncOptions
    hoverProvider: boolean
    definitionProvider: boolean
    completionProvider: CompletionOptions
    documentFormattingProvider?: boolean
    semanticTokensProvider: SemanticTokensOptions
  end

  --- Names for token kinds, indexed from 0.
  record SemanticTokensLegend
    tokenTypes: {string}
    tokenModifiers: {string}
  end

  record SemanticTokensOptions
    legend: SemanticTokensLegend
    full: boolean
  end

  --- Five numbers for each token: lines after the previous token, characters after the previous token's start if on
  --- the same line (otherwise from the start of the line), length, type, and modifiers.
  record SemanticTokens
    data: {integer}
  end

  record ServerInfo
    name: string
  end

  record InitializeResult
    capabilities: ServerCapabilities
    serverInfo: ServerInfo
  end

  --- A range: its `start` and its `end`, a name no record field can have.
  type Range = {string: Position}

  --- A related location for a diagnostic and a message describing it.
  record DiagnosticRelatedInformation
    location: Location
    message: string
  end

  record Diagnostic
    range: Range
    --- 1, for an error.
    severity: integer
    source: string
    message: string
    code: string?
    relatedInformation?: {DiagnosticRelatedInformation}
  end

  record MarkupContent
    kind: string
    value: string
  end

  record Hover
    contents: MarkupContent
  end

  --- A place in a document: where a definition is.
  record Location
    uri: string
    range: Range
  end

  record TextEdit
    range: Range
    newText: string
  end

  --- What `completionItem/resolve` needs to complete an item again: the document and the place the completion was asked at.
  record ResolveData
    uri: string
    line: integer
    character: integer
    --- The SHA-256 of the document's text; an item is completed again only for a matching document.
    hash: string
  end

  --- One completion item. `kind` is the protocol's CompletionItemKind, and `textEdit` replaces the typed text of the
  --- name (as a snippet if `insertTextFormat` is 2). `data` is sent back to `completionItem/resolve`, which fills in
  --- the omitted fields.
  record CompletionItem
    label: string
    kind: integer
    detail: string?
    documentation: MarkupContent?
    sortText: string?
    mut textEdit: TextEdit
    mut insertTextFormat: integer?
    mut data: ResolveData?
  end

  --- The response to `completionItem/resolve`: the item's label and the fields left out of it, which the client adds
  --- to the item it holds. Nothing is left out if the item cannot be completed again.
  record ResolvedItem
    label: string
    detail: string?
    documentation: MarkupContent?
  end

  --- The parameters of `completionItem/resolve`: the item the client holds. Only the label and `data` are read.
  record ResolveParams
    label: string
    data: ResolveData?
  end

  record CompletionList
    isIncomplete: boolean
    items: {CompletionItem}
  end

  record ResponseError
    code: integer
    message: string
  end

  record Watcher
    globPattern: string
  end

  record WatchOptions
    watchers: {Watcher}
  end

  record Registration
    id: string
    method: string
    registerOptions: WatchOptions
  end

  record RegistrationParams
    registrations: {Registration}
  end

  -- JSON-RPC's and the protocol's error codes.
  mut INVALID_REQUEST: integer
  mut METHOD_NOT_FOUND: integer
  mut INVALID_PARAMS: integer
  mut INTERNAL_ERROR: integer
  mut NOT_INITIALIZED: integer
  mut REQUEST_FAILED: integer
end

protocol.INVALID_REQUEST = -32600
protocol.METHOD_NOT_FOUND = -32601
protocol.INVALID_PARAMS = -32602
protocol.INTERNAL_ERROR = -32603
protocol.NOT_INITIALIZED = -32002
protocol.REQUEST_FAILED = -32803

local type Position = protocol.Position
local type Range = protocol.Range

--- JSON-RPC's code for a message that is not JSON.
local PARSE_ERROR <const> = -32700

--- The maximum number of header bytes before a body.
local MAX_HEADER <const> = 8192
--- The maximum message body size, in bytes.
local MAX_BODY <const> = 64 * 1024 * 1024

local MESSAGE <const>: Shape.Typed<protocol.Message> = Shape.record_of("protocol.Message")

local DOCUMENT_PARAMS <const>: Shape.Typed<protocol.DocumentParams> = Shape.record_of("protocol.DocumentParams")

local RESOLVE_PARAMS <const>: Shape.Typed<protocol.ResolveParams> = Shape.record_of("protocol.ResolveParams")

local INITIALIZE_PARAMS <const>: Shape.Typed<protocol.InitializeParams> = Shape.record_of("protocol.InitializeParams")

--- Returns `body` with its header as one message on the wire.
function protocol.frame(body: string): string
  return "Content-Length: " .. tostring(#body) .. "\r\n\r\n" .. body
end

--- What a reader of frames has read and not yet given out.
local record FrameState
  mut buffer: string
  mut ended: boolean
end

--- A message's header: where it ends (the byte its blank line starts at)
--- and the length of the body after it.
local record Header
  finish: integer
  length: integer
end

local function too_long(): string
  return "a header longer than " .. plural.count(MAX_HEADER, "byte")
end

--- Parses and returns the header at the start of `buffer`. Returns nil and "" if the end of the header has not
--- arrived yet, or nil and an error message if the protocol refuses the header.
local function header_of(buffer: string): Header?, string
  local finish = buffer:find("\r\n\r\n", 1, true)
  if finish == nil then
    if #buffer > MAX_HEADER then return nil, too_long() end
    return nil, ""
  end
  if finish - 1 > MAX_HEADER then return nil, too_long() end
  local length: integer? = nil
  for line in buffer:sub(1, finish - 1):gmatch("[^\r\n]+") do
    local name, value = line:match("^([^:]+):%s*(.-)%s*$")
    if name == nil or value == nil then
      return nil, "a header line with no name: " .. line
    end
    if name:lower() == "content-length" then
      length = nil
      if value:match("^%d+$") ~= nil then length = math.tointeger(tonumber(value)) end
      if length == nil then
        return nil, "an invalid Content-Length: " .. value
      end
    end
  end
  if length == nil then
    return nil, "a message with no Content-Length"
  end
  if length > MAX_BODY then
    return nil, "a message of " .. plural.count(length, "byte") .. ", over the " ..
      plural.count(MAX_BODY, "byte") .. " taken"
  end
  return { finish = finish, length = length }, ""
end

--- Returns a [`protocol.Frames`] that reads messages from `read`, one body at a time. `read` returns the next chunk
--- of the stream, like [`Stream.Reader`]'s `read`. When given, `poll` returns what has arrived of the stream.
function protocol.frames_of(read: function(): string?, string, poll?: protocol.Poll): protocol.Frames
  local held: FrameState = { buffer = "", ended = false }
  --- Returns the next chunk from `read`, nil and "" at the end of the stream, or nil and an error message if reading
  --- fails.
  local function more(): string?, string
    if held.ended then return nil, "" end
    local chunk, trouble = read()
    if chunk == nil then
      held.ended = true
      return nil, trouble
    end
    return chunk, ""
  end
  --- Reads and returns the next message's header, reading until its end is in the buffer. Returns nil and "" if the
  --- stream ends between messages.
  local function read_header(): Header?, string
    while true do
      local found, trouble = header_of(held.buffer)
      if found ~= nil then return found, "" end
      if trouble ~= "" then return nil, trouble end
      local chunk, why = more()
      if chunk == nil then
        if why ~= "" then return nil, why end
        if held.buffer:match("^%s*$") ~= nil then return nil, "" end
        return nil, "the stream ended inside a header"
      end
      held.buffer = held.buffer .. chunk
    end
  end
  return {
    next = function(_self: protocol.Frames): string?, string
      local header, trouble = read_header()
      if header == nil then return nil, trouble end
      -- The body's chunks are joined once, not one at a time: a body of
      -- many chunks would be copied once for each.
      local first = held.buffer:sub(header.finish + 4)
      local parts: mut {string} = { first }
      local have = #first
      while have < header.length do
        local chunk, why = more()
        if chunk == nil then
          if why ~= "" then return nil, why end
          return nil, "the stream ended inside a message"
        end
        parts[#parts + 1] = chunk
        have = have + #chunk
      end
      local joined = table.concat(parts)
      held.buffer = joined:sub(header.length + 1)
      return joined:sub(1, header.length), ""
    end,
    buffered = function(_self: protocol.Frames): string?
      local header, _ = header_of(held.buffer)
      if header == nil then return nil end
      local start = header.finish + 4
      if #held.buffer - start + 1 < header.length then return nil end
      local body = held.buffer:sub(start, start + header.length - 1)
      held.buffer = held.buffer:sub(start + header.length)
      return body
    end,
    unread = function(_self: protocol.Frames): string
      return held.buffer
    end,
    waiting = function(_self: protocol.Frames): boolean
      if held.buffer:match("%S") ~= nil then return true end
      if poll == nil or held.ended then return false end
      local chunk, why = poll()
      if chunk == nil then return why ~= "" end
      held.buffer = held.buffer .. chunk
      return true
    end,
  }
end

--- Returns a [`protocol.Frames`] that reads messages from `reader`, one body at a time. When given, `poll` reports
--- what has arrived of the stream.
function protocol.frames(reader: Stream.Reader, poll?: protocol.Poll): protocol.Frames
  return protocol.frames_of(function(): string?, string
    local chunk, why = reader:read()
    if chunk == nil then return nil, tostring(why) end
    if chunk == false then return nil, "" end
    return chunk, ""
  end, poll)
end

--- Returns the path named by a `file:` URI, or nil for any other scheme.
function protocol.path_of(uri: string): string?
  local rest = uri:match("^file://[^/]*(/.*)$")
  if rest == nil then return nil end
  local path, _ = Url.unescape(rest)
  return path
end

--- Returns the `file:` URI for the absolute path `path`, with each segment percent-escaped.
function protocol.uri_of(path: string): string
  local out: mut {string} = {}
  for segment in path:gmatch("[^/]+") do
    out[#out + 1] = Url.escape(segment)
  end
  return "file:///" .. table.concat(out, "/")
end

--- Returns the segments of the absolute path `path` and their count, with `.` and `..` resolved and slashes
--- collapsed; only the returned count of leading segments are valid. Symlinks are not checked, because that would
--- read the disk.
local function segments(path: string): {string}, integer
  local kept: mut {string} = {}
  local depth = 0
  for segment in path:gmatch("[^/]+") do
    if segment == ".." then
      if depth > 0 then
        depth = depth - 1
        kept[#kept] = nil
      end
    elseif segment ~= "." then
      depth = depth + 1
      kept[#kept + 1] = segment
    end
  end
  return kept, depth
end

--- Returns `path` relative to `root` (both normalized by [`segments`]), or nil if `path` is not below `root`. For
--- example, `<root>/../x.tl` returns nil, while `<root>/../<root's name>/x.tl` and `<root>/./x.tl` return `x.tl`.
function protocol.below(path: string, root: string): string?
  local base, base_depth = segments(root)
  local full, depth = segments(path)
  if depth <= base_depth then return nil end
  for i = 1, base_depth do
    if full[i] ~= base[i] then return nil end
  end
  return table.concat(full, "/", base_depth + 1, depth)
end

--- Returns the range from `start` to `finish`.
function protocol.range(start: Position, finish: Position): Range
  return { ["start"] = start, ["end"] = finish }
end

--- Returns the notification that publishes the already-encoded `diagnostics` for `uri`.
function protocol.publication(uri: string, diagnostics: {string}): string
  return '{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":' ..
    Json.quote(uri) .. ',"diagnostics":[' .. table.concat(diagnostics, ",") .. "]}}"
end

--- Returns the notification that shows `message` to the user with type `kind` (3 is information).
function protocol.shown(kind: integer, message: string): string
  return '{"jsonrpc":"2.0","method":"window/showMessage","params":{"type":' .. tostring(kind) ..
    ',"message":' .. Json.quote(message) .. "}}"
end

--- Returns the response to the encoded request `id` carrying the encoded `result`.
function protocol.response(id: string, result: string): string
  return '{"jsonrpc":"2.0","id":' .. id .. ',"result":' .. result .. "}"
end

--- Returns the error response to the encoded request `id` with `code` and `why`.
function protocol.failure(id: string, code: integer, why: string): string
  local said: protocol.ResponseError = { code = code, message = why }
  return '{"jsonrpc":"2.0","id":' .. id .. ',"error":' .. assert(Json.encode_any(said)) .. "}"
end

--- Returns the JSON-encoded `id` of `message`, or "null" for a notification.
function protocol.id_of(message: protocol.Message): string
  local id, _ = Json.encode_any(message.id)
  return id or "null"
end

--- Decodes and returns the message in `body`. Returns nil and an error response if `body` is not valid JSON (-32700)
--- or not a valid message (-32600).
function protocol.message_of(body: string): protocol.Message?, string
  local decoded, trouble = Json.decode(body)
  if decoded == nil then
    return nil, protocol.failure("null", PARSE_ERROR, tostring(trouble))
  end
  local message, invalid = Shape.into(decoded, MESSAGE.spec)
  if message == nil then
    return nil, protocol.failure("null", protocol.INVALID_REQUEST, "not a message: " .. tostring(invalid))
  end
  return message, ""
end

--- Validates and returns the parameters of a `textDocument/` method. Returns nil and an error message if `params` is
--- invalid.
function protocol.document_params(params: any): protocol.DocumentParams?, string
  local found, why = DOCUMENT_PARAMS:into(params)
  if found == nil then return nil, tostring(why) end
  return found, ""
end

--- Validates and returns the parameters of `completionItem/resolve`. Returns nil and an error message if `params` is
--- invalid.
function protocol.resolve_params(params: any): protocol.ResolveParams?, string
  local found, why = RESOLVE_PARAMS:into(params)
  if found == nil then return nil, tostring(why) end
  return found, ""
end

--- Validates and returns the parameters of `initialize`. Returns nil and an error message if `params` is invalid.
function protocol.initialize_params(params: any): protocol.InitializeParams?, string
  local found, why = INITIALIZE_PARAMS:into(params)
  if found == nil then return nil, tostring(why) end
  return found, ""
end

return protocol
