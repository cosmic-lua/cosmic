--- Produces notes when a fixed file exports a function that the standard library may already provide. After a fix,
--- each exported function is compared with the public standard library's functions. A function that looks like a
--- duplicate earns a note, never a failure, because both checks are heuristics. The note names the library function
--- to check, so a project's `Paths.which` points to [`Proc.find`] when it is written, not later.
---
--- Two checks produce a note:
---
--- - The function is named for a command or C call (`COMMANDS`) that another module's function names as code
---   (`` `which` ``, `` `mkdir -p` ``) as what it stands in for, and no other public symbol except a raw
---   [`cosmic.sys`] binding has that name. Within the same module, a backticked name may refer to that sibling or to
---   another form of a command split across two functions (`sort -k` beside `sort -V`). A sibling counts only if it
---   calls the bare name a command (``a shell's `which` ``, ``the command `which` ``, ``the `which` command``).
--- - The two doc comments share most of their words: at least `SIMILAR` of the words either comment uses, with each
---   comment having at least `MIN_WORDS` words of its own.
---
--- Either note is dropped if the function's own documentation already names the library function, qualified
--- ([`Proc.find`]) or as code (`` `find` ``).

local type Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local link_text = require("internal.cosmic.link_text")
local symbols = require("internal.cosmic.symbols")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): the docs, examples, uses or links of the database it is handed.
local _ = require("internal.build.reads.all")

local record near
  --- One public standard-library symbol from the shipped `docs` table. Functions are compared, and every symbol
  --- kind's name counts as taken.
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

  --- Precomputed data for the library's functions, built once by [`near.index`] for all modules being compared. Every
  --- field except `named` and `named_in` is indexed by a function's position in the `known` list passed to
  --- [`near.index`] and [`near.notes`].
  record Index
    --- Count of public symbols with each name, excluding raw bindings: across all modules (`named`) and per module
    --- (`named_in`).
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
    --- Whether the function is called on a value (`Lru:unlink`, or a first parameter named `self`). A method named
    --- for a command does not stand in for that command.
    method?: boolean
  end
end

--- The share of words two doc comments must have in common.
local SIMILAR = 0.75

--- The fewest words of its own a doc comment needs to be compared.
local MIN_WORDS = 6

--- The maximum number of words searched for in the library's docs instead of reading the docs whole. Past a few
--- hundred words, the search is slower than reading them whole.
local MOST_WORDS <const> = 256

--- Commands and C calls that a function may be named for and that a library function may stand in for. A name must
--- appear in this set to count, because documentation also backticks parameters, fields, keywords and examples (`is`,
--- `finish`, `require`), and a function with one of those names is not a duplicate. Some names are omitted on
--- purpose: a project's `command` builds an argv rather than finding a command, and its `touch` creates a missing
--- file, which Fs.set_mtime does not.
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

--- Returns the set of distinct words of three letters or more in `text` (lowercased and excluding the most common
--- words) and the count of those words. A part of a longer word (`rd` in `3rd`, `caf` in `café`) is excluded so that
--- `docs_fts` ([`internal.build.schema`]), which does not split such words, finds every word. Any non-ASCII byte
--- counts as a letter here, so a word touching a non-ASCII dash or quote mark is also excluded.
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

--- Returns the last name of `symbol`, lowercased (`find` for [`Proc.find`]).
local function last_name(symbol: string): string
  return (symbol:match("([%w_]+)$") or symbol):lower()
end

local function escaped(text: string): string
  return (text:gsub("%p", "%%%0"))
end

--- Returns true if `other`'s documentation writes `name` as code on its own or at the start of a command line
--- (`` `which` ``, `` `mkdir -p` ``), and `name` is not one of `other`'s own parameters. If `siblings` is true (both
--- functions are in the same module), only a bare name described as a command counts
--- (``where a shell's `which` finds it``); ``Raises as `kill` does`` refers to the sibling instead.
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

--- Returns true if `lower` (a lowercased doc comment) already names `other`, either by its written name
--- ([`Proc.find`]) or by its own name as code (`` `find` ``). A bare word does not count because short names (find,
--- list, rename) are everyday verbs. `qualified` is the pattern for the written name and `coded` is the literal text
--- for the code form.
local function names(lower: string, qualified: string, coded: string): boolean
  return lower:find(qualified) ~= nil or lower:find(coded, 1, true) ~= nil
end

--- Builds and returns an index of `known` that can be passed to [`near.notes`] across many modules compared with the
--- same library.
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
    -- A raw binding's name (sys.mkdir) is what its wrapper stands in for, so it does not count as taken.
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

--- Returns how many of a doc comment's `count` words must be looked up to find every function documented in nearly
--- the same words. Any matching function shares at least `need` of those words, so it must contain at least one of
--- any `count - need + 1` words. `need` is one less than the required share so that floating-point rounding does not
--- drop a pair at the threshold.
local function looked_up(count: integer): integer
  local need = math.max(1, math.ceil(SIMILAR * count) - 1)
  return count - need + 1
end

--- Returns the words in `set`, sorted from fewest to most uses according to `uses`.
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

--- Returns true if `mine` is named for a command. A library function that stands in for a command may share no words
--- with `mine`, so `mine` is compared with every library function.
local function command_named(mine: near.Candidate): boolean
  return COMMANDS[last_name(mine.source_symbol)] == true and mine.method ~= true
end

--- Returns the notes for `candidates` (declared in `module`) compared against `known`. Each note is one line
--- (`line: message`), in the order of `candidates`.
---
--- Each library function's words and patterns are computed once rather than once per candidate, and each candidate's
--- text is lowercased once. Shared words are counted only for library functions found through an inverted word index
--- using a candidate's rarest words, so pairs that cannot be similar cost nothing. A caller comparing many modules
--- against one `known` list can build the index once with [`near.index`] and pass it as `prepared`.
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
      -- Count all shared words once for each library function matched by one of the rarest words.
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

--- Returns the rarest words from `candidates` (ranked by `docs_words` in `databases`) such that any library function
--- matching a candidate must contain at least one of them. Returns nil if the whole library must be read: when any
--- candidate is named for a command, when the word count exceeds [`MOST_WORDS`], or when a database lists no words.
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

--- Returns every exported public standard-library symbol documented in `databases`, each once. The first database to
--- cover a module wins for that module, and a database without a `docs` table contributes nothing. If `candidates` is
--- given, returns only the symbols that [`near.notes`] can use for them, matched by shared words when that is
--- quicker.
function near.known(databases: {Sqlite.Handle}, candidates?: {near.Candidate}): {near.Known}?, string
  local out: mut {near.Known} = {}
  local wanted = if candidates ~= nil then sought(candidates, databases) else nil end
  if wanted ~= nil and #wanted == 0 then return out, "" end
  local owner: mut {string: integer} = {}
  -- The databases that hold docs, in order.
  local read: mut {Sqlite.Handle} = {}
  for index, db in ipairs(databases) do
    -- Match either the table or a view standing in for a table withheld by a test store, whose query fails.
    local tables, tables_trouble = db:rows(
      "SELECT 1 FROM sqlite_schema WHERE type IN ('table', 'view') AND name = 'docs'")
    if tables == nil then
      return nil, tostring(tables_trouble)
    end
    local rows: Sqlite.Rows = {}
    if #tables > 0 then
      local found, trouble: Sqlite.Rows?, Failure?
      if wanted ~= nil then
        -- A word contains only letters, digits and `_`, so it needs no escaping inside quotes.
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
          -- An earlier database may cover the module even if no row for it was found.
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
          -- Without the `@entry` lines, which `docs_fts` leaves out.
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
