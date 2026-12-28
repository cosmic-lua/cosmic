--- Schedules rechecks in `cosmic lsp` ([`internal.build.lsp.session`]) for open documents that require a changed
--- document ([`publish.dependents`]). Dependents are rechecked only if what the changed document serves them changed,
--- one at a time, and only while no message is waiting.
---
--- A module serves its dependents its served form ([`source.served`]: its stub, a template's Teal, or its source). A
--- `require` of the module reads only that form's type. Its key ([`key_of`]) is the form's tokens and their
--- positions, leaving out comments and whitespace except where they move a token. An edit that moves no token, such
--- as changing comment words or trailing spaces on a line, rechecks no dependent, while any type change changes a
--- token. Moving a token rechecks dependents even though no checker message names a place in another module today;
--- the key stays exact so a message that does is never stale. The key also includes `--- @public`, which controls who
--- may require the module ([`internal.build.lsp.graph`]), and `--- @computes`, which a module that only computes
--- requires of it ([`lang.computes`]). In cosmic's own tree, the key also includes scope and declaration markers
--- ([`held_by`]), because a dependent is reported any error there that no marker holds.
---
--- Each module's key records what its dependents were last checked against, keyed by file. Closing a document
--- compares that key with what the module serves from the stage once closed, so a change followed by a close that
--- reverts it still rechecks dependents that were checked against the change.
---
--- A document opened with text different from its file, such as when an editor restores its buffers, serves earlier
--- open documents something different from the file they were checked against. On open, what the document serves is
--- compared with what its file serves.
---
--- An editor sends a change on each keystroke, and a dependent can take seconds to check. A dependent is therefore
--- checked only while no message is waiting to be handled or ready to be read ([`protocol.Frames`]'s `waiting`).
--- Remaining dependents are checked after that message is handled.

local AnalysisSchema = require("lang.analysis_schema")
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
    --- The last key of what each open document served, by URI, and the documents still to key, by URI: "open" for a
    --- newly opened document, "change" for a document whose text changed since.
    served: mut {string:string}
    mut keying: mut {string:string}
    --- The files of closed documents, by name, mapped to the key their dependents were last checked against, or "?"
    --- (never a valid key) if that key is not known.
    mut closing: mut {string:string}
    --- Total number of dependents checked, for tests.
    mut checked: integer
  end

  --- The result of one [`dependents.next`] step: the publications for the dependent it checked, and whether a
  --- dependent was checked.
  record Step
    publications: {string}
    checked: boolean
  end
end

local type Queue = dependents.Queue

--- Returns an empty session queue.
function dependents.new(): Queue
  return { due = {}, waiting = {}, queued = {}, served = {}, keying = {}, closing = {}, checked = 0 }
end

--- Returns the comments in `text` that contain a scope or declaration marker ([`lang.markers`]), each prefixed with
--- its line number and taken from the line's first `--`, because words before a marker affect whether it counts as
--- one. This includes more lines than hold errors reported to dependents, such as a marker in a function body or text
--- inside a string.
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

--- Returns the key for what file `name` serves to modules that require it, using `open` for open document texts
--- ([`source.Open`]). The key covers its tokens and their positions, whether it declares itself open or compute-only,
--- and in cosmic's own tree its markers. Returns "" if the stage does not list `name` as a module (no `require` reads
--- it).
local function key_of(checker: check.Checker, name: string, open: source.Open): string
  local listed = source.module(checker.source, name)
  if listed == nil then return "" end
  local served = source.served(checker.source, listed.path, open, true)
  if served == nil then return "" end
  local text = source.text_of(checker.source, name, open) or ""
  return (if AnalysisSchema.declares_open(text) then "open " else "" end) ..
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

--- Records that `document` was just opened and checked. What it serves is keyed once its diagnostics are sent
--- ([`dependents.next`]), and its dependents become due if that differs from what its file serves.
function dependents.opened(q: Queue, document: check.Document)
  drop(q, document.uri)
  q.keying[document.uri] = "open"
end

--- Records that `document`'s text changed and was just checked. Once its diagnostics are sent ([`dependents.next`]),
--- its dependents become due if what it serves changed, or if what it served before was never keyed (as happens when
--- a change arrives right after open).
function dependents.changed(q: Queue, document: check.Document)
  drop(q, document.uri)
  q.keying[document.uri] = "change"
end

--- Notes that the document `document` is closing, before the close is
--- checked: its dependents are due where what its file serves now is
--- not what they were last checked against, as [`dependents.next`] finds once the close is handled. Dependents are
--- not queued if the close rechecks every other open document ([`check.regraphs`]).
function dependents.closed(q: Queue, checker: check.Checker, document: check.Document)
  local uri = document.uri
  drop(q, uri)
  if q.due[document.name] == nil and not check.regraphs(checker, document) then
    q.closing[document.name] = q.served[uri] or "?"
  end
  q.served[uri] = nil
  q.keying[uri] = nil
end

--- Returns nil for every file, representing no open documents so the staged form is used.
local function none_open(_file: string): source.Text?
  return nil
end

--- Returns the key of what the stage serves for the newly opened `document`. Returns `now` if `document`'s text
--- matches the staged file or if the stage does not list the file.
local function staged_key(checker: check.Checker, document: check.Document, now: string): string
  local listed = source.module(checker.source, document.name)
  if listed == nil or listed.source_hash == check.hash(document) then return now end
  return key_of(checker, document.name, none_open)
end

--- Keys what each pending document serves now and marks files due if what they serve changed after an edit, a close,
--- or an open with text different from their file's.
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

--- Checks the next dependent, unless no dependents remain or `waiting` reports a waiting message. Keys any opened or
--- changed documents first, then finds the dependents of each due file in name order.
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
