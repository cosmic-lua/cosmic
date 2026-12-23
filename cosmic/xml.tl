--- XML text as a stream of events: a reader over expat.
---
---     local p <close> = assert(Xml.parser())
---     local first = assert(p:feed('<a href="x">hi'))
---     -- { { kind = "start", name = "a", attributes = { href = "x" } } }
---     local rest = assert(p:feed("</a>"))
---     -- { { kind = "text", text = "hi" }, { kind = "end", name = "a" } }
---     assert(p:finish())
---
--- A parser takes the text a chunk at a time, split anywhere, and returns
--- each chunk with events in document order: those it completes, or
--- fewer. An event may come with a later chunk than the one that
--- completes it, and every one has come once `finish` returns: expat
--- puts off reading again a token a chunk left open until the text it
--- holds has doubled, so a large token fed in small chunks costs linear
--- time, not quadratic. A parser made `eager` reads it again at every
--- chunk instead, so each chunk returns every event it completes, which
--- a protocol that waits for a reply element before it sends more
--- needs. A run of character data is one `text` event however the
--- chunks split it: it is held back, whole, until markup follows it or
--- the input ends, and a run longer than `max_text` bytes is refused.
--- CDATA
--- sections, character references and the predefined and declared
--- entities are read into the text they stand for, and the text is
--- UTF-8, whatever encoding the document declares (UTF-8, UTF-16,
--- ISO-8859-1 or US-ASCII). A name is returned as written: `p:x` stays
--- `p:x` unless the parser was asked for namespaces, when an element's
--- or attribute's name in one is `{uri}local`, Clark's notation, or for
--- local names, when it is `x`; either way a prefix with no declaration
--- is refused.
---
--- What is refused, naming `line N, column M` (both from 1; a column
--- counts characters): text that is not well-formed XML, a run of text
--- past `max_text`, an encoding
--- other than the four above, an entity whose expansion grows past
--- expat's amplification limits, and a small text that repeats itself into
--- large events: a long namespace name is in the name of every element
--- under it, a DTD's default attributes in every element of their type, and
--- an entity's elements at every reference. Names and attributes may come
--- to 8 MiB in all events, or 100 times the text read so far, and there may
--- be 65,536 events, or one for each byte read. An attribute, and a
--- namespace bound, counts for 32 bytes beside its name and value. Refused
--- as well are start tags that together have more than 64 Mi (2^26)
--- attributes declared in the DTD for their elements, and 100 for each byte
--- read, whether or not a tag holds them. No external entity or DTD is ever
--- read: a reference to an external entity in content is skipped, and so is
--- one to an entity a document with an external DTD leaves undeclared, as
--- XML allows a parser that reads no DTD; one in an attribute value is
--- refused. With namespaces, a namespace name holding `}` is refused too,
--- since Clark's notation could not be read back.
---
--- A failure finishes the parser, as does `finish`, a raise inside a
--- call (out of memory), or closing it: `feed` and `finish` raise on a
--- finished parser, and on one in a call already (from a finalizer
--- that runs during it).
--- @computes

-- The raw module behind the parser lives under the reserved
-- `internal.cosmic.` namespace -- see cosmic/store.tl for why it is off
-- the public surface.
local type raw_xml = require("internal.cosmic.xml")

local raw = require("internal.cosmic.xml")
local Failure = require("cosmic.failure")

local type Stream = require("cosmic.stream")

local record Xml
  --- What an event is:
  ---
  --- - `start`: an element opens. `name` is its name and `attributes`
  ---   maps each attribute's name to its value, normalized as XML says.
  ---   An empty element (`<br/>`) is a `start` and then an `end`.
  --- - `end`: an element closes; `name` is its name.
  --- - `text`: character data, in `text`, whitespace included.
  --- - `comment`: a comment's content, between `<!--` and `-->`, in
  ---   `text`.
  --- - `instruction`: a processing instruction: `name` is its target and
  ---   `text` the rest. The XML declaration is not one.
  type Kind = raw_xml.Kind

  --- One event. A field the kind does not name is nil.
  type Event = raw_xml.Event

  --- `feed(chunk)` returns events `chunk` completes, possibly none, and
  --- possibly ones an earlier chunk completed; `finish()` says the input
  --- has ended, and returns every event not yet returned. Each returns `events, ""`, or nil and why, and finishes
  --- the parser on a failure; `finish` finishes it either way. A parser
  --- is closeable: `local p <close> = assert(Xml.parser())` frees it at
  --- the end of the scope.
  type Parser = raw_xml.Parser

  record Options
    --- Return names in a namespace as `{uri}local`.
    namespaces?: boolean
    --- Read a token a chunk left open again at every chunk, so that `feed`
    --- returns every event a chunk completes.
    eager?: boolean
    --- The longest run of text a parser holds, in bytes: 64 MiB when
    --- absent. A longer one is refused. Under 1 raises.
    max_text?: integer
    --- Return a name in a namespace as its local part alone: `x:id` and
    --- `{urn:x}id` are both `id`. Namespaces are read as with
    --- `namespaces`, so an undeclared prefix is still refused. Where two
    --- attributes of an element share a local name, the later stands.
    local_names?: boolean
  end

  --- An element read whole: its name and attributes as a `start` event
  --- holds them, and what it holds, in document order: each run of
  --- text as a string, each child element as an Element. Comments and
  --- instructions are left out.
  record Element
    --- The element's name.
    name: string
    --- Each attribute's value by its name.
    attributes: {string: string}
    --- The text runs (strings) and child elements, in document order.
    content: mut {string | Element}
  end

  --- What writes a document a batch of events at a time to a
  --- [`Stream.Writer`], as [`Xml.write`] writes it whole: what a document
  --- too large to hold whole is written through. A start tag is held until
  --- the event after it says whether it closes at once (`<name/>`), so it
  --- may wait for the next batch.
  interface DocumentWriter
    --- Writes `events`, the next of the document's in order, and hands
    --- what they complete to the target. nil and a Failure, naming the event,
    --- when they cannot belong to a document, or the target refuses; the
    --- writer is finished then, and returns the same afterward.
    write: function(DocumentWriter, events: {Event}): (true) | (nil, Failure)
    --- The document is done: writes what is held and closes the target.
    --- nil and a Failure when it is not a whole document (an element left
    --- open, or no root), or a write failed: the target is aborted then.
    --- Safe to call more than once: once the document is closed, `close`
    --- returns true and `abort` leaves it as it is.
    close: function(DocumentWriter): (true) | (nil, Failure)
    --- Abandons the document and aborts the target.
    abort: function(DocumentWriter): (true) | (nil, Failure)
  end

  --- The elements at one path of a document, each read whole as its
  --- `end` comes, from events fed a chunk at a time: what a document too
  --- large to hold whole is read through, an element at a time. One reads
  --- one document: it keeps the elements still open between calls, so
  --- after a parser fails part way, a new document takes a new one.
  interface Subtrees
    --- The elements at the path that `events` closes, in document order,
    --- possibly none. Events must come in document order, every one.
    take: function(Subtrees, events: {Event}): {Element}
  end
end

--- A parser, as [`Xml.Parser`] describes it; nil and a [`Failure`]
--- when memory runs out. Raises where [`Xml.Options`] says.
function Xml.parser(opts?: Xml.Options): (Xml.Parser) | (nil, Failure)
  local made, why: Xml.Parser?, string
  if opts == nil then
    made, why = raw.parser()
  else
    made, why = raw.parser(opts.namespaces, opts.eager, opts.max_text, opts.local_names)
  end
  if made == nil then return nil, Failure.new(why) end
  return made
end

--- `why`, a parser's words, as a [`Failure`]: one at a place in the text
--- where they begin `xml: line N, column M: `.
local function placed(why: string): Failure
  local line, column, rest = why:match("^xml: line (%d+), column (%d+): (.*)$")
  if line == nil or column == nil or rest == nil then return Failure.new(why) end
  return Failure.at("xml: " .. rest, math.tointeger(tonumber(line)) or 0, math.tointeger(tonumber(column)))
end

--- Whether the open elements `names` stand at `path`'s segments, `*`
--- standing for any one name.
local function at_path(names: {string}, path: {string}): boolean
  if #names ~= #path then return false end
  for i, segment in ipairs(path) do
    if segment ~= "*" and segment ~= names[i] then return false end
  end
  return true
end

local class PathSubtrees is Xml.Subtrees
  path: {string}
  --- The names of the open elements, outermost first.
  names: mut {string}
  --- The elements being built, outermost first: empty outside one at
  --- the path.
  building: mut {Xml.Element}

  function take(self, events: {Xml.Event}): {Xml.Element}
    local out: mut {Xml.Element} = {}
    for _, e in ipairs(events) do
      local building = self.building
      if e.kind == "start" then
        local name = e.name or ""
        self.names[#self.names + 1] = name
        if #building > 0 or at_path(self.names, self.path) then
          local element: Xml.Element = { name = name, attributes = e.attributes or {}, content = {} }
          local parent = building[#building]
          if parent ~= nil then
            parent.content[#parent.content + 1] = element
          end
          building[#building + 1] = element
        end
      elseif e.kind == "end" then
        local element = building[#building]
        if element ~= nil then
          building[#building] = nil
          if #building == 0 then out[#out + 1] = element end
        end
        self.names[#self.names] = nil
      elseif e.kind == "text" then
        local parent = building[#building]
        if parent ~= nil then
          parent.content[#parent.content + 1] = e.text or ""
        end
      end
    end
    return out
  end
end

--- What reads the elements at `path`, a `/`-separated list of names
--- from the root's (`feed/entry`), `*` standing for any one; each root
--- element when `path` is nil or "". An element is read whole once its
--- `end` comes, and the ones inside it with it, never returned apart.
function Xml.subtrees(path?: string): Xml.Subtrees
  local segments: mut {string} = {}
  for segment in (path or ""):gmatch("[^/]+") do
    segments[#segments + 1] = segment
  end
  if #segments == 0 then segments[1] = "*" end
  local made: PathSubtrees = { path = segments, names = {}, building = {} }
  return made
end

--- The root element of `text`, read whole; nil and a [`Failure`] at the
--- place it stops reading when it does not read.
function Xml.tree(text: string, opts?: Xml.Options): (Xml.Element) | (nil, Failure)
  local events, trouble = Xml.events(text, opts)
  if events == nil then return nil, trouble end
  local root = Xml.subtrees():take(events)[1]
  if root == nil then return nil, Failure.new("xml: no root element") end
  return root
end

--- The child elements of `element` named `name`, or every one when
--- `name` is nil, in document order.
function Xml.children(element: Xml.Element, name?: string): {Xml.Element}
  local out: mut {Xml.Element} = {}
  for _, item in ipairs(element.content) do
    if item is string then
      -- text, not an element
    elseif name == nil or item.name == name then
      out[#out + 1] = item
    end
  end
  return out
end

--- The first child element of `element` named `name`; nil when it has
--- none.
function Xml.child(element: Xml.Element, name: string): Xml.Element?
  for _, item in ipairs(element.content) do
    if item is string then
      -- text, not an element
    elseif item.name == name then
      return item
    end
  end
  return nil
end

--- The text `element` holds, its children's included, in document order,
--- at any depth: the walk keeps its own stack, so a document nested as
--- deep as a parse allows does not run out of the Lua one.
function Xml.text(element: Xml.Element): string
  local out: mut {string} = {}
  -- Each element under way, and the index of its next item.
  local record Frame
    element: Xml.Element
    mut at: integer
  end
  local frames: mut {Frame} = { { element = element, at = 1 } }
  while #frames > 0 do
    local frame = assert(frames[#frames])
    local item = frame.element.content[frame.at]
    if item == nil then
      table.remove(frames)
    else
      frame.at = frame.at + 1
      if item is string then
        out[#out + 1] = item
      else
        frames[#frames + 1] = { element = item, at = 1 }
      end
    end
  end
  return table.concat(out)
end

--- Every event in `text`, read whole, as one parser's `feed` and `finish`
--- return them together; nil and a [`Failure`], at the line and column
--- the parser stopped at, when it does not read.
function Xml.events(text: string, opts?: Xml.Options): ({Xml.Event}) | (nil, Failure)
  local made, trouble = Xml.parser(opts)
  if made == nil then return nil, trouble end
  local p <close> = made
  local events, feed_trouble = p:feed(text)
  if events == nil then return nil, placed(feed_trouble) end
  local last, finish_trouble = p:finish()
  if last == nil then return nil, placed(finish_trouble) end
  local all: mut {Xml.Event} = {}
  for _, e in ipairs(events) do
    all[#all + 1] = e
  end
  for _, e in ipairs(last) do
    all[#all + 1] = e
  end
  return all
end

--- An XML name of ASCII alone, as most are: it holds nothing XML cannot carry.
local ASCII_NAME <const> = "^[%a_:][%w_:%.%-]*$"

--- Whether `name` is an XML name: a letter, `_`, `:` or any character
--- past ASCII, then those, digits, `.` and `-`.
local function is_name(name: string): boolean
  if name:find(ASCII_NAME) ~= nil then return true end
  return raw.carried(name) and name:find("^[%a_:\128-\255][%w_:%.%-\128-\255]*$") ~= nil
end

--- The namespace the `xml` prefix is bound to, which no document declares.
local XML_NAMESPACE <const> = "http://www.w3.org/XML/1998/namespace"

--- The namespace of the `xmlns` attributes themselves, which no name may be in.
local XMLNS_NAMESPACE <const> = "http://www.w3.org/2000/xmlns/"

--- The prefixes a writer has bound in the elements still open, by namespace, with the
--- same prefixes as a set, since no event may name one inside the element that binds it;
--- the namespaces each open element bound, outermost first, which its end takes out; and
--- the prefixes the events declare for themselves. A namespace is bound only where no
--- open element binds it, so one map serves them all, however deep they nest.
local record Scopes
  prefixes: mut {string: string}
  generated: mut {string: boolean}
  bound: mut {mut {string}}
  declared: mut {string: boolean}
  mut next: integer
end

--- Closes the innermost scope: what it bound is bound no longer.
local function close_scope(scopes: Scopes)
  for _, uri in ipairs(assert(table.remove(scopes.bound))) do
    scopes.generated[assert(scopes.prefixes[uri])] = nil
    scopes.prefixes[uri] = nil
  end
end

--- The prefix `uri` is bound to where `scopes` stand, binding a new one in the
--- innermost scope when none is, with its declaration added to `attributes`; nil and
--- why when `uri` may not be one.
local function prefix_for(scopes: Scopes, uri: string, attributes: mut {string: string}): string?, string
  if uri == XML_NAMESPACE then return "xml", "" end
  if uri == "" or uri == XMLNS_NAMESPACE or not raw.carried(uri) then
    return nil, "no namespace a name may be in: " .. string.format("%q", uri)
  end
  local found = scopes.prefixes[uri]
  if found ~= nil then return found, "" end
  local prefix: string
  repeat
    scopes.next = scopes.next + 1
    prefix = "ns" .. tostring(scopes.next)
  until scopes.declared[prefix] == nil
  local innermost = assert(scopes.bound[#scopes.bound])
  innermost[#innermost + 1] = uri
  scopes.prefixes[uri] = prefix
  attributes["xmlns:" .. prefix] = uri
  scopes.generated[prefix] = true
  return prefix, ""
end

--- `name` as it is written where `scopes` stand: as it is, or, in Clark's
--- notation, its local part under the prefix of its namespace. Nil and why when it
--- is no name.
local function written_name(scopes: Scopes, name: string, attributes: mut {string: string}): string?, string
  if name:find(ASCII_NAME) ~= nil then return name, "" end
  local uri, local_part = name:match("^{([^}]*)}(.*)$")
  if uri == nil or local_part == nil then
    if not is_name(name) then return nil, "not an XML name: " .. string.format("%q", name) end
    return name, ""
  end
  if not is_name(local_part) or local_part:find(":", 1, true) ~= nil then
    return nil, "not an XML name: " .. string.format("%q", name)
  end
  local prefix, why = prefix_for(scopes, uri, attributes)
  if prefix == nil then return nil, why end
  return prefix .. ":" .. local_part, ""
end

local class EventWriter is Xml.DocumentWriter
  target: Stream.Writer
  --- What the events so far have written, not yet handed to `target`.
  mut out: mut {string}
  --- The open elements' names as the events give them, and as they are written.
  open: mut {string}
  written: mut {string}
  scopes: Scopes
  mut roots: integer
  --- How many events came before the batch being written.
  mut count: integer
  --- The start tag written but for its end, and its element's name as the
  --- events give it: `>` or `/>` waits on the event after it.
  mut pending?: string
  mut pending_name?: string
  --- Why the writer is finished; nil while it is not.
  mut failed?: Failure
  --- The document was written whole and the target closed.
  mut closed: boolean

  function write(self, events: {Xml.Event}): (true) | (nil, Failure)
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    local why = self:take(events)
    if why == "" then
      local text = table.concat(self.out)
      self.out = {}
      if text == "" then return true end
      local ok, trouble = self.target:write(text)
      if ok then return true end
      why = "xml: " .. tostring(trouble)
    end
    local failure = Failure.new(why)
    self.failed = failure
    return nil, failure
  end

  --- Writes `events` into `out`: "" when they all belong, else why.
  function take(self, events: {Xml.Event}): string
    local scopes = self.scopes
    -- A prefix the events name themselves, declared or in a plain name, is never
    -- bound, and one this writer has bound where the events stand is never
    -- named, so no name changes namespace.
    -- The event being written, which a refusal names; set as each is.
    local at = 0
    local function refuse(why: string): string
      return "xml: event " .. tostring(self.count + at) .. ": " .. why
    end
    -- Reserves the prefix a name uses or declares; why it may not, or "".
    local function reserve(name: string): string
      local used = name:match("^([^{:][^:]*):")
      local declared = name:match("^xmlns:(.+)$")
      for _, prefix in ipairs({ used or "", declared or "" }) do
        if prefix ~= "" then
          if scopes.generated[prefix] == true then
            return refuse("the prefix " .. prefix .. " is bound by the writer already")
          end
          scopes.declared[prefix] = true
        end
      end
      return ""
    end
    for index, e in ipairs(events) do
      at = index
      local name = e.name
      local why = if e.kind == "start" and name ~= nil and name:find(":", 1, true) ~= nil then
        reserve(name)
        else
        ""
        end
      if why ~= "" then return why end
      for attribute in pairs(e.attributes or {}) do
        if attribute:find(":", 1, true) ~= nil then
          why = reserve(attribute)
          if why ~= "" then return why end
        end
      end
    end
    for index, e in ipairs(events) do
      at = index
      local name = e.name or ""
      local text = e.text or ""
      local pending = self.pending
      if pending ~= nil then
        self.pending = nil
        if e.kind == "end" and name == self.pending_name then
          self.out[#self.out + 1] = pending .. "/>"
        else
          self.out[#self.out + 1] = pending .. ">"
          pending = nil
        end
      end
      if e.kind == "start" then
        if #self.open == 0 then
          self.roots = self.roots + 1
          if self.roots > 1 then return refuse("a second root element") end
        end
        scopes.bound[#scopes.bound + 1] = {}
        local tag, why = self:start_tag(name, e.attributes or {})
        if tag == nil then return refuse(why) end
        self.pending = tag
        self.pending_name = name
        self.open[#self.open + 1] = name
      elseif e.kind == "end" then
        local innermost = self.open[#self.open]
        if innermost == nil then return refuse("an end with no element open") end
        if innermost ~= name then
          return refuse("</" .. name .. "> closes <" .. innermost .. ">")
        end
        local element = assert(self.written[#self.written])
        self.open[#self.open] = nil
        self.written[#self.written] = nil
        close_scope(scopes)
        -- An element closed at once was written whole, `<name/>`, above.
        if pending == nil then self.out[#self.out + 1] = "</" .. element .. ">" end
      elseif e.kind == "text" then
        if #self.open == 0 then return refuse("text outside the root element") end
        if not raw.carried(text) then return refuse("text holds what XML cannot") end
        local escaped = raw.escape_text(text)
        self.out[#self.out + 1] = escaped
      elseif e.kind == "comment" then
        if not raw.carried(text) or text:find("--", 1, true) ~= nil or text:sub(-1) == "-" then
          return refuse("a comment cannot hold this text")
        end
        self.out[#self.out + 1] = "<!--" .. text .. "-->"
      else
        if not is_name(name) or name:lower() == "xml" then
          return refuse("not an instruction's target: " .. string.format("%q", name))
        end
        if not raw.carried(text) or text:find("?>", 1, true) ~= nil then
          return refuse("an instruction cannot hold this text")
        end
        self.out[#self.out + 1] = "<?" .. name .. (if text == "" then "" else " " .. text end) .. "?>"
      end
    end
    self.count = self.count + #events
    return ""
  end

  --- The start tag of the element `name`, but for its end, with the name as it
  --- is written added to `written` for the end tag. Nil and why when it cannot be
  --- written.
  function start_tag(self, name: string, attributes: {string: string}): string?, string
    local scopes = self.scopes
    local values: mut {string: string} = {}
    local element, why = written_name(scopes, name, values)
    if element == nil then return nil, why end
    local names: mut {string} = {}
    for attribute in pairs(attributes) do
      names[#names + 1] = attribute
    end
    if #names > 1 then table.sort(names) end
    local renamed = next(values) ~= nil
    for _, attribute in ipairs(names) do
      local value = assert(attributes[attribute])
      local as_written, awhy = written_name(scopes, attribute, values)
      if as_written == nil then return nil, awhy end
      if not raw.carried(value) then
        return nil, "the value of " .. attribute .. " holds what XML cannot"
      end
      if values[as_written] ~= nil then
        return nil, "two attributes written as " .. as_written
      end
      values[as_written] = value
      renamed = renamed or as_written ~= attribute
    end
    if renamed then
      -- A prefix was declared or a name written as another, so the order is new.
      names = {}
      for attribute in pairs(values) do
        names[#names + 1] = attribute
      end
      table.sort(names)
    end
    self.written[#self.written + 1] = element
    if #names == 0 then return "<" .. element, "" end
    local piece: mut {string} = { "<" .. element }
    for _, attribute in ipairs(names) do
      piece[#piece + 1] = " " .. attribute .. '="' .. raw.escape_attribute(assert(values[attribute])) .. '"'
    end
    return table.concat(piece), ""
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    local failed = self.failed
    if failed == nil then
      local unclosed = self.open[#self.open]
      if unclosed ~= nil then
        failed = Failure.new("xml: <" .. unclosed .. "> is not closed")
      elseif self.roots == 0 then
        failed = Failure.new("xml: no root element")
      else
        self.failed = Failure.new("xml: the writer is closed")
        self.closed = true
        return self.target:close()
      end
      self.failed = failed
    end
    -- The document is refused already: an abort that fails adds nothing to say.
    local _, _ = self.target:abort()
    return nil, failed
  end

  function abort(self): (true) | (nil, Failure)
    -- What was closed is written: there is nothing left to abandon.
    if self.closed then return true end
    if self.failed == nil then self.failed = Failure.new("xml: the writer is abandoned") end
    return self.target:abort()
  end
end

--- A writer of one document to `target`, a batch of events at a time, as
--- [`Xml.DocumentWriter`] describes it and [`Xml.write`] writes a document whole.
function Xml.writer(target: Stream.Writer): Xml.DocumentWriter
  local made: EventWriter = {
    target = target, out = {}, open = {}, written = {},
    scopes = { prefixes = {}, generated = {}, bound = {}, declared = {}, next = 0 }, roots = 0, count = 0,
    pending = nil, pending_name = nil, failed = nil, closed = false,
  }
  return made
end

--- What [`Xml.write`] writes to: the pieces, held in memory.
local class Collected is Stream.Writer
  parts: mut {string}

  function write(self, data: string): (true) | (nil, Failure)
    self.parts[#self.parts + 1] = data
    return true
  end

  function close(self): (true) | (nil, Failure)
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return true
  end
end

--- `events`, such as a parser's `feed` returns, written as an XML document
--- in UTF-8, which a parser reads back to the same events: an element with
--- nothing in it as `<name/>`, its attributes sorted by name. A name in
--- Clark's notation, `{uri}local`, the form a parser asked for namespaces
--- uses, is written under a prefix bound to its namespace: the `xml` prefix
--- for XML's own, and otherwise `ns1`, `ns2` and on, each declared with an
--- `xmlns:` attribute on the first element that needs it and used by the
--- elements inside it. A prefix the events declare or name for themselves
--- is never chosen; written a batch at a time ([`Xml.writer`]), one the
--- writer has bound in an element still open may not be named inside it.
--- nil and a [`Failure`], naming the event, when they are no document: an element
--- that is not closed, or closed by another name; no root element, or a
--- second; text outside the root; a name that is no XML name, or one in a
--- namespace no name may be in (none, or `xmlns`'s own); two attributes
--- written with one name; a comment holding `--` or ending in `-`; an
--- instruction whose target is `xml` in any case or whose text holds
--- `?>`; or a string that is not UTF-8 or holds a character XML cannot
--- carry, even as a reference.
function Xml.write(events: {Xml.Event}): (string) | (nil, Failure)
  local collected: Collected = { parts = {} }
  local w = Xml.writer(collected)
  local ok, why = w:write(events)
  if not ok then return nil, why end
  local closed, close_why = w:close()
  if not closed then return nil, close_why end
  return table.concat(collected.parts)
end

return Xml
