--- Manages one editor's `cosmic lsp` session ([`internal.build.lsp`]): its open documents, the state received from
--- the editor, and its replies to messages according to the protocol lifecycle ([`internal.build.lsp.protocol`]).
---
--- What it serves:
---
--- - Diagnostics: published when a document is opened, changed, saved, or closed ([`internal.build.lsp.check`]),
---   along with any other open documents whose diagnostics change ([`internal.build.lsp.publish`]).
--- - Hover: documentation for the symbol under the cursor ([`internal.build.lsp.hover`]).
--- - Definition: where the name under the cursor is declared ([`internal.build.lsp.definition`]).
--- - Completion: names in scope at the cursor, members after `.` or `:`, modules inside `require("`
---   ([`internal.build.lsp.completion`]), and details filled in by `completionItem/resolve`.
--- - Formatting: formats a Teal file as `cosmic fix` does ([`internal.build.fix`]'s `format_text`) as one
---   whole-document edit. Returns no edit if the document is already formatted or if the formatter refuses it; on
---   refusal, the user is notified.
--- - Semantic tokens: classifies each part of a document for coloring ([`internal.build.lsp.tokens`]).
---
--- When a document's text changes what it provides to dependents, open documents that require it are rechecked one at
--- a time after its own diagnostics are published, while no other message is waiting
--- ([`internal.build.lsp.dependents`]). In a root where no build was started, only documents that require no module
--- of that root are checked ([`check.alone`]). Nothing is published for other documents, and the user is shown once
--- what to run there ([`source.outside`]). A tool not checked against its tree stages nothing and notifies the user
--- once ([`source.unchecked`]).
---
--- When [`session.Options`]'s `reenter` replaces the process with a newer tool from the tree, the session hands
--- itself over before handling any message that stages the tree (`initialized`, document open or save, or a watched
--- file change). The successor serves the same editor over the same stream with the same open documents
--- ([`internal.build.lsp.handoff`]), starting with the pending message. If a check or rebuild fails, the session
--- keeps serving and notifies the user once. If the editor supports file-watcher registration, the session registers
--- every `.tl` and `.tmpl` file at `initialized`.
---
--- A message with no method is a response to a request sent by the session itself and gets no response, regardless of
--- its id.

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
local identity = require("internal.build.identity")
local lines = require("internal.build.lsp.lines")
local protocol = require("internal.build.lsp.protocol")
local publish = require("internal.build.lsp.publish")
local real_name = require("internal.build.real_name")
local reboot = require("internal.build.reboot")
local source = require("internal.build.lsp.source")
local tokens = require("internal.build.lsp.tokens")

local record session
  --- Optional inputs for a session beyond its root, which tests can replace.
  record Options
    --- Receives error lines without a trailing newline; defaults to standard error.
    err?: function(line: string)
    --- The databases from which docs are read; defaults to [`Store.databases()`].
    store?: {Sqlite.Handle}
    --- The `built_from` value the tool carries; defaults to the running binary's ([`tree.standing`]).
    carried?: string
    --- Checks whether the tool matches the tree and replaces the process with a rebuilt binary if the running tool is
    --- older. It receives the root and a `state` callback (called only when replacing the process) that produces the
    --- session to hand off ([`internal.build.lsp.handoff`]). It returns only if it did not replace the process: nil
    --- on success, or an exit code after reporting the error if the check or rebuild failed. A listener serving
    --- multiple editors hands off no session: it stops the server (ending each session) and returns nil.
    reenter?: function(root: string, state: function(): handoff.Session): integer?
  end

  --- One editor's session: what it opened and what it was told.
  record State
    --- The workspace's root, below which a `require` is resolved.
    mut root: string
    --- The position character encoding: "utf-16" or "utf-8".
    mut encoding: string
    mut initialized: boolean
    mut shut_down: boolean
    --- Set at `exit`: the exit status the session ends with.
    mut exit: integer?
    --- The open documents, by URI.
    documents: mut {string:check.Document}
    --- Receives error lines without a trailing newline.
    err: function(line: string)
    mut checker: check.Checker
    --- Whether the editor supports file-watcher registration.
    mut watch: boolean
    --- Completion item capabilities: whether the editor accepts snippets and whether it requests an item's
    --- documentation when chosen ([`completion.Options`]).
    mut snippets: boolean
    mut lazy: boolean
    store: {Sqlite.Handle}?
    --- The `built_from` the tool carries, as [`session.Options`] has it.
    carried: string?
    mut docs: hover.Docs
    --- The dependents yet to be checked again.
    queue: dependents.Queue
    --- Whether the user was already shown that the root is not a project or that the tool was not checked against the
    --- tree. Shown once per session.
    mut told_outside: boolean
    reenter: (function(root: string, state: function(): handoff.Session): integer?)?
    --- Whether the last check or rebuild of the tool failed. The user is shown a message once per run of failures.
    mut told_stale: boolean
    --- Framed messages that a predecessor read but did not handle. The stream yields these first
    --- ([`session.handed`]).
    mut inherited: string
  end
end

local type Session = session.State

--- ID of the only request the server makes, which registers watched files. Its response is read and dropped.
local WATCH_REQUEST <const> = 1

--- Returns a function that provides the docs databases of the session in `held` for looking up names in hints.
local function hints_of(held: {Session}): function(): check.Hinted
  return function(): check.Hinted
    local s = held[1]
    if s == nil then return { databases = {}, public = {} } end
    local sources = hover.sources(s.docs)
    return { databases = sources.handles, public = sources.public }
  end
end

--- Sets `s`'s root to `root` and initializes its checker and docs.
local function checked_at(s: Session, root: string)
  s.root = root
  s.checker = check.new(root, s.err, hints_of({ s }), s.carried, s.store)
  s.docs = hover.new(root, s.checker.source, s.store, s.err)
end

--- Returns a new session serving below `root`, before `initialize`.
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

--- Returns the document named by `params`, opening it with `text` when `text` is given.
local function document_of(s: Session, params: protocol.DocumentParams, text?: string): check.Document?
  local uri = params.textDocument.uri
  local document = s.documents[uri]
  if document == nil and text ~= nil then
    local path = protocol.path_of(uri)
    local name: string? = nil
    if path ~= nil then name = protocol.below(path, s.root) end
    -- A file opened through a link to its directory is the module that the build knows by the real name. The directory is
    -- resolved, not the file, because a new file is not saved yet.
    local directory, base = (name or ""):match("^(.+)/([^/]+)$")
    if directory ~= nil and base ~= nil then
      local real = real_name.of(s.root, directory, identity.skip_input)
      if real ~= nil then name = real .. "/" .. base end
    end
    document = check.document(uri, name or path or uri, text, name == nil)
    s.documents[uri] = document
    check.opened(s.checker, document)
  elseif document ~= nil and text ~= nil then
    check.set_text(document, text)
  end
  return document
end

--- Returns the session left by `handed` for this process to serve. Open documents are reopened with the editor's
--- text, and unhandled messages from the predecessor are read first.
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

--- Returns the hover for `params`, or nil if nothing is documented there.
local function hovered(s: Session, params: protocol.DocumentParams): protocol.Hover?
  local document = document_of(s, params)
  local where = params.position
  if document == nil or where == nil then return nil end
  return hover.at(s.docs, document.text, where, s.encoding)
end

--- Returns the declaration location for the name in `params`, or nil if none is known.
local function defined(s: Session, params: protocol.DocumentParams): protocol.Location?
  local document = document_of(s, params)
  local where = params.position
  if document == nil or where == nil then return nil end
  return definition.at(s.checker, document, where, s.encoding)
end

--- Returns the completion options supported by the editor for the document `uri`.
local function options_of(s: Session, uri: string): completion.Options
  return { uri = uri, snippets = s.snippets, lazy = s.lazy, only = nil }
end

--- Returns the completions for `params`, or nil if the document is not open.
local function completed(s: Session, params: protocol.DocumentParams): protocol.CompletionList?
  local document = document_of(s, params)
  local where = params.position
  if document == nil or where == nil then return nil end
  return completion.at(s.checker, s.docs, document, where, s.encoding, options_of(s, params.textDocument.uri))
end

--- Resolves the omitted fields of the completion item in `params`. Leaves them nil if the document is not open or the
--- position has no such item.
local function resolved(s: Session, params: protocol.ResolveParams): protocol.ResolvedItem
  local data = params.data
  if data == nil then return { label = params.label, detail = nil, documentation = nil } end
  local document = s.documents[data.uri]
  if document == nil then return { label = params.label, detail = nil, documentation = nil } end
  return completion.resolve(s.checker, s.docs, document, params.label, data, s.encoding, options_of(s, data.uri))
end

--- The result of formatting a document: encoded `edits` and an optional user message in `shown`, or nil `edits` and
--- the error reason in `why`.
local record Formatted
  edits: string?
  why: string
  shown: string?
end

--- Returns the encoded formatting edits for the document in `params` and any message to show the user. Formats the
--- text held by the editor, not the file on disk, using [`internal.build.fix.format`] (treating a `.d.tl` name as a
--- declaration file, as `cosmic fix` does).
---
--- Already formatted text and names not ending in `.tl` produce no edits. Any other text produces a single edit
--- replacing the whole text, from its first character to its end position (whether or not the last line ends in a
--- newline), in the session's negotiated units. If the formatter refuses the text, returns no edits and a message
--- explaining why; an unchecked layout is never offered. Returns nil edits and a reason if the document is not open.
local function formatting(s: Session, params: protocol.DocumentParams): Formatted
  local document = document_of(s, params)
  if document == nil then return { edits = nil, why = "no such document is open", shown = nil } end
  local text = document.text
  -- Only Teal files are formatted; ignore templates and other files.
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

--- Returns the workspace root named in `params`, or nil if none is given.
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

--- Handles `initialize` and returns its response.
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

--- Returns the request that registers the files the server watches (every module a `require` may read).
local function watch_request(): string
  local params: protocol.RegistrationParams = { registrations = { {
    id = "cosmic.watch",
    method = "workspace/didChangeWatchedFiles",
    registerOptions = { watchers = { { globPattern = "**/*.tl" }, { globPattern = "**/*.tmpl" } } },
  } } }
  return '{"jsonrpc":"2.0","id":' .. tostring(WATCH_REQUEST) ..
    ',"method":"client/registerCapability","params":' .. assert(Json.encode_any(params)) .. "}"
end

--- Returns the view of `s` that [`internal.build.lsp.publish`] reads.
local function open_of(s: Session): publish.Open
  return { checker = s.checker, documents = s.documents, encoding = s.encoding }
end

--- Handles `message` and returns the encoded replies to send in order, including any response to a request.
local function handle(s: Session, message: protocol.Message): {string}
  local out: mut {string} = {}
  local method = message.method
  -- This is a response to the file-watching registration; JSON-RPC sends no reply to a response.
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
    -- The server requested whole texts, so the last change is the full document.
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
      -- An empty table encodes as a JSON object, not a list of items.
      if #found.items == 0 then
        result = '{"isIncomplete":false,"items":[]}'
      else
        result = assert(Json.encode_any(found))
      end
    end
    out[#out + 1] = protocol.response(id, result)
  elseif method == "textDocument/semanticTokens/full" then
    local document = document_of(s, params)
    -- An empty table encodes as a JSON object, not a list of numbers.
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

--- Returns true if `method` stages the tree. The session ensures the tool matches the tree before handling such a
--- message ([`reentering`]).
local function stages(method: string?): boolean
  return method == "initialized" or method == "textDocument/didOpen" or method == "textDocument/didSave" or
    method == "workspace/didChangeWatchedFiles"
end

--- Returns the session state to hand to a successor: the root, negotiated settings, open documents sorted by URI, and
--- the unhandled messages in `input`.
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

--- Keeps the tool in sync with the tree before `body` is handled, if this process can be replaced. A rebuilt tool
--- takes over and handles `body` first, so this function returns only if no replacement happened. `unanswered`
--- returns the messages read after `body` that have not been handled. Returns a message to show the user once if a
--- check or rebuild failed, or nil.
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

--- Returns the encoded reply messages for `body`, and an optional user message if the tool could not be kept in sync
--- with the tree. `unanswered` returns the messages read after `body` that have not been handled.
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
    -- Show at most one message per session: a root outside any build has no stage to leave unchecked.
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
        -- If a rebuild failed, that is why the tree is unchecked, and [`reentering`] already reported it.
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

--- Returns the URI of the document whose full new text `body` sends, or nil if `body` is not a
--- `textDocument/didChange` message.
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

--- Returns the next message to handle: the one read ahead in `ahead`, or the next message from `frames`.
local function next_body(frames: protocol.Frames, ahead: Ahead): string?, string
  local body = ahead.body
  if body ~= nil then
    ahead.body = nil
    return body, ""
  end
  return frames:next()
end

--- Returns `body`, or the last consecutive change for the same document if more changes are already buffered in
--- `frames`. Because each change holds the whole text, only the last one needs to be checked. Any message read past
--- those changes is saved in `ahead`.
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

--- Returns true if a message is waiting, either already read ahead or ready to be read.
local function waiting(frames: protocol.Frames, ahead: Ahead): boolean
  return ahead.body ~= nil or frames:waiting()
end

--- Returns a frame stream over `reader`, yielding any messages left by a predecessor first ([`session.handed`]).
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

--- Runs the main loop for [`session.serve`] and returns its exit status.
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
    -- Send responses before checking dependents of a changed document, and send each dependent's diagnostics as it is
    -- checked so the editor does not wait for the remaining ones.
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

--- Serves messages from `reader` to `s` and writes each response with `write`, until `exit` or the end of the stream.
--- Between dependent checks, calls `poll` if given to check for arrived messages without waiting. Closes the
--- session's databases before returning.
---
--- Returns the exit status: 0 if `shutdown` was received before `exit` or the end of the stream, and 1 if `exit` or
--- the end of the stream occurred without `shutdown`, or if the stream breaks or a write fails.
function session.serve(s: Session, reader: Stream.Reader,
                       write: function(text: string): boolean, string, poll?: protocol.Poll): integer
  local code = served(s, frames_of(s, reader, poll), write)
  hover.close(s.docs)
  check.close(s.checker)
  return code
end

return session
