--- Resolves queries for [`cosmic.doc`]: exact names, near names and word searches. Use [`cosmic.doc`] instead; this
--- module is separate only to keep it smaller.

local type Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local Distance = require("internal.cosmic.distance")
local Types = require("cosmic.doc.types")
local Examples = require("cosmic.doc.examples")
local Search = require("cosmic.doc.search")
local Usage = require("cosmic.doc.usage")
local Members = require("cosmic.doc.members")
local type Command = Types.Command
local type View = Types.View
local type Entry = Types.Entry
local type Lookup = Types.Lookup
local CLOSEST = Search.CLOSEST
local STOP_WORDS = Search.STOP_WORDS
local across = Usage.across
local closest = Search.closest
local coded_words = Usage.coded_words
local command_of = Usage.command_of
local database_of = Usage.database_of
local effective_counts = Usage.effective_counts
local entry_module = Usage.entry_module
local fts_query = Search.fts_query
local has_docs = Search.has_docs
local is_library = Usage.is_library
local module_symbol = Search.module_symbol
local modules_ending = Search.modules_ending
local named = Search.named
local named_all = Search.named_all
local query_words = Search.query_words
local scoped = Search.scoped
local searched = Search.searched
local section = Search.section
local stand_ins = Search.stand_ins
local text = Examples.text

local record Resolve
  type Entry = Entry
  type Lookup = Lookup
  type View = View
end

--- `entries` as a lookup's result, with the entries of `ahead` standing before them.
function Resolve.lookup(entries: {Entry}, exact: boolean, count: integer,
                        partial?: boolean, ahead?: {Entry}): Lookup
  local items: mut {Entry} = {}
  for _, entry in ipairs(ahead or {}) do
    items[#items + 1] = entry
  end
  for _, entry in ipairs(entries) do
    items[#items + 1] = entry
  end
  -- A record that is also an array takes its items where it is made and nowhere after.
  local out: Lookup = { exact = exact, named = count, closest = partial == true, modules = 0,
    table.unpack(items) }
  return out
end
local lookup = Resolve.lookup

--- Normalizes `written` to approximate FTS5's default tokenizer. It lowercases the text, replaces each run of
--- non-alphanumeric characters (including `_`) with one space, and pads both ends with a space so phrases match as "
--- phrase " and never inside a longer word.
local function tokens_of(written: string): string
  local spaced = written:lower():gsub("[^%w]+", " ")
  return " " .. String.trim(spaced) .. " "
end

--- Returns the entries documenting commands (`cmd.cosmic.help.<verb>` for the tool's verbs) whose symbol, prose and
--- help together contain every word of `query`. The search index reads only doc comments, whereas command help
--- (`about`, `usage`, `options` and `examples` in [`Command`]) is data, so this matches it as the documented binary
--- holds it and `render` shows it. Each word is matched as a phrase, as [`fts_query`] quotes it:
--- `COSMIC_TEST_TIMEOUT` must appear as those three tokens in a row.
---
--- These results come after index matches because most verb options are described more directly by the code they
--- drive. Commands matching in their row, `about` or `usage` come first, then those needing their options or
--- examples, each in row order. When no command has more than options, as with the tool's verbs, all results stay in
--- row order. Usage and example lines are matched without their leading program name, which every line has. Commands
--- already in `found` are not repeated.
local function by_help(view: View, query: string,
                       found: {Entry}): ({Entry}) | (nil, Failure)
  local wanted: mut {string} = {}
  for quoted in (fts_query(query) .. " "):gmatch('"([^"]*)" ') do
    local phrase = tokens_of(quoted)
    if phrase ~= "  " then wanted[#wanted + 1] = phrase end
  end
  if #wanted == 0 then
    return {}
  end
  local commands: mut {string: Command} = {}
  local names: mut {string} = {}
  for _, command in ipairs(view.commands) do
    if command.options ~= nil or command.about ~= nil or command.usage ~= nil or command.examples ~= nil then
      names[#names + 1] = if command.symbol == "" then command.module else command.symbol end
      commands[command.module .. "\n" .. command.symbol] = command
    end
  end
  table.sort(names)
  local fields, trouble = across(view,
    function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
      return named_all(db, public, names)
    end, entry_module)
  if fields == nil then
    return nil, trouble
  end
  local held: mut {string:boolean} = {}
  for _, entry in ipairs(found) do
    held[entry.module .. "\n" .. entry.symbol] = true
  end
  local function carries(spoken: string): boolean
    for _, phrase in ipairs(wanted) do
      if not spoken:find(phrase, 1, true) then return false end
    end
    return true
  end
  -- A command line opens with the program name and the command word, which every such line shares. Search matches
  -- only the rest of the line.
  local function typed_rest(lines?: string): string
    if lines == nil then
      return ""
    end
    local out: mut {string} = {}
    for line in String.lines(lines) do
      local rest = line
      local program = view.program
      if program ~= nil and rest:sub(1, #program + 3) == "  " .. program .. " " then
        rest = rest:sub(#program + 4)
      elseif program ~= nil and rest:sub(1, #program + 1) == program .. " " then
        rest = rest:sub(#program + 2)
      end
      out[#out + 1] = rest
    end
    return table.concat(out, "\n")
  end
  -- The tool's verbs carry only options, so they keep their row order.
  local ranked = false
  for _, command in ipairs(view.commands) do
    if command.about ~= nil or command.usage ~= nil or command.examples ~= nil then
      ranked = true
    end
  end
  local first: mut {Entry} = {}
  local after: mut {Entry} = {}
  for _, entry in ipairs(fields) do
    -- A row with that name that does not document a command has no help.
    local key = entry.module .. "\n" .. entry.symbol
    local command = commands[key]
    if command ~= nil and held[key] ~= true then
      held[key] = true
      local said = (if entry.symbol == "" then entry.module else entry.source_symbol end) .. "\n" .. entry.signature .. "\n" .. entry.text .. "\n" ..
        (command.about or "") .. "\n" .. typed_rest(command.usage)
      if carries(tokens_of(said)) then
        first[#first + 1] = entry
      elseif carries(tokens_of(said .. "\n" .. (command.options or "") .. "\n" .. typed_rest(command.examples))) then
        if ranked then after[#after + 1] = entry else first[#first + 1] = entry end
      end
    end
  end
  for _, entry in ipairs(after) do
    first[#first + 1] = entry
  end
  return first
end

--- Whether some database of `view` documents `word`, in any form the index stems alike ("reads" for "reading"). A name
--- with dots or colons is documented only where it is written whole ([`Search.written_whole`]).
local function documented_word(view: View, word: string): (boolean) | (nil, Failure)
  for _, db in ipairs(view.databases) do
    local documented, documented_trouble = has_docs(db)
    if documented == nil then
      return nil, documented_trouble
    end
    if documented then
      local binds: mut {Sqlite.Value} = { text('"' .. word .. '"') }
      local whole = Search.written_whole({ word }, Search.DOC_WRITTEN, binds)
      local from = if whole == "" then "docs_fts" else "docs_fts JOIN docs d ON d.id = docs_fts.rowid" end
      local rows, trouble = db:rows("SELECT 1 FROM " .. from .. " WHERE docs_fts MATCH ?1" .. whole .. " LIMIT 1", binds)
      if rows == nil then
        return nil, trouble
      end
      if #rows > 0 then
        return true
      end
    end
  end
  return false
end

--- Returns the documented word a mistyped `word` most likely meant, or "" if none is within [`Distance.reach`]. Among
--- the words in `docs_words` across `view`'s databases, it picks the fewest edits from `word`, then the highest row
--- count across all databases, then alphabetical order. A `word` under four letters returns "" because too many words
--- are near it. Words in [`STOP_WORDS`] are never returned, and a database without `docs_words` contributes none.
--- `docs_words` includes private rows from public sources; a word present only in those rows is searched and yields
--- no results, and no private row is shown.
local function nearest_word(view: View, word: string): (string) | (nil, Failure)
  local lower = word:lower()
  local reach = Distance.reach(lower)
  -- A word of three letters is one edit from too many others for the nearest to be the one meant.
  if reach == 0 or #lower < 4 then
    return ""
  end
  local carried: mut {string: integer} = {}
  for _, db in ipairs(view.databases) do
    local listed, listed_trouble = db:rows(
      "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'docs_words'")
    if listed == nil then
      return nil, listed_trouble
    end
    if #listed > 0 then
      local rows, trouble = db:rows(
        "SELECT word, rows FROM docs_words WHERE length(word) BETWEEN ?1 AND ?2",
        { { integer = #lower - reach }, { integer = #lower + reach } })
      if rows == nil then
        return nil, trouble
      end
      for _, row in ipairs(rows) do
        local listed_word = row:text(1)
        carried[listed_word] = (carried[listed_word] or 0) + (row:integer(2))
      end
    end
  end
  local best, best_far, best_rows = "", reach + 1, 0
  for listed_word, rows in pairs(carried) do
    if STOP_WORDS[listed_word] ~= true and listed_word ~= lower then
      local far = Distance.between(lower, listed_word, reach)
      if far < best_far or (far == best_far and far <= reach and
          (rows > best_rows or (rows == best_rows and listed_word < best))) then
        best, best_far, best_rows = listed_word, far, rows
      end
    end
  end
  return best
end

--- Returns `query` with each undocumented word replaced by its nearest documented word ([`nearest_word`]), or "" if
--- no word changes. Only words made of letters are respelled; a name with a digit or an underscore is code and is
--- looked up as written. An undocumented name with dots or colons (`Fs.raed`) is replaced by its last part first,
--- because the member's name is likelier to be right than what it is said to belong to.
local function respelled(view: View, query: string): (string) | (nil, Failure)
  local words: mut {string} = {}
  local changed = false
  for _, word in ipairs(query_words(query)) do
    local kept = word
    local last = word:match("[.:]([%w_]+)$")
    if last ~= nil then
      local known, known_trouble = documented_word(view, word)
      if known == nil then
        return nil, known_trouble
      end
      if not known then
        kept = last
        changed = true
      end
    end
    if kept:match("^%a+$") ~= nil then
      local known, known_trouble = documented_word(view, kept)
      if known == nil then
        return nil, known_trouble
      end
      if not known then
        local near, near_trouble = nearest_word(view, kept)
        if near == nil then
          return nil, near_trouble
        end
        if near ~= "" then
          kept = near
          changed = true
        end
      end
    end
    words[#words + 1] = kept
  end
  return if changed then table.concat(words, " ") else "" end
end

--- Resolves `query` across `databases` by the first rule that matches:
--- - the public module whose name ends with a bare lowercase name (`json`, `fs`, the guide `command-line`), with its
---   verb (`test`) as a see-also line if it is also a verb;
--- - exact matches for a symbol, a module, a member of a type an alias stands for, or a module's member written in
---   full ([`cosmic.fs.read`]) or from its last name (`Cli.order`);
--- - a section of a guide, by the guide's name and the section's anchor (`sql#joins`);
--- - a global field listed as withheld by [`cosmic.removed`] with no live row (`os.getenv`), showing what to write
---   instead as the compiler reports it (see [`Members.removed_by`]);
--- - for a qualified name that matches nothing, what its qualifier offers (see `scoped`);
--- - documentation carrying all words of `query`, plus verbs whose help does (see [`by_help`]);
--- - for a qualified name that nothing has or mentions, what has its last part as a name;
--- - if nothing carries all words, matches for the respelled words (see [`respelled`]), then rows carrying some of
---   the words.
function Resolve.lookup_names(view: View, query: string, as_respelled?: boolean): (Lookup) | (nil, Failure)
  local guide, anchor = query:match("^([%w_.%-]+)#([%w_%-]+)$")
  if guide ~= nil and anchor ~= nil then
    local sections, sections_trouble = across(view,
      function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
        return section(db, public, guide, anchor)
      end, entry_module)
    if sections == nil then
      return nil, sections_trouble
    end
    if #sections > 0 then
      return lookup(sections, true, #sections)
    end
  end
  -- A bare lowercase name (`command-line` for a guide) that ends a public module's name resolves to that module
  -- (`json` is `cosmic.json`, not the internal record `json`). Exact symbol matches follow the module (`string` gives
  -- [`cosmic.string`], then [`Shape.string`]).
  local modules: {Entry} = {}
  if query:match("^%l[%w_%-]*$") ~= nil then
    local found_modules, modules_trouble = across(view,
      function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
        return modules_ending(db, public, query)
      end, entry_module)
    if found_modules == nil then
      return nil, modules_trouble
    end
    modules = found_modules
  end
  local exact, exact_trouble = across(view,
    function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
      return named(db, public, query)
    end, entry_module)
  if exact == nil then
    return nil, exact_trouble
  end
  if #modules > 0 then
    -- An internal record (`json`) that only shares the module's name is not a separate result.
    local seen: mut {string: boolean} = {}
    for _, entry in ipairs(modules) do
      seen[entry.module .. "\n" .. entry.symbol] = true
    end
    -- When a library module has this name, the module comes first, followed by other symbols. The `cosmic <query>`
    -- verb appears as a see-also line after the modules. For a tool or project module of the same name, the verb
    -- comes first, as `cosmic docs sql` states.
    local answers: mut {Entry} = {}
    local rest: mut {Entry} = {}
    local verb: Entry? = nil
    -- A command a module documents (`cmd.cosmic.help.json` for `cosmic json`) is the verb, not one of the modules.
    local named_modules: mut {Entry} = {}
    local commands: mut {Entry} = {}
    for _, entry in ipairs(modules) do
      local command = command_of(view, entry)
      if command ~= nil and command.name == query then
        commands[#commands + 1] = entry
      else
        named_modules[#named_modules + 1] = entry
      end
    end
    modules = named_modules
    local library = false
    for _, entry in ipairs(modules) do
      if is_library(view, entry.module) then library = true end
    end
    for _, entry in ipairs(commands) do
      if library then verb = entry else answers[#answers + 1] = entry end
    end
    for _, entry in ipairs(exact) do
      local internal = entry.module:sub(1, 16) == "internal.cosmic." and
        entry.symbol == query
      local command = command_of(view, entry)
      if command ~= nil and command.name == query then
        if library then verb = entry else answers[#answers + 1] = entry end
        seen[entry.module .. "\n" .. entry.symbol] = true
      elseif not internal and seen[entry.module .. "\n" .. entry.symbol] ~= true then
        rest[#rest + 1] = entry
      end
    end
    for _, entry in ipairs(modules) do
      answers[#answers + 1] = entry
    end
    local module_count = #answers
    for _, entry in ipairs(rest) do
      answers[#answers + 1] = entry
    end
    local counted, count_trouble = effective_counts(view, answers)
    if not counted then
      return nil, count_trouble
    end
    local found = lookup(answers, true, #answers)
    found.verb = verb
    found.modules = module_count
    return found
  end
  if #exact > 0 then
    local named_count = #exact
    -- A raw binding's name is also what its wrapper stands in for:
    -- "unlink" finds sys.unlink and then Fs.remove.
    local raw = query:match("^[%w_]+$") ~= nil
    for _, entry in ipairs(exact) do
      if entry.module ~= "cosmic.sys" then
        raw = false
      end
    end
    if raw then
      local wrapping, wrapping_trouble = across(view,
        function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
          return stand_ins(db, public, query)
        end, entry_module)
      if wrapping == nil then
        return nil, wrapping_trouble
      end
      for _, entry in ipairs(wrapping) do
        exact[#exact + 1] = entry
      end
    end
    -- After an environment variable's declaration ([`Env.Name.COSMIC_TEST_TIMEOUT`]), list the verbs whose options
    -- use it, as in a search.
    local answers: mut {Entry} = {}
    local others: mut {Entry} = {}
    -- The command of the name leads, because its page tells how to run it.
    for _, entry in ipairs(exact) do
      local command = command_of(view, entry)
      if command ~= nil and command.name == query then
        answers[#answers + 1] = entry
      else
        others[#others + 1] = entry
      end
    end
    for _, entry in ipairs(others) do
      answers[#answers + 1] = entry
    end
    if query:match("^%u[%u%d_]*$") ~= nil then
      local verbs, verbs_trouble = by_help(view, query, exact)
      if verbs == nil then
        return nil, verbs_trouble
      end
      for _, entry in ipairs(verbs) do
        answers[#answers + 1] = entry
      end
    end
    local counted, count_trouble = effective_counts(view, answers)
    if not counted then
      return nil, count_trouble
    end
    return lookup(answers, true, named_count)
  end
  -- A field of a withheld global resolves to what replaces it, before a search offers another module's member of the
  -- same name.
  local gone = Members.removed_by(query)
  if gone ~= nil then
    return lookup({ gone }, true, 1)
  end
  -- A module the index lists is always found, though it has no row
  -- of its own to name it.
  local owner = view.owners[query]
  if owner ~= nil then
    local held, held_trouble = module_symbol(database_of(view, owner), view.public[owner] == true, query)
    if held == nil then
      return nil, held_trouble
    end
    if #held > 0 then
      local counted, count_trouble = effective_counts(view, held)
      if not counted then
        return nil, count_trouble
      end
      return lookup(held, true, #held)
    end
  end
  local through, through_trouble = Members.in_full(view, query)
  if through == nil then
    return nil, through_trouble
  end
  if #through == 0 then
    local short, short_trouble = Members.by_last_name(view, query)
    if short == nil then
      return nil, short_trouble
    end
    through = short
  end
  if #through > 0 then
    local counted, count_trouble = effective_counts(view, through)
    if not counted then
      return nil, count_trouble
    end
    return lookup(through, true, #through)
  end
  local found: mut {Entry} = {}
  local qualifier, name = query:match("^([%w_][%w_.]*)[.:]([%w_]+)$")
  if qualifier ~= nil and name ~= nil then
    local near, near_trouble = across(view,
      function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
        return scoped(db, public, qualifier, name)
      end, entry_module)
    if near == nil then
      return nil, near_trouble
    end
    found = near
  end
  if #found == 0 then
    local searched_found, search_trouble = across(view,
      function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
        return searched(db, public, query)
      end, entry_module)
    if searched_found == nil then
      return nil, search_trouble
    end
    found = searched_found
    local verbs, verbs_trouble = by_help(view, query, found)
    if verbs == nil then
      return nil, verbs_trouble
    end
    for _, entry in ipairs(verbs) do
      found[#found + 1] = entry
    end
    if #found == 0 then
      local ruled, ruled_trouble = coded_words(view, query)
      if ruled == nil then
        return nil, ruled_trouble
      end
      found = ruled
    end
    if #found == 0 then
      -- No match for the words as given: respell the query and look up the corrected words, including their closest
      -- matches.
      local again = ""
      if as_respelled ~= true then
        local meant, meant_trouble = respelled(view, query)
        if meant == nil then
          return nil, meant_trouble
        end
        again = meant
      end
      if again ~= "" then
        local meant, meant_trouble = Resolve.lookup_names(view, again, true)
        if meant == nil then
          return nil, meant_trouble
        end
        if query:find("^[%w_.:]+$") == nil or query:find("[.:]") == nil then
          if #meant > 0 then
            meant.respelled = again
            return meant
          end
        elseif meant.exact and #meant > 0 then
          -- The last part of a name with dots or colons names these, but the query does not. What only relates to the
          -- last part is left out, because a reader who typed a name wants that name or to hear that there is none.
          local others = lookup(meant, false, 0)
          others.respelled = again
          return others
        end
      end
    end
    if #found == 0 and qualifier ~= nil and name ~= nil then
      local offered, offered_trouble = across(view,
        function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
          return scoped(db, public, qualifier, name, true)
        end, entry_module)
      if offered == nil then
        return nil, offered_trouble
      end
      found = offered
    end
    if #found == 0 then
      local near, near_trouble = across(view,
        function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
          return closest(db, public, query)
        end, entry_module)
      if near == nil then
        return nil, near_trouble
      end
      local nearest: mut {Entry} = {}
      for position, entry in ipairs(near) do
        if position > CLOSEST then break end
        nearest[position] = entry
      end
      local counted, count_trouble = effective_counts(view, nearest)
      if not counted then
        return nil, count_trouble
      end
      return lookup(nearest, false, 0, #nearest > 0)
    end
  end
  local counted, count_trouble = effective_counts(view, found)
  if not counted then
    return nil, count_trouble
  end
  return lookup(found, false, 0)
end

return Resolve
