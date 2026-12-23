--- When `cosmic lsp` ([`internal.build.lsp.session`]) checks again the open
--- documents that require one whose text changed ([`publish.dependents`]):
--- only where what that document serves them changed, and one at a time,
--- each only while no message waits.
---
--- What a module serves the modules that require it is its served form
--- ([`source.served`]: its stub, a template's Teal, or its source), whose
--- type is all a `require` of it reads. Its key ([`key_of`]) is
--- the form's tokens and where each is, which leaves out its comments
--- and its whitespace but where they move a token: an edit that moves
--- none, such as one to a comment's words or to the spaces ending a
--- line, checks no dependent, and any change of a type changes a token.
--- A dependent is checked again once a token moves, though no message of
--- the checker names a place in another module today: the key stays exact
--- so that one which does is never stale. The comments the key holds are
--- the line `--- @public`, which says who may require the module
--- ([`internal.build.lsp.graph`]), the line `--- @computes`, which a module
--- that only computes asks of it ([`internal.build.computes`]), and in cosmic's own tree the markers
--- of its scopes and declarations ([`held_by`]), since a dependent is told
--- of an error there that no marker holds.
---
--- What the dependents were last checked against is what was keyed of
--- the module, by its file: closing a document compares that with what
--- the module serves once closed, its stage's form, and so a change and
--- the close that reverts it, read together, still check the dependents
--- that were checked against the change.
---
--- A document opened with another text than its file's, as an editor
--- that restores its buffers opens one, serves the documents opened
--- before it something else than the file they were checked against: so
--- what it serves as it opens is compared with what its file serves.
---
--- An editor typing sends a change at each key, and a dependent can take
--- seconds to check: so a dependent is checked only while no message is
--- read and waiting, nor has arrived to be read ([`protocol.Frames`]'s
--- `waiting`), and those left are checked once that message is handled.

local AnalysisSchema = require("internal.build.analysis_schema")
local Hash = require("cosmic.hash")
local check = require("internal.build.lsp.check")
local publish = require("internal.build.lsp.publish")
local source = require("internal.build.lsp.source")
local syntax_read = require("internal.build.lsp.syntax_read")

local record dependents
  --- One session's dependents yet to check.
  record Queue
    --- The files, by name, whose served form changed since their
    --- dependents were found.
    mut due: mut {string:boolean}
    --- The dependents found, by URI, in the order they are checked, and
    --- the set of them.
    waiting: mut {string}
    queued: mut {string:boolean}
    --- The key of what each open document served when last keyed, by
    --- URI, and the documents to key yet, by URI: "open" for one just
    --- opened, "change" for one whose text changed since.
    served: mut {string:string}
    mut keying: mut {string:string}
    --- The files of the documents closed, by name, and the key their
    --- dependents were last checked against: "?", which no key is, where
    --- that is not known.
    mut closing: mut {string:string}
    --- How many dependents were checked, all told: what a test reads.
    mut checked: integer
  end

  --- What one step of [`dependents.next`] did: the publications of the
  --- dependent it checked, and whether it checked one.
  record Step
    publications: {string}
    checked: boolean
  end
end

local type Queue = dependents.Queue

--- A session's queue, with nothing due.
function dependents.new(): Queue
  return { due = {}, waiting = {}, queued = {}, served = {}, keying = {}, closing = {}, checked = 0 }
end

--- The comments of `text` that name a marker of its scopes or its
--- declarations ([`internal.build.markers`]), each from the line's first `--`,
--- since the words before a marker say whether it is one, and numbered by
--- its line. More are among them than hold an error a dependent is told of:
--- one inside a function's body, the words in a string.
local function held_by(text: string): string
  if not text:find("-- declared:", 1, true) and not text:find("-- scoped:", 1, true) then
    return ""
  end
  local out: mut {string} = {}
  local n = 0
  for line in text:gmatch("[^\n]*") do
    n = n + 1
    if line:find("-- declared:", 1, true) or line:find("-- scoped:", 1, true) then
      out[#out + 1] = tostring(n) .. ":" .. line:sub(line:find("--", 1, true) or 1)
    end
  end
  return table.concat(out, "\n")
end

--- What the file `name` serves the modules that require it, where `open`
--- gives the texts of the documents open ([`source.Open`]), as its
--- tokens and their places, whether it says it is public and that it
--- only computes, and in cosmic's own tree its markers: "" where it is no
--- module the stage lists, which no `require` reads.
local function key_of(checker: check.Checker, name: string, open: source.Open): string
  local listed = source.module(checker.source, name)
  if listed == nil then return "" end
  local served = source.served(checker.source, listed.path, open, true)
  if served == nil then return "" end
  local text = source.text_of(checker.source, name, open) or ""
  return (if AnalysisSchema.declares_public(text) then "public " else "" end) ..
    (if AnalysisSchema.declares_computes(text) then "computes " else "" end) ..
    (if source.standing(checker.source).own then held_by(text) else "" end) ..
    Hash.hex_sha256(table.concat(syntax_read.token_parts(served.text, served.file), "\0"))
end

--- Takes `uri` out of the dependents to check: its document was just
--- checked as it stands.
local function drop(q: Queue, uri: string)
  if q.queued[uri] == nil then return end
  q.queued[uri] = nil
  for i, waiting in ipairs(q.waiting) do
    if waiting == uri then
      table.remove(q.waiting, i)
      return
    end
  end
end

--- Notes that `document` was just opened and checked: what it serves is
--- keyed once its diagnostics are out ([`dependents.next`]), and its
--- dependents are due where that is not what its file serves.
function dependents.opened(q: Queue, document: check.Document)
  drop(q, document.uri)
  q.keying[document.uri] = "open"
end

--- Notes that `document`'s text changed, just checked: its dependents are
--- due where what it serves changed, as is found once its diagnostics are
--- out ([`dependents.next`]); and where what it served before was never
--- keyed, as a change read right after the open finds it.
function dependents.changed(q: Queue, document: check.Document)
  drop(q, document.uri)
  q.keying[document.uri] = "change"
end

--- Notes that the document `document` is closing, before the close is
--- checked: its dependents are due where what its file serves now is
--- not what they were last checked against, as is found once the close
--- is handled ([`dependents.next`]); but not where the close checks
--- every other open document again ([`check.regraphs`]).
function dependents.closed(q: Queue, checker: check.Checker, document: check.Document)
  local uri = document.uri
  drop(q, uri)
  if q.due[document.name] == nil and not check.regraphs(checker, document) then
    q.closing[document.name] = q.served[uri] or "?"
  end
  q.served[uri] = nil
  q.keying[uri] = nil
end

--- No document, open: what a file serves as it was staged.
local function none_open(_file: string): source.Text?
  return nil
end

--- What the stage serves of the file of `document`, just opened: the key
--- `now` of what the document serves where its text is the file's, or the
--- stage lists no such file.
local function staged_key(checker: check.Checker, document: check.Document, now: string): string
  local listed = source.module(checker.source, document.name)
  if listed == nil or listed.source_hash == check.hash(document) then return now end
  return key_of(checker, document.name, none_open)
end

--- Keys what each document to key serves now, and finds which of those
--- that changed, were closed, or were opened with another text than their
--- file's, serve their dependents something else.
local function keyed(q: Queue, o: publish.Open)
  local open = check.open_files(o.checker)
  for name, before in pairs(q.closing) do
    if key_of(o.checker, name, open) ~= before then q.due[name] = true end
  end
  q.closing = {}
  for uri, why in pairs(q.keying) do
    local document = o.documents[uri]
    if document ~= nil then
      local key = key_of(o.checker, document.name, open)
      local before = if why == "open" then staged_key(o.checker, document, key) else q.served[uri] end
      if before ~= key then q.due[document.name] = true end
      q.served[uri] = key
    end
  end
  q.keying = {}
end

--- Checks the next dependent, unless none is left to check or `waiting`
--- says a message waits. What each document opened or changed serves is
--- keyed first, then the dependents of each file due are found, in
--- order of name.
function dependents.next(q: Queue, o: publish.Open, waiting: function(): boolean): dependents.Step
  local none: dependents.Step = { publications = {}, checked = false }
  if waiting() then return none end
  keyed(q, o)
  if next(q.due) ~= nil then
    local names: mut {string} = {}
    for name in pairs(q.due) do
      names[#names + 1] = name
    end
    table.sort(names)
    q.due = {}
    for _, name in ipairs(names) do
      for _, found in ipairs(publish.dependents(o, name)) do
        if q.queued[found] == nil then
          q.queued[found] = true
          q.waiting[#q.waiting + 1] = found
        end
      end
    end
  end
  while #q.waiting > 0 do
    local uri = assert(table.remove(q.waiting, 1))
    q.queued[uri] = nil
    local document = o.documents[uri]
    if document ~= nil then
      q.checked = q.checked + 1
      return { publications = publish.again(o, document), checked = true }
    end
  end
  return none
end

return dependents
