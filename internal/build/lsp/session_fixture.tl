--- Shared test helpers for `cosmic lsp` sessions ([`internal.build.lsp.session`]): editor messages, running a session
--- against them, and reading the server's replies.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Shape = require("cosmic.shape")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local build_paths = require("internal.build.paths")
local schema = require("internal.build.schema")
local protocol = require("internal.build.lsp.protocol")
local handoff = require("internal.build.lsp.handoff")
local session = require("internal.build.lsp.session")
local source = require("internal.build.lsp.source")
local type Failure = require("cosmic.failure")

local record session_fixture
  record Failed
    code: integer
    message: string
  end

  record Place
    line: integer
    character: integer
  end

  --- The second place a diagnostic is about: the document and its range.
  record Location
    uri: string
    range: {string: Place}
  end

  record Related
    location: Location
    message: string
  end

  record Diagnostic
    --- Map of `start` and `end`, because `end` cannot be a record field name.
    range: {string: Place}
    --- 1, for an error.
    severity: integer
    message: string
    code: string?
    relatedInformation?: {Related}
  end

  --- A publication's document and diagnostics.
  record Publication
    uri: string
    diagnostics: {Diagnostic}
  end

  --- Any message the server sends, except its `result` and `params`.
  record Sent
    id: integer?
    method: string?
    error: Failed?
  end

  --- A publication of diagnostics.
  record PublishSent
    params: Publication
  end

  record Sync
    change: integer
  end

  record CompletionOptions
    triggerCharacters: {string}
    resolveProvider: boolean?
  end

  record Capabilities
    positionEncoding: string
    textDocumentSync: Sync
    hoverProvider: boolean
    definitionProvider: boolean
    completionProvider: CompletionOptions
    documentFormattingProvider?: boolean
  end

  record Info
    name: string
  end

  record Initialized
    capabilities: Capabilities
    serverInfo: Info
  end

  record InitializeSent
    result: Initialized
  end

  --- The output of a session run: its exit status, the bodies of the messages it sent, its error output, its module
  --- tally, and dependent check counts in total ([`dependents.Queue`]) and per sent message when recorded. Also
  --- records how many times each document was requested to be checked (`checks`) and actually checked (`ran`), by
  --- name ([`internal.build.lsp.check`]).
  record Ran
    code: integer
    sent: {string}
    err: string
    tally: source.Tally
    dependents: integer
    checked: {integer}
    checks: {string:integer}
    ran: {string:integer}
  end

  mut SHUTDOWN: string
  mut EXIT: string
end

local type Diagnostic = session_fixture.Diagnostic
local type Ran = session_fixture.Ran

local SENT <const>: Shape.Typed<session_fixture.Sent> = Shape.record_of("session_fixture.Sent")
local PUBLISH_SENT <const>: Shape.Typed<session_fixture.PublishSent> = Shape.record_of("session_fixture.PublishSent")
local INITIALIZE_SENT <const>: Shape.Typed<session_fixture.InitializeSent> = Shape.record_of("session_fixture.InitializeSent")

session_fixture.SHUTDOWN = '{"jsonrpc":"2.0","id":99,"method":"shutdown"}'
session_fixture.EXIT = '{"jsonrpc":"2.0","method":"exit"}'

--- Returns `messages` (each a JSON string) framed as an editor sends them.
function session_fixture.framed(messages: {string}): string
  local out: mut {string} = {}
  for _, message in ipairs(messages) do
    out[#out + 1] = protocol.frame(message)
  end
  return table.concat(out)
end

--- Returns each message body framed in `bytes`.
function session_fixture.bodies(bytes: string): {string}
  local frames = protocol.frames(Stream.from_string(bytes))
  local out: mut {string} = {}
  while true do
    local body, trouble = frames:next()
    if body == nil then
      assert(trouble == "", trouble)
      return out
    end
    out[#out + 1] = body
  end
end

--- Returns a copy of `tally`'s current counts.
local function copied(tally: source.Tally): source.Tally
  return { database_stubs = tally.database_stubs, made_stubs = tally.made_stubs,
    sources = tally.sources, templates = tally.templates,
    whole_splices = tally.whole_splices, stages = tally.stages, reopened = tally.reopened,
    derived = tally.derived, member_rows = tally.member_rows, member_declarations = tally.member_declarations,
    scratch_stubs = tally.scratch_stubs, scratch_requires = tally.scratch_requires, texts_read = tally.texts_read,
    shared_parses = tally.shared_parses }
end

--- Prepares `root` so a session treats it as a built project ([`rebuild.stage`]). Writes an empty projection in its
--- build directory, which docs ignore ([`docs.databases`]). Returns `root`.
function session_fixture.made_project(root: string): string
  local directory = assert(build_paths.prepare(root))
  assert(Fs.write(build_paths.under(directory).projection, ""))
  return root
end

--- Returns an in-memory database matching [`internal.build.schema`] for a standard-library module `path` with file
--- `file` and source `text`. `places` holds `{ symbol, kind, line, column, length, plain }` rows, with the last
--- element "1" for a name on an ASCII line. Optional `members` holds `{ owner, name, kind, scope, type, doc }` rows
--- for the module's types. Pass this database as a session's `store` when a test needs controlled module text,
--- places, and members instead of the real ones in [`Store.databases`].
function session_fixture.carrying(path: string, file: string, text: string, places: {{string}},
                                  members?: {{string}}): Sqlite.Handle
  local db = assert(schema.hold(assert(Sqlite.memory())))
  assert(db:run("INSERT INTO modules (path, file, kind, source_hash, key, bytecode, tests, source) " ..
      "VALUES (?1, ?2, 'module', CAST(?3 AS BLOB), x'00', x'00', '', deflate(?4))",
    { { text = path }, { text = file }, { text = Hash.hex_sha256(text) }, { text = text } }))
  for ordinal, place in ipairs(places) do
    assert(db:run("INSERT INTO places (module, ordinal, symbol, kind, line, column, length, plain) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
      { { text = path }, { text = tostring(ordinal) }, { text = place[1] or "" }, { text = place[2] or "" },
        { text = place[3] or "0" }, { text = place[4] or "0" }, { text = place[5] or "0" },
        { text = place[6] or "0" } }))
  end
  for ordinal, member in ipairs(members or {}) do
    assert(db:run("INSERT INTO members (module, ordinal, owner, name, kind, scope, type, doc) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
      { { text = path }, { text = tostring(ordinal) }, { text = member[1] or "" }, { text = member[2] or "" },
        { text = member[3] or "" }, { text = member[4] or "both" }, { text = member[5] or "" },
        { text = member[6] or "" } }))
  end
  return db
end

--- Returns an in-memory database for a module generated from a header. The module `path` has no `modules` row;
--- `places` holds the lines of the header `file` (with text `header`), and `origins` holds the header.
function session_fixture.carrying_origin(path: string, file: string, header: string, places: {{string}}): Sqlite.Handle
  local db = session_fixture.carrying("cosmic.unused", "cosmic/unused.tl", "", places)
  assert(db:exec("DELETE FROM modules"))
  assert(db:exec("UPDATE places SET module = '" .. path .. "'"))
  assert(db:run("INSERT INTO origins (module, file, sha256, source) VALUES (?1, ?2, ?3, deflate(?4))",
    { { text = path }, { text = file }, { text = Hash.hex_sha256(header) }, { text = header } }))
  return db
end

--- Creates and returns a temporary directory prepared as a project ([`made_project`]).
function session_fixture.project(): string
  return session_fixture.made_project((assert(Fs.mkdtemp("cosmic-lsp-"))))
end

--- A stream of pre-framed message `batches` that calls `between` with the batch number after the session finishes
--- reading a batch and asks for more. Simulates an editor sending messages over time within one [`session.serve`].
local class Batches is Stream.Reader
  batches: {string}
  mut following: integer
  mut rest: string
  between: function(after: integer)

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if self.rest == "" then
      local batch = self.batches[self.following]
      if batch == nil then return false end
      if self.following > 1 then self.between(self.following - 1) end
      self.following = self.following + 1
      self.rest = batch
    end
    local n = #self.rest
    if max_bytes ~= nil and max_bytes < n then n = max_bytes end
    local piece = self.rest:sub(1, n)
    self.rest = self.rest:sub(n + 1)
    return piece
  end

  function close(self): (true) | (nil, Failure)
    return true
  end

  --- Reads and discards `n` bytes.
  function skip(self, n: integer): (true) | (nil, Failure)
    local left = n
    while left > 0 do
      local piece, trouble = self:read(left)
      if piece == nil then return nil, Failure.new(tostring(trouble)) end
      if piece == false then return nil, Failure.new("") end
      left = left - #piece
    end
    return true
  end
end

--- A session being served, along with the messages and error lines it has produced so far.
local record Serving
  session: session.State
  wrote: mut {string}
  complaints: mut {string}
end

--- Returns a fresh serving state at `root`, reading docs from `store` if given and using `carried` as the tool's
--- `built_from`.
local function begin(root: string, store?: {Sqlite.Handle}, carried?: string): Serving
  local complaints: mut {string} = {}
  return {
    session = session.new(root, {
      err = function(line: string) complaints[#complaints + 1] = line end,
      store = store,
      carried = carried,
    }),
    wrote = {},
    complaints = complaints,
  }
end

--- Returns the run summary for `serving` after [`session.serve`] returns `code`. `checked` records how many
--- dependents were checked as each message was sent.
local function ran_of(serving: Serving, code: integer, checked: {integer}): Ran
  local s = serving.session
  return { code = code, sent = session_fixture.bodies(table.concat(serving.wrote)),
    err = table.concat(serving.complaints, "\n"), tally = copied(s.checker.source.tally),
    dependents = s.queue.checked, checked = checked, checks = s.checker.checks, ran = s.checker.ran }
end

--- Serves `reader` to `serving`'s session and returns its exit status. Passes `arrived` as the poll function and
--- calls `after` after each message sent.
local function serve(serving: Serving, reader: Stream.Reader, arrived?: protocol.Poll,
                     after?: function()): integer
  return session.serve(serving.session, reader, function(text: string): boolean, string
    serving.wrote[#serving.wrote + 1] = text
    if after ~= nil then after() end
    return true, ""
  end, arrived)
end

--- Runs a session at `root` over `batches` in one stream, calling `between` after each batch except the last, and
--- returns the result. Reads docs from `store` if given.
function session_fixture.served_between(root: string, batches: {{string}},
                                        between: function(after: integer), store?: {Sqlite.Handle}, carried?: string): Ran
  local framed: mut {string} = {}
  for _, messages in ipairs(batches) do
    framed[#framed + 1] = session_fixture.framed(messages)
  end
  local reader: Batches = { batches = framed, following = 1, rest = "", between = between }
  local serving = begin(root, store, carried)
  return ran_of(serving, serve(serving, reader), {})
end

--- Runs a session at `root` on `messages` and returns the result. Reads docs from `store` if given.
function session_fixture.served(root: string, messages: {string}, store?: {Sqlite.Handle}, carried?: string): Ran
  local serving = begin(root, store, carried)
  return ran_of(serving, serve(serving, Stream.from_string(session_fixture.framed(messages))), {})
end

--- Runs a session at `root` on `messages` with `reenter` ([`session.Options`]) to keep the tool in sync with the
--- tree, and returns the result. If `resumed` is given, resumes that handed-off session ([`session.handed`]) instead,
--- handling its inherited messages before `messages`.
function session_fixture.served_holding(root: string, messages: {string},
                                        reenter: function(root: string, state: function(): handoff.Session): integer?,
                                        resumed?: handoff.Session): Ran
  local complaints: mut {string} = {}
  local options: session.Options = {
    err = function(line: string) complaints[#complaints + 1] = line end,
    reenter = reenter,
  }
  local s: session.State
  if resumed ~= nil then
    s = session.handed(resumed, options)
  else
    s = session.new(root, options)
  end
  local serving: Serving = { session = s, wrote = {}, complaints = complaints }
  return ran_of(serving, serve(serving, Stream.from_string(session_fixture.framed(messages))), {})
end

--- Serves `messages` to a session at `root` and returns its responses. Between checking dependents, `arrived`
--- receives how many dependents have been checked and returns any message that has arrived since, modeling what an
--- editor sends while the session checks ([`protocol.Poll`]). The result records how many dependents were checked as
--- each message was sent.
function session_fixture.served_arriving(root: string, messages: {string},
                                         arrived: function(checked: integer): string?): Ran
  local serving = begin(root)
  local checked: mut {integer} = {}
  local code = serve(serving, Stream.from_string(session_fixture.framed(messages)),
    function(): string?, string
      local message = arrived(serving.session.queue.checked)
      if message == nil then return nil, "" end
      return protocol.frame(message), ""
    end,
    function() checked[#checked + 1] = serving.session.queue.checked end)
  return ran_of(serving, code, checked)
end

--- Returns a function that serves one batch of messages after another to a session at `root`, as an editor sends them
--- with time between. Each call returns all that the session has sent.
function session_fixture.serving(root: string): function(messages: {string}): Ran
  local serving = begin(root)
  return function(messages: {string}): Ran
    local code = serve(serving, Stream.from_string(session_fixture.framed(messages)))
    return ran_of(serving, code, {})
  end
end

--- Decodes the message `body` into the fields that tests read.
function session_fixture.sent(body: string): session_fixture.Sent
  return (assert(SENT:decode_into(body)))
end

--- Decodes the `initialize` response `body` into the fields that tests read.
function session_fixture.initialized(body: string): session_fixture.Initialized
  return (assert(INITIALIZE_SENT:decode_into(body))).result
end

--- Returns the body of the message in `ran` that responds to request `id`.
function session_fixture.answer(ran: Ran, id: integer): string
  for _, body in ipairs(ran.sent) do
    local sent = session_fixture.sent(body)
    -- A request the server makes has a method; a response has none.
    if sent.id == id and sent.method == nil then return body end
  end
  error("no answer to request " .. tostring(id) .. ": " .. table.concat(ran.sent, "\n") .. ran.err)
end

--- Returns the error code that the message `body` responds with.
function session_fixture.failed(body: string): integer
  local why = assert(session_fixture.sent(body).error, body)
  return why.code
end

--- Returns the publications that `ran` sent, in order.
function session_fixture.publications(ran: Ran): {session_fixture.Publication}
  local out: mut {session_fixture.Publication} = {}
  for _, body in ipairs(ran.sent) do
    if session_fixture.sent(body).method == "textDocument/publishDiagnostics" then
      out[#out + 1] = assert(PUBLISH_SENT:decode_into(body)).params
    end
  end
  return out
end

--- Returns the diagnostics from each publication that `ran` sent, in order.
function session_fixture.published(ran: Ran): {{Diagnostic}}
  local out: mut {{Diagnostic}} = {}
  for _, publication in ipairs(session_fixture.publications(ran)) do
    out[#out + 1] = publication.diagnostics
  end
  return out
end

--- Returns the messages of `diagnostics`, one per line.
function session_fixture.messages_of(diagnostics: {Diagnostic}): string
  local out: mut {string} = {}
  for _, diagnostic in ipairs(diagnostics) do
    out[#out + 1] = diagnostic.message
  end
  return table.concat(out, "\n")
end

--- Returns the diagnostics from publication `n` that `ran` sent.
function session_fixture.nth(ran: Ran, n: integer): {Diagnostic}
  return (assert(session_fixture.published(ran)[n], "no publication " .. tostring(n)))
end

--- Returns the diagnostic count of each publication that `ran` sent, in order, separated by commas: "1,0" for one
--- then none.
function session_fixture.counts(ran: Ran): string
  local out: mut {string} = {}
  for _, diagnostics in ipairs(session_fixture.published(ran)) do
    out[#out + 1] = tostring(#diagnostics)
  end
  return table.concat(out, ",")
end

--- Returns the single diagnostic in `diagnostics`.
function session_fixture.only(diagnostics: {Diagnostic}): Diagnostic
  assert(#diagnostics == 1, session_fixture.messages_of(diagnostics))
  return assert(diagnostics[1])
end

--- Returns the start or end position of `diagnostic`, selected by `side` ("start" or "end").
function session_fixture.edge(diagnostic: Diagnostic, side: string): session_fixture.Place
  return assert(diagnostic.range[side])
end

--- Returns the methods of the requests that the session itself sent in `ran`.
function session_fixture.requests(ran: Ran): {string}
  local out: mut {string} = {}
  for _, body in ipairs(ran.sent) do
    local sent = session_fixture.sent(body)
    local method = sent.method
    if method ~= nil and sent.id ~= nil then out[#out + 1] = method end
  end
  return out
end

--- Returns the JSON-encoded `file:` URI for `name` below `root`.
local function uri(root: string, name: string): string
  return Json.quote("file://" .. root .. "/" .. name)
end

function session_fixture.initialize(root: string, capabilities?: string): string
  return '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":' ..
    Json.quote("file://" .. root) .. ',"capabilities":' .. (capabilities or "{}") .. "}}"
end

function session_fixture.open(root: string, name: string, text: string): string
  return '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":' ..
    uri(root, name) .. ',"languageId":"teal","version":1,"text":' .. Json.quote(text) .. "}}}"
end

function session_fixture.change(root: string, name: string, text: string): string
  return '{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":' ..
    uri(root, name) .. ',"version":2},"contentChanges":[{"text":' .. Json.quote(text) .. "}]}}"
end

--- Returns a change notification for document `name` under `root` that sends each text in `texts` whole.
function session_fixture.changes(root: string, name: string, texts: {string}): string
  local quoted: mut {string} = {}
  for _, text in ipairs(texts) do
    quoted[#quoted + 1] = '{"text":' .. Json.quote(text) .. "}"
  end
  return '{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":' ..
    uri(root, name) .. ',"version":2},"contentChanges":[' .. table.concat(quoted, ",") .. "]}}"
end

function session_fixture.close(root: string, name: string): string
  return '{"jsonrpc":"2.0","method":"textDocument/didClose","params":{"textDocument":{"uri":' ..
    uri(root, name) .. "}}}"
end

function session_fixture.save(root: string, name: string): string
  return '{"jsonrpc":"2.0","method":"textDocument/didSave","params":{"textDocument":{"uri":' ..
    uri(root, name) .. "}}}"
end

--- Returns a notification that the file `name` under `root` changed on disk.
function session_fixture.changed_on_disk(root: string, name: string): string
  return '{"jsonrpc":"2.0","method":"workspace/didChangeWatchedFiles","params":{"changes":[{"uri":' ..
    uri(root, name) .. ',"type":2}]}}'
end

--- Returns a request with `id` and `method` for document `name` under `root` at `line` and `character`.
function session_fixture.at(id: integer, method: string, root: string, name: string, line: integer,
                            character: integer): string
  return '{"jsonrpc":"2.0","id":' .. tostring(id) .. ',"method":"' .. method ..
    '","params":{"textDocument":{"uri":' .. uri(root, name) .. '},"position":{"line":' ..
    tostring(line) .. ',"character":' .. tostring(character) .. "}}}"
end

function session_fixture.format(id: integer, root: string, name: string): string
  return '{"jsonrpc":"2.0","id":' .. tostring(id) .. ',"method":"textDocument/formatting",' ..
    '"params":{"textDocument":{"uri":' .. uri(root, name) .. '},"options":{"tabSize":2,"insertSpaces":true}}}'
end

return session_fixture
