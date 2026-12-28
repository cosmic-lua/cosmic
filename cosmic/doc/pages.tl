--- Page rendering for [`cosmic.doc`]: an entry's heading, its type's source, and its own and inherited members. Use
--- [`cosmic.doc`] directly; this module is separate only to keep [`cosmic.doc`] smaller.

local type Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local alias_members = require("internal.cosmic.alias_members")
local link_text = require("internal.cosmic.link_text")
local symbols = require("internal.cosmic.symbols")
local Types = require("cosmic.doc.types")
local Examples = require("cosmic.doc.examples")
local Search = require("cosmic.doc.search")
local Usage = require("cosmic.doc.usage")
local type View = Types.View
local type Example = Types.Example
local type Entry = Types.Entry
local EXAMPLES_SHOWN = Examples.EXAMPLES_SHOWN
local NOTE_LIMIT = Search.NOTE_LIMIT
local across = Usage.across
local clipped = Search.clipped
local columns = Examples.columns
local command_of = Usage.command_of
local declared_in = Search.declared_in
local docs_command = Usage.docs_command
local effective_counts = Usage.effective_counts
local entries_of = Examples.entries_of
local entry_module = Usage.entry_module
local example_of = Search.example_of
local examples_for = Examples.examples_for
local first_sentence = Search.first_sentence
local has_docs = Search.has_docs
local heading = Search.heading
local is_call = Search.is_call
local listed = Search.listed
local members_of = Search.members_of
local ranked_examples = Search.ranked_examples
local shape = Search.shape
local shown_source = Examples.shown_source
local text = Examples.text
local used_as = Usage.used_as

local record Pages
  type Entry = Entry
  type View = View
end

--- The declaring record or enum of a member's source symbol:
--- [`Child.Options.fds`] is under [`Child.Options`].
local function parent_of(symbol: string): string
  return symbol:match("^(.*)%.[^.]*$") or ""
end

--- The last name of a dotted `symbol`: all of it when it has no dot.
local function last_name(symbol: string): string
  return (assert(symbol:match("([^.]*)$"), "the pattern [^.]*$ matches the empty text"))
end

--- A record's field, or an enum's value, on one line: as declared, then
--- the first sentence of what it says.
local function member_line(member: Entry, limit?: integer): string
  local note = first_sentence(member.text)
  if limit ~= nil then
    note = clipped(note, limit)
  end
  return member.signature .. (if note ~= "" then " -- " .. note else "" end)
end

--- Returns true if a module page prefers call `a` over `b` when pointing to a member page: one with an example beats
--- one without, then the more used wins.
local function points_better(a: Entry, b: Entry): boolean
  if (a.examples > 0) ~= (b.examples > 0) then
    return a.examples > 0
  end
  return a.uses > b.uses
end

--- Returns the first row `sql` finds in any database of `view`. Each database is read whole, even for non-public
--- rows, because a public alias or base can point to a record that is not itself a public symbol.
local function first_declared(view: View, sql: string,
                              args: {Sqlite.Value}): (Entry | false) | (nil, Failure)
  for _, db in ipairs(view.databases) do
    local documented, documented_trouble = has_docs(db)
    if documented == nil then
      return nil, documented_trouble
    end
    if documented then
      local rows, trouble = db:rows(sql, args)
      if rows == nil then
        return nil, trouble
      end
      local first = entries_of(rows)[1]
      if first ~= nil then return first end
    end
  end
  return false
end

--- Returns the fields, methods, metamethods, values and types declared directly under `target` in its own module,
--- excluding any `_...` name that is not a metamethod. These are the members a type alias or base record hands to its
--- users.
local function members_under(view: View, target: Entry): ({Entry}) | (nil, Failure)
  local out: mut {Entry} = {}
  for _, db in ipairs(view.databases) do
    local documented, documented_trouble = has_docs(db)
    if documented == nil then
      return nil, documented_trouble
    end
    if documented then
      local rows, trouble = db:rows(
        "SELECT " .. columns .. " FROM docs d WHERE d.module = ?1 AND " ..
          "((d.kind IN ('field', 'value', 'metamethod', 'record', 'interface', 'enum') AND d.source_symbol GLOB ?2) OR " ..
          "(d.kind = 'method' AND d.source_symbol GLOB ?3)) ORDER BY d.id",
        { text(target.module), text(target.source_symbol .. ".*"), text(target.source_symbol .. ":*") })
      if rows == nil then
        return nil, trouble
      end
      for _, member in ipairs(entries_of(rows)) do
        -- A class's method is `Lid:open`; as a member it is `Lid.open`.
        if member.kind == "method" then
          member.source_symbol = member.source_symbol:gsub(":([^:.]*)$", ".%1")
        end
        local name = last_name(member.source_symbol)
        if parent_of(member.source_symbol) == target.source_symbol and
            (name:sub(1, 1) ~= "_" or member.kind == "metamethod") then
          out[#out + 1] = member
        end
      end
      if #out > 0 then
        return out
      end
    end
  end
  return out
end

--- The rows of `view` that [`internal.cosmic.alias_members`] follows a
--- declaration through, each read from whichever database holds it.
function Pages.type_source(view: View): alias_members.Source<Entry>
  local types = "(d.kind IN ('record', 'interface', 'enum') OR d.signature GLOB 'type * = *') "
  return {
    declared = function(module: string, name: string): (Entry | false) | (nil, Failure)
      return first_declared(view,
        "SELECT " .. columns .. " FROM docs d WHERE d.module = ?1 AND d.source_symbol = ?2 " ..
          "AND " .. types .. "ORDER BY d.id LIMIT 1",
        { text(module), text(name) })
    end,
    exported = function(module: string, name: string): (Entry | false) | (nil, Failure)
      -- The module's record hands out its own `Item` (`items.Item`), not a type `Item` its file declares beside it.
      return first_declared(view,
        "SELECT " .. columns .. " FROM docs d WHERE d.module = ?1 AND d.symbol = ?2 " ..
          "AND d.exported = 1 AND " .. types .. "ORDER BY d.source_symbol = d.symbol, d.id LIMIT 1",
        { text(module), text(name) })
    end,
    bound = function(module: string, name: string): (string | false) | (nil, Failure)
      local cached = view.bound
      if cached ~= nil then
        local held = cached[module .. "\n" .. name]
        if held == nil then return false end
        return held
      end
      local bound: mut {string: string} = {}
      for _, db in ipairs(view.databases) do
        local ok, trouble = symbols.add_bound(bound, db, "")
        if not ok then
          return nil, trouble
        end
      end
      view.bound = bound
      local read = bound[module .. "\n" .. name]
      if read == nil then return false end
      return read
    end,
    under = function(target: Entry): ({Entry}) | (nil, Failure)
      return members_under(view, target)
    end,
    as_member = function(owner: Entry, member: Entry, name: string, alias?: string): Entry
      return { module = owner.module, symbol = owner.symbol .. "." .. name,
        source_symbol = owner.source_symbol .. "." .. name, exported = true,
        kind = if alias ~= nil then "field" else member.kind end, signature = alias or member.signature,
        text = member.text, file = member.file, line = member.line, uses = member.uses, links = member.links,
        examples = member.examples, related = member.related }
    end,
  }
end
local type_source = Pages.type_source

--- Formats a call for a list line as its name and signature (`Fs.read(path: string): string`). A field whose type is
--- a named function type is formatted as declared (`Top.handle: Handler`). A method is named with its type
--- (`Handle:exec(self, sql: string)`), which its signature leaves out.
function Pages.call_line(item: Entry): string
  local line = shape(item):gsub("^function ", "")
  local name, rest = line:match("^([%w_]+)([<(].*)$")
  if name ~= nil and rest ~= nil and item.source_symbol:match("[.:]([%w_]+)$") == name then
    return item.source_symbol .. rest
  end
  if item.kind ~= "field" or line ~= "field " .. item.source_symbol then return line end
  local parent = parent_of(item.source_symbol)
  if item.signature:match("^type ") ~= nil then
    return "type " .. (if parent ~= "" then parent .. "." else "" end) .. item.signature:sub(6)
  end
  return (if parent ~= "" then parent .. "." else "" end) .. item.signature:gsub("^mut ", "")
end
local call_line = Pages.call_line

--- Returns whether `item` is a field that is called ([`alias_members.is_call`]), or nil and a failure if a database
--- cannot be read.
function Pages.is_call_field(view: View, item: Entry): (boolean) | (nil, Failure)
  return alias_members.is_call(type_source(view), item)
end
local is_call_field = Pages.is_call_field

--- Returns whether `item` is a field a reader calls: one its module exports directly ([`Shape.into`], [`sys.read`]),
--- or a record method whose first parameter is the record (`Stream.Reader.read(Reader, ...)`). A function a record
--- holds for the module to call ([`Http.Options.dial`]) returns false. Returns nil and a failure if a database cannot
--- be read.
function Pages.is_offered(view: View, item: Entry): (boolean) | (nil, Failure)
  if item.kind ~= "field" then return false end
  local handed, trouble = used_as(view, item)
  if handed == nil then return nil, trouble end
  if (if handed ~= false then handed else item.symbol end):find(".", 1, true) ~= nil then
    local first = item.signature:match("^[%w_ ]+%??: function[^(]*%(([%w_.]+)")
    if first == "self" then first = item.signature:match("%(self: ([%w_.]+)") end
    if first == nil or last_name(first) ~= last_name(parent_of(item.source_symbol)) then
      return false
    end
  end
  return is_call_field(view, item)
end

--- Returns the parameter and return tail of method `member` on `short` (or an alias of it), omitting the receiver.
--- For `function map<T>(self, sql: string): T` or `map: function<T>(Handle, sql: string): T`, this returns
--- `<T>(sql: string): T`. The receiver parameter may have a name and type arguments
--- (`take: function(self: Holds<T>): T`). Returns nil if `member` is not a method.
local function method_tail(member: Entry, short: string): string?
  local generic, tail = member.signature:match("^function [%w_]+([^(]*)%(self%f[^%w_](.*)$")
  if generic == nil then
    local called: string? = nil
    generic, called = member.signature:match("^[%w_]+: function([^(]*)%((.*)$")
    if called ~= nil then
      tail = called:gsub("^self: ", ""):match("^" .. short .. "%f[^%w_.](.*)$")
      if tail ~= nil then tail = tail:gsub("^%b<>", "") end
    end
  end
  if generic == nil or tail == nil then return nil end
  return generic .. "(" .. (if tail:sub(1, 2) == ", " then tail:sub(3) else tail end)
end

--- Returns the lines that a declaration referencing another type adds to its page: the target's fields (or values),
--- methods, metamethods, and nested types, each with its documentation. Aliases like [`Sqlite.Handle`] and
--- [`Child.Options`] list their target's members. A type that extends another, like [`Http.GetOptions`], lists
--- inherited members after its own. Returns an empty list if the declaration does not reference another type.
local function inherited_lines(view: View, entry: Entry): ({string}) | (nil, Failure)
  local lines: mut {string} = {}
  local references: {string} = {}
  if entry.symbol ~= "" then references = alias_members.references(entry) end
  if #references == 0 then
    return lines
  end
  local own: mut {string: boolean} = {}
  if entry.kind == "record" or entry.kind == "interface" then
    local mine, mine_trouble = members_under(view, entry)
    if mine == nil then
      return nil, mine_trouble
    end
    for _, member in ipairs(mine) do
      own[last_name(member.source_symbol)] = true
    end
  end
  local inherited = if (entry.kind == "record" or entry.kind == "interface") then "inherited " else "" end
  local fields: mut {string} = {}
  local methods: mut {string} = {}
  local metamethods: mut {string} = {}
  local types: mut {string} = {}
  local values: mut {string} = {}
  for _, reference in ipairs(references) do
    local handed, handed_trouble = alias_members.handed(type_source(view), entry, reference)
    if handed == nil then
      return nil, handed_trouble
    end
    for _, from in ipairs(handed) do
      local short = last_name(from.target.source_symbol)
      local taken: mut {string} = {}
      for _, member in ipairs(from.members) do
        local name = last_name(member.source_symbol)
        if own[name] ~= true then
          taken[#taken + 1] = name
          local note = first_sentence(member.text)
          local tail = method_tail(member, short)
          if member.kind == "value" then
            values[#values + 1] = "    " .. member_line(member)
          elseif member.kind == "metamethod" then
            metamethods[#metamethods + 1] = "    " .. member_line(member)
          elseif alias_members.is_type(member) then
            types[#types + 1] = "    " .. member_line(member)
          elseif tail ~= nil then
            methods[#methods + 1] = "    " .. name .. tail .. (if note ~= "" then " -- " .. note else "" end)
          else
            fields[#fields + 1] = "    " .. member_line(member)
          end
        end
      end
      -- A member from an earlier type shadows one with the same name in a later type, as in [`alias_members.named`].
      for _, name in ipairs(taken) do
        own[name] = true
      end
    end
  end
  local function emit(title: string, rows: {string})
    if #rows > 0 then
      if #lines > 0 then lines[#lines + 1] = "" end
      lines[#lines + 1] = "  " .. title
      for _, row in ipairs(rows) do
        lines[#lines + 1] = row
      end
    end
  end
  emit(inherited .. "values:", values)
  emit(inherited .. "fields:", fields)
  emit(inherited .. "methods:", methods)
  emit(inherited .. "metamethods:", metamethods)
  emit(inherited .. "types:", types)
  return lines
end

--- Note length limits for a compact page, longest first. Each page uses the longest limit that fits within its size.
local COMPACT_NOTES <const>: {integer} = { NOTE_LIMIT, 70, 45, 0 }

--- Returns what the module of `entry` offers: its calls, then the full names of its types. Returns nil and a failure
--- if a database cannot be read.
function Pages.offered(view: View, entry: Entry): ({Entry}, {string}) | (nil, Failure)
  local declared, trouble = across(view, function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
    return declared_in(db, public, entry.module)
  end, entry_module)
  if declared == nil then return nil, trouble end
  local members, members_trouble = across(view, function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
    return members_of(db, public, entry.module)
  end, entry_module)
  if members == nil then return nil, members_trouble end
  local calls: mut {Entry} = {}
  local kinds: mut {string} = {}
  local named: mut {string: boolean} = {}
  for _, item in ipairs(declared) do
    if is_call(item) then
      calls[#calls + 1] = item
      named[item.source_symbol] = true
    elseif item.source_symbol:find(".", 1, true) ~= nil then
      kinds[#kinds + 1] = item.source_symbol
      named[item.source_symbol] = true
    end
  end
  -- The module's own record provides the rest: calls that `declared_in` omits (generic functions, or fields on a
  -- record returned as a value, as cosmic.shape does) and types declared at the top of the module
  -- (`type File = File`).
  for _, member in ipairs(members) do
    local name = member.source_symbol
    local handed, handed_trouble = used_as(view, member)
    if handed == nil then return nil, handed_trouble end
    local own = (if handed ~= false then handed else member.symbol end):find(".", 1, true) == nil
    if member.kind == "field" and own and named[name] ~= true then
      local called, called_trouble = is_call_field(view, member)
      if called == nil then return nil, called_trouble end
      if called then
        calls[#calls + 1] = member
      elseif member.signature:match("^type ") ~= nil then
        kinds[#kinds + 1] = name
      end
    end
  end
  return calls, kinds
end
local offered = Pages.offered

-- [`Doc.compact`] of a module's entry: false for a module that lists no call.
function Pages.compact(view: View, entry: Entry, most: integer): (string | false) | (nil, Failure)
  local calls, kinds = offered(view, entry)
  if calls == nil then return nil, kinds end
  local first = calls[1]
  if first == nil then return false end
  local head = heading(entry)
  local about = String.trim(link_text.unlinked(entry.text))
  about = about:match("^(.-)\n%s*\n") or about
  if about ~= "" then head = head .. "\n" .. clipped((about:gsub("%s+", " ")), most // 8) end
  local tail = "\n" .. "(print(Host.docs(" .. Json.quote(first.source_symbol) .. ")) shows one whole)"
  if #kinds > 0 then tail = "\ntypes: " .. table.concat(kinds, ", ") .. tail end
  -- Past the shortest notes, the signatures go too: every call is named, however many there are.
  local page = ""
  for _, limit in ipairs(COMPACT_NOTES) do
    local lines: mut {string} = {}
    for _, item in ipairs(calls) do
      local note = if limit > 0 then clipped(first_sentence(item.text), limit) else "" end
      lines[#lines + 1] = call_line(item) .. (if note ~= "" then " -- " .. note else "" end)
    end
    page = head .. "\n" .. table.concat(lines, "\n") .. tail
    if #page <= most then return page end
  end
  local names: mut {string} = {}
  for _, item in ipairs(calls) do
    names[#names + 1] = item.source_symbol
  end
  return head .. "\n" .. table.concat(names, ", ") .. tail
end

--- Returns a phrase stating how many places use `entry` and link to it, or "" if neither. A use of a module is a
--- `require` of it.
local function referred(entry: Entry): string
  local linked = "linked from " .. String.counted(entry.links, "place")
  if entry.uses == 0 then return if entry.links > 0 then linked else "" end end
  local used = "used in " .. String.counted(entry.uses, "place")
  return if entry.links > 0 then used .. " and linked from " .. tostring(entry.links) else used end
end

-- [`Doc.render`].
function Pages.render(view: View, entry: Entry): ({string}) | (nil, Failure)
  local first_line = heading(entry)
  local lines: mut {string} = { first_line }
  if entry.kind == "example" then
    local ex = example_of(entry)
    for line in String.lines(ex.text) do
      lines[#lines + 1] = if #line > 0 then "  " .. line else "" end
    end
    for line in String.lines(ex.source) do
      lines[#lines + 1] = if #line > 0 then "    " .. line else "" end
    end
    return lines
  end
  if entry.kind == "removed" then
    -- A name that is gone has no declaration to show, only what its
    -- module's catalog says to write instead.
    return { first_line, "  " .. entry.text }
  end
  if entry.kind == "section" then
    -- A guide's section is its heading and its text, as written.
    lines[#lines + 1] = "  " .. entry.signature
    for line in String.lines(link_text.unlinked(entry.text)) do
      lines[#lines + 1] = if #line > 0 then "  " .. line else "" end
    end
    return lines
  end
  if entry.kind == "code" then
    -- A code has no declaration, only its row: what emits it, its rule, why it holds and the fix.
    local title, rule, why, fix = entry.text:match("^([^\n]*)\nrule: ([^\n]*)\nwhy: ([^\n]*)\nfix: ([^\n]*)$")
    if title == nil or rule == nil or why == nil or fix == nil then
      return { heading(entry), "  " .. entry.text }
    end
    return { heading(entry), "  " .. title, "  rule: " .. rule, "  why: " .. why, "  fix: " .. fix }
  end
  if entry.symbol ~= "" then
    -- `local` says only how the module spelled a declaration it hands
    -- out; a caller reads it as a record like any other.
    lines[#lines + 1] = "  " .. (if entry.exported then (entry.signature:gsub("^local ", "")) else
      entry.signature end)
  end
  if #entry.related > 0 then
    lines[#lines + 1] = "  related search examples:"
    for _, ex in ipairs(entry.related) do
      lines[#lines + 1] = "  example " .. ex.name .. " (" .. ex.file .. ":" ..
        tostring(ex.line) .. "):"
      for line in String.lines(ex.text) do
        lines[#lines + 1] = if #line > 0 then "  " .. line else "" end
      end
      for line in String.lines(ex.source) do
        lines[#lines + 1] = if #line > 0 then "    " .. line else "" end
      end
    end
  end
  -- A module's signatures go right after its opening paragraph, ahead of the long prose. A reader scanning for a call
  -- sees the shapes first, and the prose after explains their shared contract.
  local index: mut {string} = {}
  -- The call named at the end of a module page as an example of how to view a member page: the most used call with an
  -- example, or else the most used call. Nil when the module lists no calls, since its first declaration may be its
  -- own record.
  local pointed: string?
  if entry.symbol == "" then
    local declared, declared_trouble = across(view,
      function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
        return declared_in(db, public, entry.module)
      end, entry_module)
    if declared == nil then
      return nil, declared_trouble
    end
    local counted, count_trouble = effective_counts(view, declared)
    if not counted then
      return nil, count_trouble
    end
    local members, members_trouble = across(view,
      function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
        return members_of(db, public, entry.module)
      end, entry_module)
    if members == nil then
      return nil, members_trouble
    end
    local under: mut {string: mut {Entry}} = {}
    for _, member in ipairs(members) do
      local parent = parent_of(member.source_symbol)
      local held: mut {Entry} = under[parent] or {}
      under[parent] = held
      held[#held + 1] = member
    end
    -- A call the module's own record declares is listed as a function
    -- already, so it is not a field under that record as well.
    local listed_symbols: mut {string: boolean} = {}
    for _, item in ipairs(declared) do
      listed_symbols[item.symbol] = true
    end
    -- Order: the module's own record, then its functions, then nested declarations (records, enums, values).
    -- Truncating the output keeps the calls that a reader or agent wants first, followed by the records they take.
    local ordered: mut {Entry} = {}
    local function nested(item: Entry): boolean
      return not is_call(item) and item.source_symbol:find(".", 1, true) ~= nil
    end
    for _, item in ipairs(declared) do
      if not nested(item) then ordered[#ordered + 1] = item end
    end
    for _, item in ipairs(declared) do
      if nested(item) then ordered[#ordered + 1] = item end
    end
    local best: Entry?
    for _, item in ipairs(ordered) do
      if is_call(item) and (best == nil or points_better(item, best)) then best = item end
      if view.program ~= nil then
        item.uses, item.links = 0, 0
      end
      index[#index + 1] = "  " .. listed(item)
      for _, member in ipairs(under[item.source_symbol] or {}) do
        if listed_symbols[member.symbol] ~= true then
          index[#index + 1] = "    " .. member_line(member, NOTE_LIMIT)
        end
      end
    end
    pointed = if best ~= nil then best.source_symbol else nil end
  end
  -- Place the listing after the first paragraph. If that paragraph ends with a colon, place it after the indented or
  -- fenced blocks it introduces, or else after the next block, so the introduction and its example stay together.
  local text_lines: mut {string} = {}
  for line in String.lines(link_text.unlinked(entry.text)) do
    text_lines[#text_lines + 1] = line
  end
  local function code_at(from: integer): boolean
    for j = from, #text_lines do
      local text_line = text_lines[j]
      if text_line ~= nil and text_line ~= "" then
        return text_line:match("^%s") ~= nil or text_line:sub(1, 3) == "```"
      end
    end
    return false
  end
  local placed = #index == 0
  local last = ""
  local hold = false
  local fence = false
  for at, line in ipairs(text_lines) do
    if line:sub(1, 3) == "```" then fence = not fence end
    if not placed and not fence and line == "" and last ~= "" then
      if last:sub(-1) == ":" then
        hold = true
      elseif not (hold and code_at(at + 1)) then
        lines[#lines + 1] = ""
        for _, row in ipairs(index) do
          lines[#lines + 1] = row
        end
        placed = true
      end
    end
    if line ~= "" then last = line end
    lines[#lines + 1] = if #line > 0 then "  " .. line else "" end
  end
  if not placed then
    if entry.text ~= "" then lines[#lines + 1] = "" end
    for _, row in ipairs(index) do
      lines[#lines + 1] = row
    end
  end
  if entry.symbol ~= "" and (entry.kind == "record" or entry.kind == "interface" or
      entry.kind == "enum") then
    local members, members_trouble = across(view,
      function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
        return members_of(db, public, entry.module, entry.source_symbol)
      end, entry_module)
    if members == nil then
      return nil, members_trouble
    end
    local first = true
    for _, member in ipairs(members) do
      if parent_of(member.source_symbol) == entry.source_symbol then
        if first then
          if lines[#lines] ~= "" then
            lines[#lines + 1] = ""
          end
          lines[#lines + 1] = "  " .. (if entry.kind == "enum" then "values:" else "fields:" end)
          first = false
        end
        lines[#lines + 1] = "    " .. member_line(member)
      end
    end
  end
  local inherited, inherited_trouble = inherited_lines(view, entry)
  if inherited == nil then
    return nil, inherited_trouble
  end
  if #inherited > 0 and lines[#lines] ~= "" then lines[#lines + 1] = "" end
  for _, line in ipairs(inherited) do
    lines[#lines + 1] = line
  end
  -- A command's help is data ([`cosmic.doc.types.Command`]), not prose. It is shown under its field in the order the
  -- help uses, and searched by `by_help` in [`cosmic.doc.resolve`].
  local command = command_of(view, entry)
  if command ~= nil then
    local usage, about, options, examples = command.usage, command.about, command.options, command.examples
    if usage ~= nil and usage ~= "" then
      local prefix = "  usage: "
      for line in String.lines(usage) do
        lines[#lines + 1] = prefix .. line
        prefix = "    "
      end
    end
    if about ~= nil and about ~= "" then
      for line in String.lines(about) do
        lines[#lines + 1] = "  " .. line
      end
    end
    if options ~= nil then
      lines[#lines + 1] = "  options:"
      for line in String.lines(options) do
        lines[#lines + 1] = "  " .. line
      end
    end
    if examples ~= nil and examples ~= "" then
      lines[#lines + 1] = "  examples:"
      for line in String.lines(examples) do
        lines[#lines + 1] = "  " .. line
      end
    end
  end
  if entry.symbol == "" then
    local said = referred(entry)
    if said ~= "" then lines[#lines + 1] = "  " .. said .. "; cosmic uses " .. entry.module end
  end
  if pointed ~= nil then
    lines[#lines + 1] = "  a symbol's own page has its whole doc and its examples: " .. docs_command(view) .. " " ..
      pointed
  end
  if entry.symbol ~= "" then
    local said = referred(entry)
    if said ~= "" then
      -- A member of the record that the module's value is typed as is queried with the module's name, which no other
      -- module shares.
      local used, used_trouble = used_as(view, entry)
      if used == nil then
        return nil, used_trouble
      end
      lines[#lines + 1] = "  " .. said .. "; cosmic uses " ..
        (if used ~= false then entry.module .. "." .. used else entry.source_symbol end)
    end
    local examples, examples_trouble = across(view,
      function(db: Sqlite.Handle, public: boolean): ({Example}) | (nil, Failure)
        return examples_for(db, public, entry.module, entry.source_symbol)
      end, function(_: Example): string return entry.module end)
    if examples == nil then
      return nil, examples_trouble
    end
    local more: mut {string} = {}
    for at, ex in ipairs(ranked_examples(examples, entry.source_symbol)) do
      if at > EXAMPLES_SHOWN then
        more[#more + 1] = ex.name .. " (" .. ex.file .. ":" .. tostring(ex.line) .. ")"
      else
        lines[#lines + 1] = "  example " .. ex.name .. " (" .. ex.file .. ":" ..
          tostring(ex.line) .. "):"
        for line in String.lines(ex.text) do
          lines[#lines + 1] = if #line > 0 then "  " .. line else "" end
        end
        for line in String.lines(shown_source(ex.source, entry.source_symbol)) do
          lines[#lines + 1] = if #line > 0 then "    " .. line else "" end
        end
      end
    end
    if #more > 0 then
      lines[#lines + 1] = "  " .. String.counted(#more, "more example") .. ": " ..
        table.concat(more, ", ")
    end
  end
  return lines
end

return Pages
