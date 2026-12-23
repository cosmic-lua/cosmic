--- Notes on a function the standard library may already have: after a
--- fix, each exported function of a fixed file is compared with the
--- public standard library's, and one that looks like a duplicate earns
--- a note -- never a failure, since both tests are heuristics. The note
--- names the function to look at, so a project's `Paths.which` is met
--- with the library's [`Proc.find`] when it is written, not after.
---
--- Two things make a note:
---
--- - The function is named for a command or C call (`COMMANDS`) that
---   another module's function names as code (`` `which` ``,
---   `` `mkdir -p` ``) -- what it stands in for -- and no other public
---   symbol but a raw [`cosmic.sys`] binding is called that. Within one
---   module a backticked name may be a reference to that very sibling, or
---   another form of a command two functions each do a part of (`sort -k`
---   beside `sort -V`), so a sibling counts only where it calls the bare
---   name a command (``a shell's `which` ``, ``the command `which` ``,
---   ``the `which` command``).
--- - The two doc comments share most of their words: at least
---   `SIMILAR` of the words either uses, each having at least
---   `MIN_WORDS` of their own.
---
--- Either is dropped when the function's own documentation already
--- names the other, qualified ([`Proc.find`]) or as code (`` `find` ``).

local type Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local link_text = require("internal.cosmic.link_text")
local symbols = require("internal.cosmic.symbols")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): the docs, examples, uses or links of the database it is handed.
local _ = require("internal.build.reads.all")

local record near
  --- One public standard-library symbol, as the shipped `docs` table
  --- holds it: a function is compared, and every kind's name counts
  --- as taken.
  record Known
    module: string
    --- `"function"`, `"record"`, `"field"`, ...
    kind: string
    --- Its own name (`find`).
    symbol: string
    --- The name it was written as ([`Proc.find`]).
    source_symbol: string
    --- Its declaration, one line: its parameters are backticked in its
    --- documentation as a matter of course.
    signature: string
    text: string
  end

  --- What the notes read of the library's functions, made once for
  --- every module compared ([`near.index`]).
  --- Each field but `named` and `named_in` is by a function's place in
  --- the `known` the index was made of, which [`near.notes`] is given
  --- with it.
  record Index
    --- How many public symbols are called each name, a raw binding's
    --- not counted: in all (`named`) and in each module (`named_in`).
    named: {string: integer}
    named_in: {string: {string: integer}}
    --- How many distinct words each function's doc comment has.
    their_counts: {integer: integer}
    --- The functions that use each word, in order.
    using: {string: {integer}}
    --- Each function's words.
    sets: {integer: {string: boolean}}
    --- The patterns that find a function's name in a doc comment:
    --- qualified, and as code.
    qualified: {integer: string}
    coded: {integer: string}
    --- Whether a function is compared at all.
    comparable: {integer: boolean}
  end

  --- One exported function of a fixed file.
  record Candidate
    source_symbol: string
    text: string
    line: integer
    --- Whether it is called on a value (`Lru:unlink`, or a first
    --- parameter `self`): a method named for a command does not stand
    --- in for it.
    method?: boolean
  end
end

--- The share of words two doc comments must have in common.
local SIMILAR = 0.75

--- The fewest words of its own a doc comment needs to be compared.
local MIN_WORDS = 6

--- The most words the library's docs are searched for in place of being read whole: past some hundreds the search is
--- the slower of the two.
local MOST_WORDS <const> = 256

--- The commands and C calls a function may be named for and a library
--- function stand in for. A name must be one of these to be taken as
--- what another function stands in for: documentation backticks
--- parameters, fields, keywords and examples too (`is`, `finish`,
--- `require`), which a function named the same way duplicates nothing.
--- Some are left out on purpose: a project's `command` builds an argv
--- rather than finding one, and its `touch` makes a missing file, which
--- Fs.set_mtime does not.
local COMMANDS: mut {string: boolean} = {}
for name in ([[
  awk base64 basename cat chmod chown cmp cp curl cut date diff
  dirname du env expand fsync ftruncate getconf getentropy getenv getpid
  getrandom grep gunzip gzip head hostname isatty kill ln ls md5sum mkdir
  mkdtemp mktemp mv nanosleep nproc readdir readlink realpath rename rm
  rmdir sed setenv sha1sum sha256sum sha512sum sleep sort stat tail tar
  tee tr truncate umask uname uniq unlink unzip wc wget which xargs
  zip
]]):gmatch("%S+") do
  COMMANDS[name] = true
end

--- Modules whose documentation names things as examples of something
--- else: [`cosmic.removed`] lists names the runtime withholds.
local EXAMPLES_ONLY: {string: boolean} = { ["cosmic.removed"] = true }

local STOP: mut {string: boolean} = {}
for word in ("the and for with that this when not from are was its into " ..
    "only never every any all one each which what whose than"):gmatch("%S+") do
  STOP[word] = true
end

--- A doc comment's distinct words of three letters or more, lowercased,
--- without the commonest, and how many there are. A part of a longer word
--- (`rd` of `3rd`, `caf` of `café`) is none, so that `docs_fts`
--- ([`internal.build.schema`]), which splits no such word, finds each. Any
--- byte outside ASCII counts as a letter here, so a word that touches a
--- dash or a quote mark of that kind is none either.
local function words(text: string): {string: boolean}, integer
  local set: mut {string: boolean} = {}
  local count = 0
  for word in text:lower():gmatch("%f[%w_\128-\255]([%a_][%w_]*)%f[^%w_\128-\255]") do
    if #word > 2 and STOP[word] ~= true and set[word] ~= true and word:find("%w") ~= nil then
      set[word] = true
      count = count + 1
    end
  end
  return set, count
end

--- A symbol's last name, lowercased: `find` for [`Proc.find`].
local function last_name(symbol: string): string
  return (symbol:match("([%w_]+)$") or symbol):lower()
end

local function escaped(text: string): string
  return (text:gsub("%p", "%%%0"))
end

--- Whether `other`'s documentation spells `name` as code on its own or
--- leading a command line (`` `which` ``, `` `mkdir -p` ``), and `name`
--- is not one of its own parameters, which it backticks anyway. Where the
--- two are `siblings`, functions of one module, only a bare name called a
--- command counts: ``where a shell's `which` finds it``. ``Raises as `kill`
--- does`` is a reference to the sibling.
local function stands_in(other: near.Known, name: string, siblings: boolean): boolean
  local lower = other.text:lower()
  local spelled = false
  if siblings then
    local code = "`" .. escaped(name) .. "`"
    spelled = lower:find("%f[%a]shell's%s+" .. code) ~= nil or
      lower:find("%f[%a]command%s+" .. code) ~= nil or
      lower:find(code .. "%s+command%f[%A]") ~= nil
  else
    spelled = lower:find("`" .. name .. "`", 1, true) ~= nil or
      lower:find("`" .. name .. " -", 1, true) ~= nil
  end
  local parameter = other.signature:lower():find("[(,]%s*" .. escaped(name) .. "%??:") ~= nil
  return spelled and not parameter
end

--- Whether `lower`, a doc comment lowercased, already names `other`:
--- by the name it was written as ([`Proc.find`]), or by its own name as
--- code (`` `find` ``). A bare word does not count: short names (find,
--- list, rename) are everyday verbs. `qualified` is the pattern for the
--- first and `coded` the text of the second, both `other`'s.
local function names(lower: string, qualified: string, coded: string): boolean
  return lower:find(qualified) ~= nil or lower:find(coded, 1, true) ~= nil
end

--- The index of `known`, made once to hand [`near.notes`] for each of
--- many modules compared with the same library.
--- @param known {near.Known} The library's symbols
--- @return near.Index
function near.index(known: {near.Known}): near.Index
  local named: mut {string: integer} = {}
  local named_in: mut {string: mut {string: integer}} = {}
  local their_counts: mut {integer: integer} = {}
  local using: mut {string: mut {integer}} = {}
  local sets: mut {integer: {string: boolean}} = {}
  local qualified: mut {integer: string} = {}
  local coded: mut {integer: string} = {}
  local comparable: mut {integer: boolean} = {}
  for index, other in ipairs(known) do
    -- A raw binding's name (sys.mkdir) is what its wrapper stands in
    -- for, so it takes nothing.
    if other.module ~= "cosmic.sys" then
      local taken = last_name(other.symbol)
      named[taken] = (named[taken] or 0) + 1
      local within = named_in[other.module] or {}
      named_in[other.module] = within
      within[taken] = (within[taken] or 0) + 1
    end
    comparable[index] = (other.kind == "function" or other.kind == "method") and
      other.text ~= "" and EXAMPLES_ONLY[other.module] ~= true
    if comparable[index] == true then
      local set, count = words(other.text)
      their_counts[index] = count
      sets[index] = set
      for word in pairs(set) do
        local list = using[word] or {}
        using[word] = list
        list[#list + 1] = index
      end
      qualified[index] = "%f[%w_.]" .. escaped(other.source_symbol:lower()) .. "%f[^%w_]"
      coded[index] = "`" .. last_name(other.symbol) .. "`"
    end
  end
  return { named = named, named_in = named_in, their_counts = their_counts,
    using = using, sets = sets, qualified = qualified, coded = coded, comparable = comparable }
end

--- How many of a doc comment's `count` words are looked up to find every
--- one documented in nearly the same words. Such a one shares at least
--- `need` of the words, so it shares one of any `count - need + 1` of
--- them. `need` is one fewer than the share asks, so that a share rounded
--- up in floating point drops no pair at the threshold.
local function looked_up(count: integer): integer
  local need = math.max(1, math.ceil(SIMILAR * count) - 1)
  return count - need + 1
end

--- The words of `set`, the one the fewest functions use first, by `uses`.
local function rarest_first(set: {string: boolean}, uses: function(word: string): integer): {string}
  local out: mut {string} = {}
  for word in pairs(set) do
    out[#out + 1] = word
  end
  table.sort(out, function(a: string, b: string): boolean
    local x, y = uses(a), uses(b)
    if x ~= y then return x < y end
    return a < b
  end)
  return out
end

--- Whether `mine` is named for a command: what stands in for it may share
--- no word with it, so it is compared with every function.
local function command_named(mine: near.Candidate): boolean
  return COMMANDS[last_name(mine.source_symbol)] == true and mine.method ~= true
end

--- The notes for `candidates`, declared in `module`, against `known`.
--- Each is one line, `line: message`, in the candidates' order.
---
--- Each library function's words and patterns are made once, not once
--- per candidate, each candidate's lowercased text once, and the words
--- two doc comments share are counted only for the functions an index
--- of which functions use each word finds by a candidate's rarest words,
--- so a pair that cannot be similar costs nothing. A caller comparing many modules
--- with one `known` makes the index once ([`near.index`]) and passes it
--- as `prepared`.
function near.notes(module: string, candidates: {near.Candidate},
                    known: {near.Known}, prepared?: near.Index): {string}
  local made = prepared or near.index(known)
  local named_all, named_in = made.named, made.named_in[module]
  local their_counts, using, sets = made.their_counts, made.using, made.sets
  local qualified, coded, comparable = made.qualified, made.coded, made.comparable
  local out: mut {string} = {}
  for _, mine in ipairs(candidates) do
    local name = last_name(mine.source_symbol)
    local lower = mine.text:lower()
    local my_words, my_count = words(mine.text)
    local shared: mut {integer: integer} = {}
    local order: mut {integer} = {}
    if my_count >= MIN_WORDS then
      -- The words of each function met by one of the rarest are counted whole.
      local mine_words = rarest_first(my_words, function(word: string): integer
        return #(using[word] or {})
      end)
      for i = 1, looked_up(my_count) do
        for _, index in ipairs(using[mine_words[i] or ""] or {}) do
          if shared[index] == nil then
            local theirs = assert(sets[index], "every function that uses a word has its words")
            local together = 0
            for word in pairs(my_words) do
              if theirs[word] == true then together = together + 1 end
            end
            shared[index] = together
            order[#order + 1] = index
          end
        end
      end
    end
    local commands = command_named(mine) and
      (named_all[name] or 0) - ((if named_in ~= nil then named_in[name] else nil end) or 0) == 0
    -- A pair that shares no words can only be noted as a command's
    -- stand-in, so only then is every library function looked at.
    local scan: mut {integer} = order
    if commands then
      scan = {}
      for index = 1, #known do
        scan[#scan + 1] = index
      end
    else
      table.sort(order)
    end
    for _, index in ipairs(scan) do
      local other = known[index]
      if other ~= nil and comparable[index] == true then
        local same = other.module == module and
          (other.source_symbol == mine.source_symbol or other.symbol == name)
        local why: string? = nil
        if same then
          why = nil
        elseif commands and stands_in(other, name, other.module == module) then
          why = "stands in for `" .. name .. "`"
        else
          local together = shared[index]
          local theirs = assert(their_counts[index], "every known symbol has its word count")
          if together ~= nil and theirs >= MIN_WORDS and
              together / (my_count + theirs - together) >= SIMILAR then
            why = "is documented in nearly the same words"
          end
        end
        if why ~= nil and not names(lower, assert(qualified[index], "every known symbol was spelled qualified"),
            (assert(coded[index], "every known symbol was spelled coded"))) then
          out[#out + 1] = tostring(mine.line) .. ": " .. mine.source_symbol .. ": " ..
            other.source_symbol .. " (" .. other.module .. ") " .. why ..
            "; see cosmic docs " .. other.source_symbol
        end
      end
    end
  end
  return out
end

--- The words one of which every function that `candidates` can be noted
--- for uses in its doc comment: the rarest of each candidate's, by
--- `databases`' `docs_words`. Nil where only the whole library
--- tells: a candidate is named for a command, the words are more than
--- [`MOST_WORDS`], or a database lists no words.
local function sought(candidates: {near.Candidate}, databases: {Sqlite.Handle}): {string}?
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, mine in ipairs(candidates) do
    if command_named(mine) then return nil end
    local set, count = words(mine.text)
    if count >= MIN_WORDS then
      local list: mut {string} = {}
      for word in pairs(set) do
        list[#list + 1] = word
      end
      local uses: mut {string: integer} = {}
      for _, db in ipairs(databases) do
        local rows, _ = db:rows("SELECT word, rows FROM docs_words WHERE word IN carray(?1)", { { texts = list } })
        if rows == nil then return nil end
        for _, row in ipairs(rows) do
          uses[row:text(1)] = (uses[row:text(1)] or 0) + row:integer(2)
        end
      end
      local rarest = rarest_first(set, function(word: string): integer return uses[word] or 0 end)
      for i = 1, looked_up(count) do
        local word = assert(rarest[i], "no more words are looked up than there are")
        if seen[word] ~= true then
          seen[word] = true
          out[#out + 1] = word
        end
      end
      if #out > MOST_WORDS then return nil end
    end
  end
  return out
end

--- Every exported public standard-library symbol `databases` document,
--- each once: the first database to cover a module is the one taken
--- for it. A database built before the `docs` table existed gives
--- nothing. Given `candidates`, those symbols alone that [`near.notes`]
--- of them can read, found by the words they share where that is quicker.
function near.known(databases: {Sqlite.Handle}, candidates?: {near.Candidate}): {near.Known}?, string
  local out: mut {near.Known} = {}
  local wanted = if candidates ~= nil then sought(candidates, databases) else nil end
  if wanted ~= nil and #wanted == 0 then return out, "" end
  local owner: mut {string: integer} = {}
  -- The databases that hold docs, in order.
  local read: mut {Sqlite.Handle} = {}
  for index, db in ipairs(databases) do
    -- The table, or the view that stands in for one a test's store withholds: the query of that fails.
    local tables, tables_trouble = db:rows(
      "SELECT 1 FROM sqlite_schema WHERE type IN ('table', 'view') AND name = 'docs'")
    if tables == nil then
      return nil, tostring(tables_trouble)
    end
    local rows: Sqlite.Rows = {}
    if #tables > 0 then
      local found, trouble: Sqlite.Rows?, Failure?
      if wanted ~= nil then
        -- A word is of letters, digits and `_` alone, so it needs no escape in its quotes.
        found, trouble = db:rows(
          "SELECT module, symbol, source_symbol, signature, text, kind FROM docs WHERE exported = 1 AND symbol <> '' " ..
            "AND id IN (SELECT rowid FROM docs_fts WHERE docs_fts MATCH ?1) ORDER BY module, id",
          { { text = "text : (\"" .. table.concat(wanted, "\" OR \"") .. "\")" } })
      else
        found, trouble = db:rows(
          "SELECT module, symbol, source_symbol, signature, text, kind FROM docs " ..
            "WHERE exported = 1 AND symbol <> '' ORDER BY module, id")
      end
      if found == nil then
        return nil, tostring(trouble)
      end
      rows = found
    end
    for _, row in ipairs(rows) do
      local module = row:text(1)
      if symbols.is_library_module(module) and module:sub(-8) ~= "_example" then
        if wanted ~= nil and owner[module] == nil then
          -- A database before this one may cover the module with no row of it found.
          for _, before in ipairs(read) do
            local covered, trouble = before:rows(
              "SELECT 1 FROM docs WHERE module = ?1 AND exported = 1 AND symbol <> '' LIMIT 1", { { text = module } })
            if covered == nil then return nil, tostring(trouble) end
            if #covered > 0 then
              owner[module] = 0
              break
            end
          end
        end
        owner[module] = owner[module] or index
        if owner[module] == index then
          -- Less the `@entry` lines, which `docs_fts` leaves out.
          out[#out + 1] = { module = module, symbol = row:text(2), source_symbol = row:text(3),
            signature = row:text(4), text = link_text.untagged(row:text(5)), kind = row:text(6) }
        end
      end
    end
    if #tables > 0 then read[#read + 1] = db end
  end
  return out, ""
end

return near
