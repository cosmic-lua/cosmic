--- One editor's session of `cosmic lsp` ([`internal.build.lsp`]): what it opened, what it was told, and its
--- reply to each message it sends, as the protocol's lifecycle holds them
--- ([`internal.build.lsp.protocol`]).
---
--- What it serves:
---
--- - Diagnostics, published as a document is opened, changed, saved or
---   closed, as [`internal.build.lsp.check`] finds them, with those of the other
---   open documents that may change with it ([`internal.build.lsp.publish`]).
--- - Hover: the docs of the symbol under the cursor ([`internal.build.lsp.hover`]).
--- - Definition: where the name under the cursor is declared ([`internal.build.lsp.definition`]).
--- - Completion: the names in scope at the cursor, the members after a `.` or `:`, and the modules inside `require("`
---   ([`internal.build.lsp.completion`]), and what `completionItem/resolve` fills in of an item.
--- - Formatting: a document laid out as `cosmic fix` lays out a Teal file ([`internal.build.fix`]'s `format_text`), as one edit of the whole
---   text, or none where it is laid out already or the formatter refuses it, which the person is shown.
--- - Semantic tokens: what each part of a document is, for its color ([`internal.build.lsp.tokens`]).
---
--- The open documents that require one whose text changed are checked again once its own check is
--- published, where what it serves them changed, one at a time, while no other message waits
--- ([`internal.build.lsp.dependents`]). A root no build was started in has only its documents checked that
--- require no module of it ([`check.alone`]): none is published of another, and the person is shown, once, what to
--- run there ([`source.outside`]); a tool not checked against its tree, which stages nothing, says so once
--- too ([`source.unchecked`]).
---
--- A session whose process the tree's newer tool is to replace ([`session.Options`]'s `reenter`)
--- hands itself over before it handles the messages that stage the tree (`initialized`, a document
--- opened or saved, a watched file changed): the successor serves the same editor over the same
--- stream with the same open documents ([`internal.build.lsp.handoff`]), and first the message that was
--- about to be handled. A check or a rebuild that fails leaves the session serving, and the person
--- is told once. Where the editor takes a registration of the files to watch, the session registers
--- every `.tl` and `.tmpl` file at `initialized`.
---
--- A message with no method is a response to a request of the session's own, and gets no response,
--- whatever its id.

local Json = require("cosmic.json")
local sys = require("cosmic.sys")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local bare = require("internal.build.bare")
local check = require("internal.build.lsp.check")
local completion = require("internal.build.lsp.completion")
local definition = require("internal.build.lsp.definition")
local dependents = require("internal.build.lsp.dependents")
local handoff = require("internal.build.lsp.handoff")
local hover = require("internal.build.lsp.hover")
local lines = require("internal.build.lsp.lines")
local protocol = require("internal.build.lsp.protocol")
local publish = require("internal.build.lsp.publish")
local reboot = require("internal.build.reboot")
local source = require("internal.build.lsp.source")
local tokens = require("internal.build.lsp.tokens")

local record session
  --- What a session is given beyond its root: what a test stands in for.
  record Options
    --- Where complaints go, without their newline: standard error when nil.
    err?: function(line: string)
    --- The databases docs are read from: [`Store.databases()`] when nil.
    store?: {Sqlite.Handle}
    --- The `built_from` the tool carries: the binary's when nil ([`tree.standing`]).
    carried?: string
    --- Holds the tool to the tree and replaces the process by the rebuilt one where it is older,
    --- given the root and, to be called only where the process is to be replaced, the session to
    --- hand it ([`internal.build.lsp.handoff`]); it returns only where it did not, nil unless the check or
    --- the rebuild failed, which it then returns as an exit code, having said why. A listener's,
    --- which serves many editors, hands none of them on: it stops the server, which ends each
    --- session, and returns nil.
    reenter?: function(root: string, state: function(): handoff.Session): integer?
  end

  --- One editor's session: what it opened and what it was told.
  record State
    --- The workspace's root, below which a `require` is resolved.
    mut root: string
    --- "utf-16" or "utf-8": what a position's character counts.
    mut encoding: string
    mut initialized: boolean
    mut shut_down: boolean
    --- Set at `exit`: the exit status the session ends with.
    mut exit: integer?
    --- The open documents, by URI.
    documents: mut {string:check.Document}
    --- Where complaints go, without their newline.
    err: function(line: string)
    mut checker: check.Checker
    --- Whether the editor takes a registration of the files to watch.
    mut watch: boolean
    --- What the editor does with a completion item: whether it takes a snippet, and whether it asks for the documentation
    --- of an item when it is chosen ([`completion.Options`]).
    mut snippets: boolean
    mut lazy: boolean
    store: {Sqlite.Handle}?
    --- The `built_from` the tool carries, as [`session.Options`] has it.
    carried: string?
    mut docs: hover.Docs
    --- The dependents yet to be checked again.
    queue: dependents.Queue
    --- Whether the person was shown that the root is no project, or that
    --- the tool was not checked against the tree: one message a session.
    mut told_outside: boolean
    reenter: (function(root: string, state: function(): handoff.Session): integer?)?
    --- Whether the last check or rebuild of the tool failed, which the person was shown once for each run of failures.
    mut told_stale: boolean
    --- The messages a predecessor read and did not handle, framed, which the stream gives first
    --- ([`session.handed`]).
    mut inherited: string
  end
end

local type Session = session.State

--- The id of the one request the server makes, which registers the
--- files it watches: its response is read as any response is, and
--- dropped.
local WATCH_REQUEST <const> = 1

--- The databases a message's hint looks a name up in: the docs
--- databases of the session `held` holds.
local function hints_of(held: {Session}): function(): check.Hinted
  return function(): check.Hinted
    local s = held[1]
    if s == nil then return { databases = {}, public = {} } end
    local sources = hover.sources(s.docs)
    return { databases = sources.handles, public = sources.public }
  end
end

--- A session's checker and docs at `root`.
local function checked_at(s: Session, root: string)
  s.root = root
  s.checker = check.new(root, s.err, hints_of({ s }), s.carried, s.store)
  s.docs = hover.new(root, s.checker.source, s.store, s.err)
end

--- A new session, before `initialize`, serving below `root`.
function session.new(root: string, options?: session.Options): Session
  local given: session.Options = options or {}
  local err = given.err or bare.err
  local held: mut {Session} = {}
  local checker = check.new(root, err, hints_of(held), given.carried, given.store)
  local made: Session = {
    root = root,
    encoding = "utf-16",
    initialized = false,
    shut_down = false,
    exit = nil,
    documents = {},
    err = err,
    checker = checker,
    watch = false,
    snippets = false,
    lazy = false,
    store = given.store,
    carried = given.carried,
    docs = hover.new(root, checker.source, given.store, err),
    queue = dependents.new(),
    told_outside = false,
    reenter = given.reenter,
    told_stale = false,
    inherited = "",
  }
  held[1] = made
  return made
end

--- The document `params` names, opened as `text` when it is given.
local function document_of(s: Session, params: protocol.DocumentParams, text?: string): check.Document?
  local uri = params.textDocument.uri
  local document = s.documents[uri]
  if document == nil and text ~= nil then
    local path = protocol.path_of(uri)
    local name: string? = nil
    if path ~= nil then name = protocol.below(path, s.root) end
    document = check.document(uri, name or path or uri, text, name == nil)
    s.documents[uri] = document
    check.opened(s.checker, document)
  elseif document ~= nil and text ~= nil then
    check.set_text(document, text)
  end
  return document
end

--- The session `handed` left, to be served by this process: the open documents are open again, with
--- the text the editor holds, and the messages the predecessor had not handled are read first.
function session.handed(state: handoff.Session, options?: session.Options): Session
  local s = session.new(state.root, options)
  s.encoding = state.encoding
  s.initialized = true
  s.watch = state.watch
  s.snippets = state.snippets
  s.lazy = state.lazy
  s.told_outside = state.told_outside
  s.inherited = state.input
  for _, opened in ipairs(state.documents) do
    local document = document_of(s, { textDocument = { uri = opened.uri, text = nil }, position = nil, contentChanges = nil }, opened.text)
    if document ~= nil then dependents.opened(s.queue, document) end
  end
  return s
end

--- The hover for `params`, or nil when nothing is documented there.
local function hovered(s: Session, params: protocol.DocumentParams): protocol.Hover?
  local document = document_of(s, params)
  local where = params.position
  if document == nil or where == nil then return nil end
  return hover.at(s.docs, document.text, where, s.encoding)
end

--- The location of the declaration of the name `params` names, or nil where none is known.
local function defined(s: Session, params: protocol.DocumentParams): protocol.Location?
  local document = document_of(s, params)
  local where = params.position
  if document == nil or where == nil then return nil end
  return definition.at(s.checker, document, where, s.encoding)
end

--- What the editor takes of a completion in the document `uri`.
local function options_of(s: Session, uri: string): completion.Options
  return { uri = uri, snippets = s.snippets, lazy = s.lazy, only = nil }
end

--- The completions for `params`, or nil where no such document is open.
local function completed(s: Session, params: protocol.DocumentParams): protocol.CompletionList?
  local document = document_of(s, params)
  local where = params.position
  if document == nil or where == nil then return nil end
  return completion.at(s.checker, s.docs, document, where, s.encoding, options_of(s, params.textDocument.uri))
end

--- What was left out of the item `params` names: nothing where the document is no longer open or the place has no such item.
local function resolved(s: Session, params: protocol.ResolveParams): protocol.ResolvedItem
  local data = params.data
  if data == nil then return { label = params.label, detail = nil, documentation = nil } end
  local document = s.documents[data.uri]
  if document == nil then return { label = params.label, detail = nil, documentation = nil } end
  return completion.resolve(s.checker, s.docs, document, params.label, data, s.encoding, options_of(s, data.uri))
end

--- What formatting a document gave: its `edits`, encoded, and what to show the person in `shown`; or no `edits` and
--- `why` the request fails.
local record Formatted
  edits: string?
  why: string
  shown: string?
end

--- The edits that format `params`' document, encoded, and what to show the person: of the text the editor holds, not the
--- file on disk, as [`internal.build.fix.format`] lays it out (a `.d.tl` name as a declaration file, as `cosmic fix` reads it). A
--- text already laid out takes no edits; any other takes one that replaces the whole text, from its first character to
--- the position of its end, whether or not its last line ends in a newline, in the units the session negotiated. A name that does not
--- end in `.tl` takes none. A text the formatter refuses takes no edits and a message saying why: a layout that was not checked is never offered. None, and why,
--- where no such document is open.
local function formatting(s: Session, params: protocol.DocumentParams): Formatted
  local document = document_of(s, params)
  if document == nil then return { edits = nil, why = "no such document is open", shown = nil } end
  local text = document.text
  -- Only Teal is laid out: a template or any other file the editor sends is none of the formatter's.
  if document.name:sub(-3) ~= ".tl" then return { edits = "[]", why = "", shown = nil } end
  -- Loaded at the first request, not with the session: the fix verb is large.
  local fix = require("internal.build.fix")
  local result = fix.format_text(text, document.name)
  local laid = result.text
  if laid == nil then
    return { edits = "[]", why = "", shown = "cosmic: not formatted: " .. result.why }
  end
  if laid == text then return { edits = "[]", why = "", shown = nil } end
  local end_at = lines.position(lines.lines_of(text), #text + 1, s.encoding)
  local edit: protocol.TextEdit = {
    range = protocol.range({ line = 0, character = 0 }, end_at),
    newText = laid,
  }
  return { edits = assert(Json.encode_any({ edit })), why = "", shown = nil }
end

--- The workspace's root `params` names, if any.
local function root_of(params: protocol.InitializeParams): string?
  local uri = params.rootUri
  local folders = params.workspaceFolders
  if uri == nil and folders ~= nil then
    local first = folders[1]
    if first ~= nil then uri = first.uri end
  end
  local path = params.rootPath
  if uri ~= nil then path = protocol.path_of(uri) end
  if path == nil or path == "" then return nil end
  return (path:gsub("(.)/+$", "%1"))
end

--- The response to `initialize`.
local function initialize(s: Session, params: protocol.InitializeParams): protocol.InitializeResult
  local root = root_of(params)
  if root ~= nil and root ~= s.root then
    check.close(s.checker)
    hover.close(s.docs)
    checked_at(s, root)
  end
  local capabilities = params.capabilities
  local general: protocol.General? = nil
  if capabilities ~= nil then general = capabilities.general end
  local offered: {string} = {}
  if general ~= nil then offered = general.positionEncodings or offered end
  for _, name in ipairs(offered) do
    if name == "utf-8" then s.encoding = "utf-8" end
  end
  local workspace: protocol.WorkspaceCapabilities? = nil
  if capabilities ~= nil then workspace = capabilities.workspace end
  local watched: protocol.DynamicRegistration? = nil
  if workspace ~= nil then watched = workspace.didChangeWatchedFiles end
  s.watch = watched ~= nil and watched.dynamicRegistration == true
  local item: protocol.CompletionItemCapabilities? = nil
  local text: protocol.TextDocumentCapabilities? = nil
  if capabilities ~= nil then text = capabilities.textDocument end
  local completing: protocol.CompletionCapabilities? = nil
  if text ~= nil then completing = text.completion end
  if completing ~= nil then item = completing.completionItem end
  s.snippets = item ~= nil and item.snippetSupport == true
  s.lazy = false
  local resolvable: protocol.ResolveSupport? = nil
  if item ~= nil then resolvable = item.resolveSupport end
  if resolvable ~= nil then
    for _, property in ipairs(resolvable.properties or {}) do
      if property == "documentation" then s.lazy = true end
    end
  end
  s.initialized = true
  return {
    capabilities = {
      positionEncoding = s.encoding,
      textDocumentSync = { openClose = true, change = 1, save = { includeText = false } },
      hoverProvider = true,
      definitionProvider = true,
      completionProvider = { triggerCharacters = { ".", ":" }, resolveProvider = true },
      documentFormattingProvider = true,
      semanticTokensProvider = { legend = tokens.legend, full = true },
    },
    serverInfo = { name = "cosmic" },
  }
end

--- The request that registers the files the server watches: every
--- module a `require` may read.
local function watch_request(): string
  local params: protocol.RegistrationParams = { registrations = { {
    id = "cosmic.watch",
    method = "workspace/didChangeWatchedFiles",
    registerOptions = { watchers = { { globPattern = "**/*.tl" }, { globPattern = "**/*.tmpl" } } },
  } } }
  return '{"jsonrpc":"2.0","id":' .. tostring(WATCH_REQUEST) ..
    ',"method":"client/registerCapability","params":' .. assert(Json.encode_any(params)) .. "}"
end

--- What [`internal.build.lsp.publish`] reads of `s`.
local function open_of(s: Session): publish.Open
  return { checker = s.checker, documents = s.documents, encoding = s.encoding }
end

--- What `message` asks: each message to send in reply, encoded, in
--- order, a request's response among them.
local function handle(s: Session, message: protocol.Message): {string}
  local out: mut {string} = {}
  local method = message.method
  -- A response, to the registration of the files watched: JSON-RPC
  -- sends no reply to a response.
  if method == nil then return out end
  local id = protocol.id_of(message)
  local is_request = id ~= "null"
  if method == "exit" then
    s.exit = 1
    if s.shut_down then s.exit = 0 end
    return out
  end
  if not s.initialized and method ~= "initialize" then
    if is_request then
      out[#out + 1] = protocol.failure(id, protocol.NOT_INITIALIZED, "initialize first")
    end
    return out
  end
  if s.shut_down then
    if is_request then
      out[#out + 1] = protocol.failure(id, protocol.INVALID_REQUEST, "the server is shut down")
    end
    return out
  end
  if method == "initialize" then
    local params, trouble = protocol.initialize_params(message.params)
    if s.initialized then
      out[#out + 1] = protocol.failure(id, protocol.INVALID_REQUEST, "initialize was already sent")
    elseif params == nil then
      out[#out + 1] = protocol.failure(id, protocol.INVALID_PARAMS, "initialize: " .. trouble)
    else
      out[#out + 1] = protocol.response(id, (assert(Json.encode_any(initialize(s, params)))))
    end
    return out
  end
  if method == "shutdown" then
    s.shut_down = true
    out[#out + 1] = protocol.response(id, "null")
    return out
  end
  if method == "initialized" then
    if s.watch then out[#out + 1] = watch_request() end
    return out
  end
  if method == "workspace/didChangeWatchedFiles" then
    return publish.restaged(open_of(s))
  end
  if method == "completionItem/resolve" then
    local params, trouble = protocol.resolve_params(message.params)
    if params == nil then
      out[#out + 1] = protocol.failure(id, protocol.INVALID_PARAMS, method .. ": " .. trouble)
    else
      out[#out + 1] = protocol.response(id, (assert(Json.encode_any(resolved(s, params)))))
    end
    return out
  end
  if method:sub(1, #"textDocument/") ~= "textDocument/" then
    if is_request then
      out[#out + 1] = protocol.failure(id, protocol.METHOD_NOT_FOUND, "no method " .. method)
    end
    return out
  end
  local params, trouble = protocol.document_params(message.params)
  if params == nil then
    if is_request then
      out[#out + 1] = protocol.failure(id, protocol.INVALID_PARAMS, method .. ": " .. trouble)
    end
    return out
  end
  if method == "textDocument/didOpen" then
    local document = document_of(s, params, params.textDocument.text)
    if document ~= nil then
      for _, publication in ipairs(publish.with(open_of(s), document)) do
        out[#out + 1] = publication
      end
      dependents.opened(s.queue, document)
    end
  elseif method == "textDocument/didChange" then
    -- The server asked for whole texts, so the last is the document.
    local none: {protocol.ContentChange} = {}
    local changes = params.contentChanges or none
    local last = changes[#changes]
    if last ~= nil then
      local document = document_of(s, params, last.text)
      if document ~= nil then
        for _, publication in ipairs(publish.with(open_of(s), document)) do
          out[#out + 1] = publication
        end
        dependents.changed(s.queue, document)
      end
    end
  elseif method == "textDocument/didSave" then
    for _, publication in ipairs(publish.restaged(open_of(s))) do
      out[#out + 1] = publication
    end
  elseif method == "textDocument/didClose" then
    local document = document_of(s, params)
    if document ~= nil then
      dependents.closed(s.queue, s.checker, document)
      s.documents[document.uri] = nil
      for _, publication in ipairs(publish.closed(open_of(s), document)) do
        out[#out + 1] = publication
      end
    end
  elseif method == "textDocument/hover" then
    local found = hovered(s, params)
    local result = "null"
    if found ~= nil then result = assert(Json.encode_any(found)) end
    out[#out + 1] = protocol.response(id, result)
  elseif method == "textDocument/definition" then
    local found = defined(s, params)
    local result = "null"
    if found ~= nil then result = assert(Json.encode_any(found)) end
    out[#out + 1] = protocol.response(id, result)
  elseif method == "textDocument/completion" then
    local found = completed(s, params)
    local result = "null"
    if found ~= nil then
      -- An empty table encodes as an object, which is no list of items.
      if #found.items == 0 then
        result = '{"isIncomplete":false,"items":[]}'
      else
        result = assert(Json.encode_any(found))
      end
    end
    out[#out + 1] = protocol.response(id, result)
  elseif method == "textDocument/semanticTokens/full" then
    local document = document_of(s, params)
    -- An empty table encodes as an object, which is no list of numbers.
    local result = '{"data":[]}'
    if document ~= nil then
      local found = tokens.of(document.text, s.encoding)
      if #found.data > 0 then result = assert(Json.encode_any(found)) end
    end
    out[#out + 1] = protocol.response(id, result)
  elseif method == "textDocument/formatting" then
    local formatted = formatting(s, params)
    local edits = formatted.edits
    if edits == nil then
      out[#out + 1] = protocol.failure(id, protocol.REQUEST_FAILED, formatted.why)
    else
      out[#out + 1] = protocol.response(id, edits)
      local refused = formatted.shown
      if refused ~= nil then out[#out + 1] = protocol.shown(2, refused) end
    end
  elseif is_request then
    out[#out + 1] = protocol.failure(id, protocol.METHOD_NOT_FOUND, "no method " .. method)
  end
  return out
end

--- Whether the message `method` stages the tree: the session holds the tool to the tree before it
--- handles one ([`reentering`]).
local function stages(method: string?): boolean
  return method == "initialized" or method == "textDocument/didOpen" or method == "textDocument/didSave" or
    method == "workspace/didChangeWatchedFiles"
end

--- What the editor was told of the session, to hand to a successor: the root, what was negotiated
--- and the open documents, in the order of their URIs, and `input`, the messages not handled.
local function handed_of(s: Session, input: string): handoff.Session
  local uris: mut {string} = {}
  for uri in pairs(s.documents) do
    uris[#uris + 1] = uri
  end
  table.sort(uris)
  local opened: mut {handoff.Document} = {}
  for _, uri in ipairs(uris) do
    local document = s.documents[uri]
    if document ~= nil then opened[#opened + 1] = { uri = uri, text = document.text } end
  end
  return { version = handoff.version(), pid = sys.getpid(), nonce = "", root = s.root, encoding = s.encoding, watch = s.watch,
    snippets = s.snippets, lazy = s.lazy, told_outside = s.told_outside, documents = opened, input = input }
end

--- Holds the tool to the tree before the message `body` is handled, where this process can be
--- replaced: a rebuilt tool enters in its place and handles `body` first, so this returns only
--- where it did not. `unanswered` is the messages read after `body` and not handled. What to show
--- the person where a check or a rebuild failed, once, or nil.
local function reentering(s: Session, body: string, unanswered: function(): string): string?
  local reenter = s.reenter
  if reenter == nil then return nil end
  -- The session is built only if the process is replaced.
  local code = reenter(s.root, function(): handoff.Session
    return handed_of(s, protocol.frame(body) .. unanswered())
  end)
  if code == nil then
    s.told_stale = false
    return nil
  end
  if s.told_stale then return nil end
  s.told_stale = true
  local staged = if reboot.unchecked(s.root) then ", which stages nothing," else "" end
  return "cosmic: the tool could not be rebuilt from the checkout it was built from (exit " .. tostring(code) ..
    "; the server's log says why): it goes on as it is" .. staged .. " and tries again at a save, once the checkout has " ..
    "changed or two minutes have passed"
end

--- The messages to send in reply to the message `body`, encoded, and what to show the person of a
--- tool that could not be held to the tree. `unanswered` is the messages read after it and not
--- handled.
local function answers(s: Session, body: string, unanswered: function(): string): {string}, string?
  local message, refusal = protocol.message_of(body)
  if message == nil then return { refusal }, nil end
  local told: string? = nil
  if s.initialized and not s.shut_down and stages(message.method) then
    told = reentering(s, body, unanswered)
  end
  -- A fault handling one message fails that message, not the session.
  local ok, handled = pcall(handle, s, message)
  if ok then
    -- One message shown a session: a root outside any build has no stage
    -- to leave unchecked.
    if not s.told_outside then
      local shown: string? = nil
      if source.outside(s.checker.source) then
        local alone = true
        for _, document in pairs(s.documents) do
          if not check.alone(document) then alone = false end
        end
        shown = if alone then nil else s.root .. " is not built yet, so its modules " ..
            "are not found and a file that requires one is not checked: run `cosmic test` (or `cosmic build`) there" end
      else
        -- Where a rebuild failed, that is why the tree is unchecked, and it was said ([`reentering`]).
        if not s.told_stale then shown = source.unchecked(s.checker.source) end
        if shown ~= nil then s.err("cosmic: lsp: " .. shown) end
      end
      if shown ~= nil then
        s.told_outside = true
        local note = protocol.shown(3, shown)
        local with_note: mut {string} = {}
        for _, reply in ipairs(handled) do
          with_note[#with_note + 1] = reply
        end
        with_note[#with_note + 1] = note
        return with_note, told
      end
    end
    return handled, told
  end
  s.err("cosmic: lsp: " .. tostring(handled))
  local id = protocol.id_of(message)
  if id == "null" or message.method == nil then return {}, told end
  return { protocol.failure(id, protocol.INTERNAL_ERROR, tostring(handled)) }, told
end

--- The document the message `body` sends a whole new text of, or nil
--- when it is no `textDocument/didChange`.
local function changed_uri(body: string): string?
  local message, _ = protocol.message_of(body)
  if message == nil or message.method ~= "textDocument/didChange" then return nil end
  local params, _ = protocol.document_params(message.params)
  if params == nil then return nil end
  return params.textDocument.uri
end

--- A message [`session.serve`] read ahead and has yet to handle.
local record Ahead
  mut body: string?
end

--- The next message to handle: the one read ahead, else the next of
--- `frames`.
local function next_body(frames: protocol.Frames, ahead: Ahead): string?, string
  local body = ahead.body
  if body ~= nil then
    ahead.body = nil
    return body, ""
  end
  return frames:next()
end

--- `body`, or, when it changes a document and the bytes read already hold
--- more changes of the same document right after it, the last of them:
--- each holds the whole text, so only the last is checked. What is read
--- past them waits in `ahead`.
local function latest(frames: protocol.Frames, ahead: Ahead, body: string): string
  local uri = changed_uri(body)
  if uri == nil then return body end
  local last = body
  while true do
    local after = frames:buffered()
    if after == nil then return last end
    if changed_uri(after) ~= uri then
      ahead.body = after
      return last
    end
    last = after
  end
end

--- Whether a message waits: read already, or arrived to be read.
local function waiting(frames: protocol.Frames, ahead: Ahead): boolean
  return ahead.body ~= nil or frames:waiting()
end

--- The messages `reader` gives, those a predecessor left first ([`session.handed`]).
local function frames_of(s: Session, reader: Stream.Reader, poll?: protocol.Poll): protocol.Frames
  local first: string? = s.inherited
  s.inherited = ""
  if first == "" then return protocol.frames(reader, poll) end
  return protocol.frames_of(function(): string?, string
    local given = first
    if given ~= nil then
      first = nil
      return given, ""
    end
    local chunk, why = reader:read()
    if chunk == nil then return nil, tostring(why) end
    if chunk == false then return nil, "" end
    return chunk, ""
  end, poll)
end

--- [`session.serve`]'s loop: its exit status.
local function served(s: Session, frames: protocol.Frames,
                      write: function(text: string): boolean, string): integer
  local ahead: Ahead = { body = nil }
  while true do
    local exit = s.exit
    if exit ~= nil then return exit end
    local body, trouble = next_body(frames, ahead)
    if body == nil then
      if trouble ~= "" then
        s.err("cosmic: lsp: " .. trouble)
        return 1
      end
      if s.shut_down then return 0 end
      return 1
    end
    -- The responses go out before the dependents of a changed document
    -- are checked, and each dependent's as it is checked: the editor
    -- shows them without waiting for those after.
    local sending, told = answers(s, latest(frames, ahead, body), function(): string
      local held = ""
      local read_ahead = ahead.body
      if read_ahead ~= nil then held = protocol.frame(read_ahead) end
      return held .. frames:unread()
    end)
    if told ~= nil then
      local noticed: mut {string} = { protocol.shown(2, told) }
      for _, answer in ipairs(sending) do
        noticed[#noticed + 1] = answer
      end
      sending = noticed
    end
    local more = true
    while more do
      for _, answer in ipairs(sending) do
        local sent, why = write(protocol.frame(answer))
        if not sent then
          s.err("cosmic: lsp: " .. why)
          return 1
        end
      end
      local ok, step = pcall(dependents.next, s.queue, open_of(s), function(): boolean
        return waiting(frames, ahead)
      end)
      if ok then
        sending, more = step.publications, step.checked
      else
        s.err("cosmic: lsp: " .. tostring(step))
        sending, more = {}, true
      end
    end
  end
end

--- Serves `s` the messages `reader` holds, writing each response through
--- `write`, and asking `poll`, when given, what has arrived of them
--- without waiting, between the dependents it checks, until `exit` or
--- the end of the stream, then lets go of the databases the session
--- opened. Returns the exit status: 0 after `shutdown`, at `exit` or the
--- stream's end, and 1 at an `exit` or an end with no `shutdown` before
--- it, a stream that breaks or a write that fails.
function session.serve(s: Session, reader: Stream.Reader,
                       write: function(text: string): boolean, string, poll?: protocol.Poll): integer
  local code = served(s, frames_of(s, reader, poll), write)
  hover.close(s.docs)
  check.close(s.checker)
  return code
end

return session
