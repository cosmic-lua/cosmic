--- Searches a database's docs by name, words, guides, and guide sections for [`cosmic.doc`]. Use [`cosmic.doc`]
--- directly; this module is separate only to keep it smaller.

local type Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local Yaml = require("cosmic.yaml")
local link_text = require("internal.cosmic.link_text")
local symbols = require("internal.cosmic.symbols")
local Distance = require("internal.cosmic.distance")
local Types = require("cosmic.doc.types")
local Examples = require("cosmic.doc.examples")
local type Example = Types.Example
local type Entry = Types.Entry
local calls_of = Examples.calls_of
local columns = Examples.columns
local entries_of = Examples.entries_of
local example_body = Examples.example_body
local text = Examples.text

--- What [`ranked_examples`] orders an example by, each field lower first.
local record Rank
  named: integer
  calls: integer
  first: integer
  size: integer
end

--- A guide's `##` section: the heading text, its anchor (as GitHub spells one), and the lines up to the next heading.
--- Text before the first heading is not a section, because the guide's own row holds it. A `#` line inside a fence is
--- code, not a heading.
local record Section
  heading: string
  anchor: string
  body: string
end

local record Scored
  entry: Entry
  score: integer
end

local record Search
  type Entry = Entry
  type Example = Example
  type Rank = Rank
  type Section = Section
  type Scored = Scored
  STOP_WORDS: {string:boolean}
  DOC_WRITTEN: string
  CLOSEST: integer
  NOTE_LIMIT: integer
end

--- Returns `found` ordered for a reader: an example named for the symbol (`Example.read` for [`Fs.read`]) comes
--- first. Remaining examples sort by call count (most first), earliest call, shortest body, then file and line. An
--- example attaches to every symbol it calls, so one built around `truncate` also matches [`Fs.read`] and must not
--- lead its page.
function Search.ranked_examples(found: {Example}, symbol: string): {Example}
  local last = symbol:match("([%w_]+)$") or symbol
  local keys: mut {Example: Rank} = {}
  for _, ex in ipairs(found) do
    local body = example_body(ex.source)
    local calls, first = calls_of(body, symbol)
    keys[ex] = { named = if ex.name == last then 0 else 1 end, calls = -calls, first = first, size = #body }
  end
  local out: mut {Example} = {}
  for _, ex in ipairs(found) do
    out[#out + 1] = ex
  end
  table.sort(out, function(a: Example, b: Example): boolean
    local ka = assert(keys[a], "every example sorted was ranked")
    local kb = assert(keys[b], "every example sorted was ranked")
    if ka.named ~= kb.named then return ka.named < kb.named end
    if ka.calls ~= kb.calls then return ka.calls < kb.calls end
    if ka.first ~= kb.first then return ka.first < kb.first end
    if ka.size ~= kb.size then return ka.size < kb.size end
    if a.file ~= b.file then return a.file < b.file end
    return a.line < b.line
  end)
  return out
end

--- Returns the module rows for self-documenting modules whose last dotted segment is `query` (`json` for
--- `cosmic.json`, `util` for `myproj.util`), with project modules before the standard library. Modules under
--- `internal.cosmic`, test modules, and example modules are always excluded, as in [`Doc.index`], so a bare name
--- matches what a library user expects. A public source also excludes the modules it does not record as public and the
--- guides for working on the tree ([`symbols.is_public_guide`]).
function Search.modules_ending(db: Sqlite.Handle, public: boolean, query: string): ({Entry}) | (nil, Failure)
  local shown = if public then " AND (" .. symbols.public_only("d.module", true) .. " OR " ..
      symbols.guide_module("d.module") .. ")" else "" end
  local rows, trouble = db:rows(
    "SELECT " .. columns .. " FROM docs d WHERE " .. symbols.module_ending_where("d") .. shown ..
      " ORDER BY d.module LIKE 'cosmic.%', d.module, d.id",
    { text(query) })
  if rows == nil then
    return nil, trouble
  end
  return entries_of(rows)
end

--- Returns the symbol carrying the comment for a module with no documentation row of its own. For example, a
--- `cmd/<name>/main.tl` that returns a function has no record to hold its comment. `module` is the full module name.
function Search.module_symbol(db: Sqlite.Handle, public: boolean,
                              module: string): ({Entry}) | (nil, Failure)
  local rows, trouble = db:rows(
    "SELECT " .. columns .. " FROM docs d WHERE d.module = ?1 AND " ..
      symbols.shown_in(db, "d", public) .. " ORDER BY d.exported DESC, d.id LIMIT 1",
    { text(module) })
  if rows == nil then
    return nil, trouble
  end
  return entries_of(rows)
end

--- Returns `entries` without private definitions that duplicate a record field. When a record declares a function
--- field and the file defines it (`function RunDb.years`), the database holds an exported field row and a private
--- function row that supplied its signature and doc ([`internal.build.syntax_analyzer`]). Both come from one
--- declaration, so the private row is dropped, matching how links resolve ([`internal.build.symbol_index`]). Other
--- rows sharing a source symbol stay, such as each overload of a field.
local function one_per_declaration(entries: {Entry}): {Entry}
  local exported: mut {string: boolean} = {}
  for _, entry in ipairs(entries) do
    if entry.exported and entry.source_symbol ~= "" then
      exported[entry.module .. "\n" .. entry.source_symbol] = true
    end
  end
  local out: mut {Entry} = {}
  for _, entry in ipairs(entries) do
    local stood_for = not entry.exported and entry.kind == "function" and
      exported[entry.module .. "\n" .. entry.source_symbol] == true
    if not stood_for then
      out[#out + 1] = entry
    end
  end
  return out
end

--- The columns of `examples` (alias `e`) that [`example_entries`] reads, in its order.
local example_columns <const> = "e.module, e.name, e.text, e.file, e.line, e.source"

--- Converts `rows` of [`example_columns`] into entries of kind "example", each representing the worked example
--- itself.
local function example_entries(rows: Sqlite.Rows): {Entry}
  local out: mut {Entry} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = { module = row:text(1), symbol = "Example." .. row:text(2),
      source_symbol = "Example." .. row:text(2), exported = true, kind = "example",
      signature = "", text = row:text(3),
      file = row:text(4), line = row:integer(5),
      uses = 0, links = 0, examples = 0,
      related = { { name = row:text(2), text = row:text(3), file = row:text(4),
        line = row:integer(5), source = row:text(6) } },
    }
  end
  return out
end

--- Returns rows matching `query` exactly: a declared symbol ([`Fs.read`]), a symbol's last name (`read`, matching
--- every `X.read` and `X:read`), or a module's own row ([`cosmic.fs`]). Duplicate private definitions are removed
--- with [`one_per_declaration`]. If nothing matches and `query` is lowercase, returns matching worked examples by
--- name (`records_interfaces_methods`, as printed in compiler see-also hints).
function Search.named(db: Sqlite.Handle, public: boolean, query: string): ({Entry}) | (nil, Failure)
  local rows, trouble = db:rows(
    "SELECT " .. columns .. " FROM docs d WHERE " .. symbols.named_where("d") ..
      " AND " .. symbols.shown_in(db, "d", public) .. " ORDER BY d.module, d.id",
    { text(query) })
  if rows == nil then
    return nil, trouble
  end
  local out = one_per_declaration(entries_of(rows))
  -- An example by its whole name, as a list gives it: `Example.read`, or `cosmic.fs.Example.read` for that module's.
  local owner, example = query:match("^(.-)%.?Example%.([%w_]+)$")
  if #out == 0 and owner ~= nil and example ~= nil then
    local whole, whole_trouble = db:rows(
      "SELECT " .. example_columns .. " FROM examples e WHERE e.name = ?1 AND ?2 IN ('', e.module) AND " ..
        symbols.public_only("e.module", public) .. " ORDER BY e.module, e.file, e.line",
      { text(example), text(owner) })
    if whole == nil then
      return nil, whole_trouble
    end
    return example_entries(whole)
  end
  -- A symbol of the name wins: an example named for the function it shows is on that function's page already.
  if #out > 0 or query:match("^%l[%w_]*$") == nil then
    return out
  end
  local examples, examples_trouble = db:rows(
    "SELECT " .. example_columns .. " FROM examples e WHERE e.name = ?1 AND " ..
      symbols.public_only("e.module", public) .. " ORDER BY e.module, e.file, e.line",
    { text(query) })
  if examples == nil then
    return nil, examples_trouble
  end
  return example_entries(examples)
end

--- Returns the rows matching any name in `names` (`d.symbol IN (...)`) and the module row for any full module name,
--- in one query. Unlike `named`, this matches only the declared symbol, never a bare last name, because a caller
--- passing several names already knows each one.
function Search.named_all(db: Sqlite.Handle, public: boolean,
                          names: {string}): ({Entry}) | (nil, Failure)
  local placeholders: mut {string} = {}
  local args: mut {Sqlite.Value} = {}
  for index, name in ipairs(names) do
    placeholders[index] = "?" .. tostring(index)
    args[index] = text(name)
  end
  local listed = table.concat(placeholders, ", ")
  local rows, trouble = db:rows(
    "SELECT " .. columns .. " FROM docs d WHERE (d.symbol IN (" .. listed .. ") OR (d.symbol = '' AND d.module IN (" ..
      listed .. "))) AND " ..
      symbols.shown_in(db, "d", public) .. " ORDER BY d.module, d.id",
    args)
  if rows == nil then
    return nil, trouble
  end
  return entries_of(rows)
end

--- Returns the symbols listed under a module's own documentation: everything its returned value reaches and every
--- type it declares, since signatures use those types. Private helper functions are excluded because a reader
--- scanning the module wants what they can call, though `cosmic docs <name>` still finds them. `local` declarations
--- are also excluded regardless of source, though `cosmic docs <name>` finds them in a source that covers module
--- internals. A function-typed field on the module's own record (`lstat: function(...)` in [`cosmic.sys`]'s syscall
--- table) is listed as a function. Plain data fields and fields of nested records (dotted symbols) are excluded. Only
--- the literal `name: function(` form matches: fields typed `function` without parentheses, generic ones
--- (`function<T>(...)`), and function-type aliases are excluded. A `metamethod` on the module's own record (`__call`
--- for a callable module) is listed by its signature. A metamethod on a nested record (`__close`) belongs to that
--- record, like its other fields.
function Search.declared_in(db: Sqlite.Handle, public: boolean, module: string): ({Entry}) | (nil, Failure)
  local rows, trouble = db:rows(
    "SELECT " .. columns .. " FROM docs d WHERE d.module = ?1 " ..
      "AND d.symbol <> '' AND (d.kind NOT IN ('field', 'value', 'metamethod') OR " ..
      "(d.kind = 'metamethod' AND d.symbol NOT LIKE '%.%') OR " ..
      "(d.kind = 'field' AND d.symbol NOT LIKE '%.%' AND " ..
      "d.signature GLOB d.symbol || ': function(*')) AND " ..
      "(d.exported = 1 OR d.kind NOT IN ('function', 'method')) AND " ..
      "NOT " .. symbols.local_declaration("d") .. " AND " ..
      symbols.shown_in(db, "d", public) .. " ORDER BY d.id",
    { text(module) })
  if rows == nil then
    return nil, trouble
  end
  return entries_of(rows)
end

--- Returns the fields of every record and interface and the values of every enum in `module`, in declaration order.
--- When `parent` is given, returns only the members of that source symbol and what is declared under it. Each entry
--- has `examples` set to 0. In a public source, fields of `local` records and fields named `_...` are excluded, as in
--- every other view.
function Search.members_of(db: Sqlite.Handle, public: boolean,
                           module: string, parent?: string): ({Entry}) | (nil, Failure)
  local args: mut {Sqlite.Value} = { text(module) }
  if parent ~= nil then args[#args + 1] = text(parent .. ".*") end
  local rows, trouble = db:rows(
    "SELECT " .. Examples.member_columns .. " FROM docs d WHERE d.module = ?1 AND " ..
      (if parent ~= nil then "d.source_symbol GLOB ?2 AND " else "" end) ..
      "d.kind IN ('field', 'value') AND " .. symbols.shown_in(db, "d", public) ..
      " ORDER BY d.id", args)
  if rows == nil then
    return nil, trouble
  end
  return entries_of(rows)
end

--- Returns every module's own documentation row and every documented top-level record. A top-level record carries the
--- module's description when the opening comment sits on the record rather than above the module.
function Search.modules_of(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
  local rows, trouble = db:rows(
    "SELECT " .. columns .. " FROM docs d WHERE (d.symbol = '' OR " ..
      "(d.kind = 'record' AND d.symbol NOT LIKE '%.%' AND d.text <> '')) AND " ..
      symbols.shown_in(db, "d", public) .. " ORDER BY d.module, d.line",
    {})
  if rows == nil then
    return nil, trouble
  end
  return entries_of(rows)
end

--- Returns a GLOB matching documentation that spells `word` as code: in backticks, alone or leading a command line
--- ("which", "mkdir -p"). The pattern is lowercased to match lowercased text.
local function spelled_as_code(word: string): string
  return "*`" .. word:lower() .. "[` ]*"
end

--- The SQL of the documentation of `d` a search ranks by: what a reader
--- is shown, as `docs_fts` holds it, less its `@entry` lines.
local SHOWN_TEXT <const> = link_text.untagged_sql("d.text")

--- SQL condition that is true when function `d` spells `?2` as code and `?3` (lowercase) is not one of its own
--- parameters. Documentation backticks parameter names (`path`, `name`) everywhere, so only a non-parameter name
--- indicates what the function stands in for.
local STANDS_IN_SQL =
  "(d.kind IN ('function', 'method') AND lower(" .. SHOWN_TEXT .. ") GLOB ?2 AND NOT (d.signature GLOB '*(' || ?3 || '[?:]*' " ..
  "OR d.signature GLOB '*, ' || ?3 || '[?:]*'))"

--- Words a search never requires: they join the words that name
--- something and match nearly every sentence of prose.
local STOP_WORDS: {string:boolean} = {
  a = true, an = true, the = true, to = true, of = true, ["for"] = true,
  ["in"] = true, on = true, with = true, ["and"] = true, ["or"] = true,
  from = true, how = true, ["do"] = true,
}
Search.STOP_WORDS = STOP_WORDS

--- Returns the words of `query` that a search matches. Single-letter words are dropped when other words are present:
--- they are usually flags ("cp -r", "rm -f") that no documentation spells alone, so requiring them would find
--- nothing. Stop words are dropped the same way, so "read from the file" searches for "read" and "file". A name with
--- dots or colons ([`Fs.read`], `package.json`) is one word, which matches only where it is written whole
--- ([`written_whole`]).
function Search.query_words(query: string): {string}
  local words: mut {string} = {}
  local short: mut {string} = {}
  local stop: mut {string} = {}
  for run in query:gmatch("[%w_.:]+") do
    local word = run:gsub("^[.:]+", ""):gsub("[.:]+$", "")
    if word == "" then
      -- Punctuation alone, such as the `..` operator, is no word.
    elseif STOP_WORDS[word:lower()] == true then
      stop[#stop + 1] = word
    elseif #word > 1 then
      words[#words + 1] = word
    else
      short[#short + 1] = word
    end
  end
  -- A query of nothing else ("x", "the") still searches for what it has.
  if #words > 0 then
    return words
  end
  return if #short > 0 then short else stop end
end
local query_words = Search.query_words

--- Returns the SQL condition that `written`, an SQL text, contains each name with dots or colons in `words` as typed, in
--- any letter case. It opens with " AND ", and is "" if no word is such a name. The index alone would match the parts of
--- a name in a sentence, stemmed: `Link.take` in "what links take". Adds each name to `binds`.
function Search.written_whole(words: {string}, written: string, binds: mut {Sqlite.Value}): string
  local out = ""
  for _, word in ipairs(words) do
    if word:find("[.:]") ~= nil then
      local typed = text(word:lower())
      binds[#binds + 1] = typed
      out = out .. " AND instr(lower(" .. written .. "), ?" .. tostring(#binds) .. ") > 0"
    end
  end
  return out
end
local written_whole = Search.written_whole

--- The SQL text of `docs` row `d` that [`written_whole`] reads.
Search.DOC_WRITTEN = "d.module || ' ' || d.source_symbol || ' ' || d.signature || ' ' || " .. SHOWN_TEXT

--- The first word of `query` a search keeps (see [`query_words`]).
local function lead_word(query: string): string
  return query_words(query)[1] or ""
end

--- Returns `query`'s words as an FTS5 query requiring every word to match, with each word quoted as a literal rather
--- than FTS5 syntax.
function Search.fts_query(query: string): string
  local quoted: mut {string} = {}
  for _, word in ipairs(query_words(query)) do
    quoted[#quoted + 1] = '"' .. word .. '"'
  end
  return table.concat(quoted, " ")
end
local fts_query = Search.fts_query

--- Returns functions outside [`cosmic.sys`] whose documentation spells `name` as code: what a reader who looked up a
--- raw binding ("unlink", "getpid") most likely wanted instead.
function Search.stand_ins(db: Sqlite.Handle, public: boolean,
                          name: string): ({Entry}) | (nil, Failure)
  local rows, trouble = db:rows(
    "SELECT " .. columns .. " FROM docs d WHERE d.module <> 'cosmic.sys' " ..
      "AND d.kind IN ('function', 'method') AND d.exported = 1 AND lower(" .. SHOWN_TEXT .. ") GLOB ?1 AND " ..
      symbols.shown_in(db, "d", public) .. " ORDER BY d.module, d.id LIMIT 20",
    { text(spelled_as_code(name)) })
  if rows == nil then
    return nil, trouble
  end
  return entries_of(rows)
end

--- Returns fallback matches within `qualifier` when a qualified name (`Proc.which`) has no exact match. Searches
--- the members of `qualifier`, a type or a module, for `name`'s words, best match first. If none matches, returns the functions `name` may be a
--- mistyping of ([`Distance.reach`]), or every exported function of a type `qualifier` if there are none. With `last_resort`, a module `qualifier` lists its functions too. A reader who guessed the module right but the name wrong sees nearby symbols rather than unrelated
--- matches elsewhere.
function Search.scoped(db: Sqlite.Handle, public: boolean, qualifier: string,
                       name: string, last_resort?: boolean): ({Entry}) | (nil, Failure)
  -- The build keeps a member's own name in `symbol` (`find`) and the
  -- name it was written as in `source_symbol` ([`Proc.find`]).
  local member = qualifier .. "[.:]*"
  -- A module may keep its functions in fields, as [`cosmic.sys`] does.
  local called = "(d.kind IN ('function', 'method') OR (d.kind = 'field' AND d.signature GLOB '*: function[(<]*'))"
  local fts = fts_query(name)
  if fts ~= "" then
    local rows, trouble = db:rows(
      "SELECT " .. columns .. " FROM docs_fts JOIN docs d ON d.id = docs_fts.rowid " ..
        "WHERE docs_fts MATCH ?1 AND (d.source_symbol GLOB ?4 OR d.module = ?5) AND d.symbol <> '' AND d.exported = 1 AND " ..
        symbols.shown_in(db, "d", public) ..
        " ORDER BY " .. STANDS_IN_SQL .. " DESC, bm25(docs_fts), d.module, d.id LIMIT 20",
      { text(fts), text(spelled_as_code(lead_word(name))), text(lead_word(name):lower()),
        text(member), text(qualifier) })
    if rows == nil then
      return nil, trouble
    end
    if #rows > 0 then
      return entries_of(rows)
    end
  end
  local rows, trouble = db:rows(
    "SELECT " .. columns .. " FROM docs d WHERE (d.source_symbol GLOB ?1 OR d.module = ?2) AND " .. called ..
      " AND d.exported = 1 AND " .. symbols.shown_in(db, "d", public) .. " ORDER BY d.module, d.id",
    { text(member), text(qualifier) })
  if rows == nil then
    return nil, trouble
  end
  local all = entries_of(rows)
  local typed = name:lower()
  local reach = Distance.reach(typed)
  local near: mut {Entry} = {}
  for _, entry in ipairs(all) do
    local last = entry.source_symbol:match("[%w_]+$") or ""
    if Distance.between(typed, last:lower(), reach) <= reach then near[#near + 1] = entry end
  end
  if #near > 0 then return near end
  if last_resort == true then return all end
  -- What a type offers may be what the reader meant. If `qualifier` is a module, `name` may be a mistyping of a module
  -- under it, which is looked for first.
  local offered: mut {Entry} = {}
  for _, entry in ipairs(all) do
    if entry.source_symbol:sub(1, #qualifier) == qualifier then offered[#offered + 1] = entry end
  end
  return offered
end

--- Relevance weights for `docs_fts` columns. A match in a symbol name weighs more than one in a signature, and both
--- weigh more than one in prose, which is much longer.
local DOCS_WEIGHTS = "10.0, 3.0, 1.0"

--- Maximum rows returned by a full search, and maximum rows returned by a partial-word match.
local LIMIT = 20

local CLOSEST = 5
Search.CLOSEST = CLOSEST

--- The most guide sections a search offers, and how many rows of
--- documentation come before them.
local SECTIONS = 3

local AHEAD = 3

--- The most worked examples a search offers. They follow the documentation because most only use the words in passing,
--- and the page of a symbol shows its own.
local EXAMPLES = 5

--- Returns how many of `count` words a row must match when no row matches all. Requires half (at least two), so a
--- query with one unknown word does not match rows containing only the other.
local function bar(count: integer): integer
  return math.max(2, (count + 1) // 2)
end

--- Returns at most `CLOSEST` rows whose symbol, signature or documentation contains at least `bar(#words)` of
--- `words`. Rows matching more words come first, with ties ordered by relevance. Each row's last field is its id.
local function partly_searched(db: Sqlite.Handle, public: boolean,
                               words: {string}): (Sqlite.Rows) | (nil, Failure)
  local matched: mut {integer:integer} = {}
  local score: mut {integer:number} = {}
  for _, word in ipairs(words) do
    local binds: mut {Sqlite.Value} = { text('"' .. word .. '"') }
    local whole = written_whole({ word }, Search.DOC_WRITTEN, binds)
    local rows, trouble = db:rows(
      "SELECT d.id, bm25(docs_fts, " .. DOCS_WEIGHTS .. ") FROM docs_fts " ..
        "JOIN docs d ON d.id = docs_fts.rowid WHERE docs_fts MATCH ?1 AND " ..
        symbols.shown_in(db, "d", public) .. whole, binds)
    if rows == nil then
      return nil, trouble
    end
    for _, row in ipairs(rows) do
      local id = row:integer(1)
      matched[id] = (matched[id] or 0) + 1
      score[id] = (score[id] or 0) + row:number(2)
    end
  end
  local ids: mut {integer} = {}
  for id, count in pairs(matched) do
    if count >= bar(#words) then ids[#ids + 1] = id end
  end
  table.sort(ids, function(x: integer, y: integer): boolean
    -- Every id comes from `matched`, and `score` is set for every key in `matched`.
    local matched_x = assert(matched[x], "every id was counted")
    local matched_y = assert(matched[y], "every id was counted")
    if matched_x ~= matched_y then return matched_x > matched_y end
    local score_x = assert(score[x], "every counted id was scored")
    local score_y = assert(score[y], "every counted id was scored")
    if score_x ~= score_y then return score_x < score_y end
    return x < y
  end)
  while #ids > CLOSEST do ids[#ids] = nil end
  if #ids == 0 then
    return {}
  end
  -- The ids are integers this function read, so they are safe to spell out.
  local rows, trouble = db:rows(
    "SELECT " .. columns .. ", d.id FROM docs d WHERE d.id IN (" ..
      table.concat(ids, ",") .. ")", {})
  if rows == nil then
    return nil, trouble
  end
  local by_id: mut {integer:Sqlite.Row} = {}
  for _, row in ipairs(rows) do
    by_id[row:integer(row:count())] = row
  end
  local out: mut {Sqlite.Row} = {}
  for _, id in ipairs(ids) do
    local row = by_id[id]
    if row ~= nil then out[#out + 1] = row end
  end
  return out
end

--- Returns `word` in lowercase with common endings stripped: "reading" becomes "read", "files" becomes "file". The
--- index stems words exactly; this only lets a member named `read` match "reading".
local function plain(word: string): string
  local lower = word:lower()
  for _, ending in ipairs({ "ing", "ed", "es", "s" }) do
    if #lower >= #ending + 3 and String.ends_with(lower, ending) then
      return lower:sub(1, -#ending - 1)
    end
  end
  return lower
end

--- Returns the rows whose symbol, signature or documentation contains every word of `query`, best match first. Rows
--- that spell the first word as code (when it is not one of their parameters) come first. Remaining rows follow by
--- relevance, weighing a word in the name above one in the prose.
local function searched_docs(db: Sqlite.Handle, public: boolean,
                             query: string): ({Entry}) | (nil, Failure)
  local lead = lead_word(query)
  local words = query_words(query)
  -- What a function stands in for is a question about one word: with
  -- several, the words together say more than the first does.
  local stands_in = ""
  local binds = { text(fts_query(query)) }
  if #words == 1 then
    stands_in = STANDS_IN_SQL .. " DESC, "
    local as_code = text(spelled_as_code(lead))
    local lowered = text(lead:lower())
    binds[#binds + 1] = as_code
    binds[#binds + 1] = lowered
  end
  -- A member named for one of the words comes before any that only
  -- carries it: [`Fs.read`] before `Unveil.reads` for "read a file".
  local hits: mut {string} = {}
  local full = ""
  for _, word in ipairs(words) do
    if word:find("[.:]") ~= nil then
      binds[#binds + 1] = text(word:lower())
      full = full .. "lower(d.source_symbol) = ?" .. tostring(#binds) .. " DESC, "
    end
    -- `d.symbol` leaves out what a member belongs to.
    local last = word:match("[^.:]*$") or word
    for _, form in ipairs({ word:lower(), last:lower(), plain(last) }) do
      binds[#binds + 1] = text(form)
      hits[#hits + 1] = "?" .. tostring(#binds)
    end
  end
  -- Next come rows whose comment contains the words together as typed, then members before fields. A field is a
  -- detail of a record, and the record is likelier to be what was sought. A module's row stands on its own relevance:
  -- a module whose prose contains the words comes before a member that only has them in a parameter's type. A row
  -- whose own name or prose contains every word comes before one that matches only in its signature, such as a handle
  -- parameter (`db: Sqlite.Handle`). That puts a module about databases before each function that takes one.
  binds[#binds + 1] = text("{symbol text}: (" .. fts_query(query) .. ")")
  local said = "d.id IN (SELECT rowid FROM docs_fts WHERE docs_fts MATCH ?" .. tostring(#binds) .. ") DESC, "
  -- A single word names a topic, so the module about it comes before a member that mentions it in passing. Multiple
  -- words ask for an action, so the member comes first. A module leads only when the word appears in its name or its
  -- first paragraph, which states what the module is for. A long module that mentions the word elsewhere is not about
  -- it.
  if #words == 1 then
    local like = text("%" .. lead:lower() .. "%")
    binds[#binds + 1] = like
    local at = "?" .. tostring(#binds)
    said = said .. "(d.symbol = '' AND (lower(d.module) LIKE " .. at ..
      " OR lower(substr(" .. SHOWN_TEXT .. ", 1, instr(" .. SHOWN_TEXT .. " || char(10) || char(10), char(10) || char(10)) - 1)) LIKE " ..
      at .. ")) DESC, "
  end
  local phrase = ""
  if #words > 1 then
    local typed: mut {string} = {}
    for word in query:gmatch("[%w_]+") do
      typed[#typed + 1] = word:lower()
    end
    binds[#binds + 1] = text(table.concat(typed, " "))
    phrase = "instr(replace(lower(" .. SHOWN_TEXT .. "), char(10), ' '), ?" .. tostring(#binds) .. ") > 0 DESC, "
  end
  local whole = written_whole(words, Search.DOC_WRITTEN, binds)
  local rows, trouble = db:rows(
    "SELECT " .. columns .. ", d.id FROM docs_fts JOIN docs d ON d.id = docs_fts.rowid " ..
      "WHERE docs_fts MATCH ?1 AND " .. symbols.shown_in(db, "d", public) .. whole ..
      " ORDER BY " .. full .. stands_in .. "lower(d.symbol) IN (" .. table.concat(hits, ", ") ..
      ") DESC, " .. said .. phrase .. "d.kind = 'field', bm25(docs_fts, " .. DOCS_WEIGHTS ..
      "), d.module, d.id LIMIT " .. tostring(LIMIT),
    binds)
  if rows == nil then
    return nil, trouble
  end
  return entries_of(rows)
end

--- Returns at most `CLOSEST` rows that contain some words of `query` when no row contains them all. Returns an empty
--- list if `query` has fewer than two words.
function Search.closest(db: Sqlite.Handle, public: boolean,
                        query: string): ({Entry}) | (nil, Failure)
  local words = query_words(query)
  if #words < 2 then
    return {}
  end
  local rows, trouble = partly_searched(db, public, words)
  if rows == nil then
    return nil, trouble
  end
  return entries_of(rows)
end

--- Returns every worked example whose name, comment, or checked source contains every word of `query`. Each example
--- is returned as itself rather than as a symbol it calls, because its source cannot say which call is its subject.
local function searched_examples(db: Sqlite.Handle, public: boolean, query: string): ({Entry}) | (nil, Failure)
  local binds: mut {Sqlite.Value} = { text(fts_query(query)) }
  local whole = written_whole(query_words(query), "e.name || ' ' || e.text || ' ' || e.source", binds)
  local rows, trouble = db:rows(
    "SELECT " .. example_columns .. " FROM examples_fts " ..
      "JOIN examples e ON e.id = examples_fts.rowid " ..
      "WHERE examples_fts MATCH ?1 AND " .. symbols.public_only("e.module", public) .. whole ..
      -- Names and prose describe intent; source often mentions incidental APIs.
      " ORDER BY bm25(examples_fts, 3.0, 2.0, 0.2), e.module, e.file, e.line LIMIT " .. tostring(EXAMPLES),
    binds)
  if rows == nil then
    return nil, trouble
  end
  return example_entries(rows)
end

--- Raises if `db` is a test's pure store, which omits documentation. Without this check, queries would find nothing
--- or fail on a missing table, and a test would pass when a query finds nothing.
function Search.refuse_pure(db: Sqlite.Handle)
  local pure, _ = db:rows("SELECT 1 FROM meta WHERE key = 'pure_store'")
  if pure ~= nil and #pure > 0 then
    error("the `docs` of the store is withheld, so no documentation can be read from it: a test that looks " ..
        "documentation up declares `Test.policy { store_text = true }`", 0)
  end
end

--- Returns whether `db` contains the shipped tables. An older database may lack them.
function Search.has_docs(db: Sqlite.Handle): (boolean) | (nil, Failure)
  local rows, trouble = db:rows(
    "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'docs'")
  if rows == nil then return nil, trouble end
  return #rows > 0
end
local has_docs = Search.has_docs

function Search.documented(db: Sqlite.Handle): (boolean) | (nil, Failure)
  Search.refuse_pure(db)
  return has_docs(db)
end

--- Returns whether `db` holds `links`. An older database lacks it.
function Search.has_links(db: Sqlite.Handle): (boolean) | (nil, Failure)
  local rows, trouble = db:rows(
    "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'links'")
  if rows == nil then return nil, trouble end
  return #rows > 0
end

--- Returns the text of `word` used when searching a section: its stem (so "narrowing" finds "narrows"), or the whole
--- word when it is short.
local function stem(word: string): string
  if #word >= 4 then
    return plain(word)
  end
  return word:lower()
end

--- Returns how many times `word` (see [`stem`]) occurs in the lowercase `written`. Matches anywhere when `whole` is
--- false, and only as a whole word otherwise, so "db" is not found in "sandbox" and "sort" not in "sorted".
local function occurrences(written: string, word: string, whole: boolean): integer
  local pattern = word:gsub("%p", "%%%0")
  if whole or #word < 4 then
    pattern = "%f[%w_]" .. pattern .. "%f[^%w_]"
  end
  local _, count = written:gsub(pattern, "")
  return count
end

local function sections_of(guide: string): {Section}
  local out: mut {Section} = {}
  local heading = ""
  local lines: mut {string} = {}
  local started = false
  local fence = false
  -- A heading said again takes `-1`, `-2` after its anchor, as GitHub does.
  local made: mut {string: integer} = {}
  --- Adds the section being read, once it has a heading.
  local function close()
    if started then
      local base = heading:lower():gsub("[^%w_%- ]", ""):gsub(" ", "-")
      local slug = base
      local times = made[base] or 0
      if times > 0 then
        slug = base .. "-" .. tostring(times)
      end
      made[base] = times + 1
      local section: Section = { heading = heading, anchor = slug,
        body = String.trim(table.concat(lines, "\n")) }
      out[#out + 1] = section
    end
    lines = {}
  end
  for line in String.lines(guide) do
    if line:match("^%s*[`~][`~][`~]") ~= nil then fence = not fence end
    local title = if fence then nil else line:match("^##%s+(.-)%s*$") end
    if title ~= nil then
      close()
      heading = title
      started = true
    else
      lines[#lines + 1] = line
    end
  end
  close()
  return out
end

--- Returns the entry of kind `section` for `section` of `guide`.
local function section_entry(guide: Entry, section: Section): Entry
  return { module = guide.module, symbol = "#" .. section.anchor,
    source_symbol = guide.module .. "#" .. section.anchor, exported = true, kind = "section",
    signature = "## " .. section.heading, text = section.body, file = guide.file, line = 0, uses = 0, links = 0,
    examples = 0, related = {} }
end

--- Returns guide sections that contain every word of `query`, either stemmed in the heading (so "narrowing" finds
--- "narrowing a value") or as a whole word in the text. Each result is an entry of kind `section` naming the guide
--- and heading, ordered best first: sections with a word in the heading come first, then by word frequency. Each
--- guide is split here rather than indexed because the index holds one row per page, where length buries matches and
--- a hit shows only the opening.
local function guide_sections(db: Sqlite.Handle, public: boolean, query: string): ({Entry}) | (nil, Failure)
  local words: mut {string} = {}
  for _, word in ipairs(query_words(query)) do
    words[#words + 1] = stem(word)
  end
  local guides = "d.module GLOB 'doc.guides.*'"
  if public then
    guides = symbols.guide_module("d.module")
  end
  local rows, trouble = db:rows(
    "SELECT " .. columns .. " FROM docs d WHERE d.symbol = '' AND d.kind = 'module' AND " ..
      guides .. " ORDER BY d.module")
  if rows == nil then
    return nil, trouble
  end
  local scored: mut {Scored} = {}
  for _, guide in ipairs(entries_of(rows)) do
    for _, section in ipairs(sections_of(guide.text)) do
      local titled = section.heading:lower()
      local said = section.body:lower()
      local score, headed = 0, false
      for _, word in ipairs(words) do
        local in_heading = occurrences(titled, word, false) > 0
        local count = occurrences(said, word, true)
        if not in_heading and count == 0 then
          score = -1
          break
        end
        headed = headed or in_heading
        score = score + math.min(count, 5)
      end
      if score >= 0 then
        if headed then score = score + 100 end
        scored[#scored + 1] = { entry = section_entry(guide, section), score = score }
      end
    end
  end
  table.sort(scored, function(a: Scored, b: Scored): boolean
    if a.score ~= b.score then return a.score > b.score end
    return a.entry.source_symbol < b.entry.source_symbol
  end)
  local out: mut {Entry} = {}
  for index, item in ipairs(scored) do
    if index > SECTIONS then break end
    out[index] = item.entry
  end
  return out
end

--- Returns the section that `guide` (its last name or its full name) has under `anchor`, as an entry of kind `section`,
--- or an empty list if there is none.
function Search.section(db: Sqlite.Handle, public: boolean, guide: string, anchor: string): ({Entry}) | (nil, Failure)
  local rows, trouble = db:rows(
    "SELECT " .. columns .. " FROM docs d WHERE d.symbol = '' AND d.kind = 'module' AND d.module IN (?1, 'doc.guides.' || ?1) AND " ..
      (if public then symbols.guide_module("d.module") else "d.module GLOB 'doc.guides.*'" end) .. " ORDER BY d.module",
    { text(guide) })
  if rows == nil then
    return nil, trouble
  end
  local out: mut {Entry} = {}
  for _, page in ipairs(entries_of(rows)) do
    for _, section in ipairs(sections_of(page.text)) do
      if section.anchor == anchor then out[#out + 1] = section_entry(page, section) end
    end
  end
  return out
end

--- Returns results from [`searched_docs`] and [`searched_examples`] together. Each example is kept once as itself,
--- and documentation rows keep their real symbol identity.
function Search.searched(db: Sqlite.Handle, public: boolean, query: string): ({Entry}) | (nil, Failure)
  local fts = fts_query(query)
  if fts == "" then
    return {}
  end
  local from_docs, docs_trouble = searched_docs(db, public, query)
  if from_docs == nil then
    return nil, docs_trouble
  end
  local from_examples, examples_trouble = searched_examples(db, public, query)
  if from_examples == nil then
    return nil, examples_trouble
  end
  local from_guides, guides_trouble = guide_sections(db, public, query)
  if from_guides == nil then
    return nil, guides_trouble
  end
  -- A section shows the part of its guide that matches, so the guide's
  -- own row, which shows only its opening, is left out. The sections
  -- come after the first few rows, which keeps the member a reader
  -- named ahead of a guide that merely says the words.
  local sectioned: mut {string: boolean} = {}
  for _, entry in ipairs(from_guides) do
    sectioned[entry.module] = true
  end
  local out: mut {Entry} = {}
  local kept = 0
  local offered = false
  local function offer_sections()
    if not offered and (kept == AHEAD or kept == #from_docs) then
      offered = true
      for _, entry in ipairs(from_guides) do
        out[#out + 1] = entry
      end
    end
  end
  offer_sections()
  for _, entry in ipairs(from_docs) do
    if not (entry.symbol == "" and sectioned[entry.module] == true) then
      out[#out + 1] = entry
    end
    kept = kept + 1
    offer_sections()
  end
  for _, entry in ipairs(from_examples) do
    out[#out + 1] = entry
  end
  return out
end

--- Returns the first sentence of `documented`'s first paragraph on one line. It stops at the first `.`, `?` or `!`
--- followed by a space or the end of text, outside backticks and not closing "e.g" or "i.e". For a guide with front
--- matter, returns the first sentence of its `description`, or the reason the front matter is refused.
function Search.first_sentence(documented: string): string
  -- The first paragraph is cut out before its links are read: a module's whole text costs many times as much, and
  -- what is past the paragraph is never shown.
  local whole = String.trim(documented)
  local page, why = Yaml.front_matter(whole)
  -- What is wrong with the front matter stands where its description would, for its writer to see.
  if page == nil then return tostring(why) end
  if page.matter ~= nil then
    whole = Json.string_of(page.matter["description"]) or ""
  end
  local head = String.trim(link_text.unlinked(whole:match("^(.-)\n%s*\n") or whole))
  local paragraph = (head:match("^(.-)\n%s*\n") or head):gsub("%s+", " ")
  local quoted = false
  for at = 1, #paragraph do
    local char = paragraph:sub(at, at)
    if char == "`" then
      quoted = not quoted
    elseif not quoted and (char == "." or char == "?" or char == "!") and
        (at == #paragraph or paragraph:sub(at + 1, at + 1) == " ") then
      local before = paragraph:sub(math.max(1, at - 3), at - 1)
      if before ~= "e.g" and before ~= "i.e" then
        return paragraph:sub(1, at)
      end
    end
  end
  return paragraph
end
local first_sentence = Search.first_sentence

--- Returns `note` cut to `limit` bytes at a word boundary, marked as cut.
function Search.clipped(note: string, limit: integer): string
  if #note <= limit then
    return note
  end
  local cut = note:sub(1, limit):match("^(.*%S)%s+%S*$") or note:sub(1, limit)
  return (cut:gsub("[,;:%-]+$", "")) .. "…"
end
local clipped = Search.clipped

--- How long a field's note runs on a module's page, where a record's
--- fields are a glance; its own page keeps the whole sentence.
local NOTE_LIMIT <const> = 100
Search.NOTE_LIMIT = NOTE_LIMIT

--- Returns whether a declared symbol is a call: a function, method, metamethod or function-typed field.
function Search.is_call(item: Entry): boolean
  return item.kind == "function" or item.kind == "method" or item.kind == "metamethod" or
    (item.kind == "field" and item.signature:match("^[%w_]+: function%(") ~= nil)
end
local is_call = Search.is_call

--- Returns how a listing shows one declared symbol. A function, method or metamethod is shown by its signature. A
--- function-typed field is shown as `function`, its name, and its parameters and results. Anything else is shown by
--- kind and name, because a record's signature spans lines and its fields follow it.
function Search.shape(item: Entry): string
  if (item.kind == "function" or item.kind == "method" or
      item.kind == "metamethod") and
      item.signature ~= "" and not item.signature:find("\n", 1, true) then
    return item.signature
  end
  if item.kind == "field" then
    local optional, rest = item.signature:gsub("^mut ", ""):match("^[%w_]+(%??): function([<%(].*)$")
    if optional ~= nil and rest ~= nil then
      return "function " .. item.source_symbol .. optional .. rest
    end
  end
  return item.kind .. " " .. item.source_symbol
end

--- Returns one declared symbol formatted for a module's listing: its [`Search.shape`], the first sentence of its
--- documentation if it is a call, and its uses and examples.
function Search.listed(item: Entry): string
  local marks: mut {string} = {}
  if item.uses > 0 then
    marks[#marks + 1] = String.counted(item.uses, "use")
  end
  if item.links > 0 then
    marks[#marks + 1] = String.counted(item.links, "link")
  end
  if item.examples > 0 then
    marks[#marks + 1] = String.counted(item.examples, "example")
  end
  local note = if is_call(item) then clipped(first_sentence(item.text), NOTE_LIMIT) else "" end
  return Search.shape(item) .. (if note ~= "" then " -- " .. note else "" end) ..
    (if #marks > 0 then "  (" .. table.concat(marks, ", ") .. ")" else "" end)
end

--- Returns the example that an entry of kind "example" stands for.
function Search.example_of(entry: Entry): Example
  return (assert(entry.related[1], "an entry of kind example carries its example"))
end
local example_of = Search.example_of

--- Returns an entry's first line as [`Doc.render`] prints it: what it is and where.
function Search.heading(entry: Entry): string
  if entry.kind == "example" then
    local ex = example_of(entry)
    return entry.module .. " example " .. ex.name .. " (" .. ex.file .. ":" .. tostring(ex.line) .. ")"
  end
  if entry.kind == "removed" then
    return entry.module .. " " .. entry.source_symbol .. " (removed)"
  end
  if entry.kind == "code" then
    return entry.module .. " " .. entry.symbol .. " (" .. entry.file .. ")"
  end
  if entry.kind == "section" then
    return entry.source_symbol .. " (" .. entry.file .. ")"
  end
  if entry.symbol == "" then
    return entry.module .. " (" .. entry.file .. ")"
  end
  local at = if entry.line > 0 then ":" .. tostring(entry.line) else "" end
  return entry.module .. " " .. entry.source_symbol .. " (" .. entry.file .. at .. ")"
end

return Search
