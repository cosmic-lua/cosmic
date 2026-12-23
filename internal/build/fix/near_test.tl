--- [`internal.build.fix.near`] on fixture databases. That the standard library as
--- it stands earns no note against itself is held by `cosmic
--- check .`, which fails on a note on it ([`internal.build.tree_checks`]'
--- `standard`), not here.

local closure_store = require("internal.build.closure_store")
local near = require("internal.build.fix.near")
local Sqlite = require("cosmic.sqlite")
local fixture = require("internal.build.docs_fixture")

--- Lines as one source file's text.
local function joined(...: string): string
  return table.concat({ ... }, "\n") .. "\n"
end

--- What [`near.known`] offers from the database the tree `files` builds
--- to, as [`internal.build.docs_fixture`] makes it with the build's own code, and
--- each entry by the name it was written as, which must all be there.
local function known_of(dir: string, files: {string: string},
                        wanted: {string}): {near.Known}, {string: near.Known}
  local found = assert(near.known({ fixture.database(dir, files) }))
  local by_source: mut {string: near.Known} = {}
  for _, entry in ipairs(found) do
    by_source[entry.source_symbol] = entry
  end
  for _, name in ipairs(wanted) do
    assert(by_source[name] ~= nil, name .. " is not among what the build offers")
  end
  return found, by_source
end

--- A few of the standard library's own functions, and a raw binding.
local function standard(dir: string): {near.Known}
  return (known_of(dir, {
    ["cosmic/proc.tl"] = joined(
      "local record Proc",
      "end",
      "",
      "--- Where a shell's `which` or `command -v` finds the program `name`.",
      "function Proc.find(name: string): string",
      "  return name",
      "end",
      "",
      "return Proc"),
    ["cosmic/fs.tl"] = joined(
      "local record Fs",
      "end",
      "",
      "--- Creates a directory and every missing directory above it, as",
      "--- `mkdir -p` does.",
      "function Fs.mkdirs(path: string): boolean",
      "  return path ~= \"\"",
      "end",
      "",
      "--- Closes a descriptor.",
      "function Fs.close(fd: integer)",
      "end",
      "",
      "return Fs"),
    ["cosmic/json.tl"] = joined(
      "local record Json",
      "end",
      "",
      "--- Any JSON value; see `decode_object` or `decode_array`.",
      "function Json.decode(text: string): any",
      "  return text",
      "end",
      "",
      "return Json"),
    ["cosmic/stream.tl"] = joined(
      "local record Stream",
      "end",
      "",
      "--- Ends the stream; the writer's `close` flushes first.",
      "function Stream.close(s: Stream)",
      "end",
      "",
      "return Stream"),
    ["cosmic/sys.d.tl"] = joined(
      "--- @kind binding",
      "local record syscalls",
      "  --- mkdir(2).",
      "  mkdir: function(path: string, mode: integer): boolean",
      "end",
      "",
      "return syscalls"),
  }, { "Proc.find", "Fs.mkdirs", "Fs.close", "Json.decode", "Stream.close",
    "syscalls.mkdir" }))
end

--- A function named for what another module's function stands in for
--- earns a note naming that function.
local function test_a_name_another_module_stands_in_for_is_noted(dir: string)
  local notes = near.notes("tools.paths", {
    { source_symbol = "Paths.which", text = "Finds a program.", line = 7 },
    { source_symbol = "Paths.mkdir", text = "Makes a directory.", line = 9 },
  }, standard(dir))
  assert(#notes == 2, tostring(#notes))
  assert(notes[1]:find("^7: Paths.which: Proc.find %(cosmic.proc%) stands in for `which`"),
    notes[1])
  assert(notes[2]:find("^9: Paths.mkdir: Fs.mkdirs %(cosmic.fs%) stands in for `mkdir`"),
    notes[2])
end

--- A sibling that calls the bare name a command stands in for it too;
--- one that names the function as code, or another form of the command,
--- does not.
local function test_a_sibling_that_names_the_command_is_noted(dir: string)
  local known = standard(dir)
  local which: {near.Candidate} = { { source_symbol = "Proc.which", text = "Finds a program.", line = 7 } }
  local notes = near.notes("cosmic.proc", which, known)
  assert(#notes == 1, tostring(#notes))
  assert(notes[1]:find("^7: Proc.which: Proc.find %(cosmic.proc%) stands in for `which`"), notes[1])
  assert(#near.notes("cosmic.fs", {
    { source_symbol = "Fs.mkdir", text = "Makes a directory.", line = 9 },
  }, known) == 0, "`mkdir -p` is another form of the command")
  local sibling = known_of(dir, { ["cosmic/hold.tl"] = joined(
    "local record Hold",
    "end",
    "",
    "--- Takes the hold `kill` ends.",
    "function Hold.take(name: string): string",
    "  return name",
    "end",
    "",
    "--- Raises as `kill` does, and is refused like `kill`.",
    "function Hold.drop(name: string)",
    "end",
    "",
    "return Hold") }, { "Hold.take", "Hold.drop" })
  assert(#near.notes("cosmic.hold", {
    { source_symbol = "Hold.kill", text = "Ends it.", line = 3 },
  }, sibling) == 0, "a reference to the function itself")
end

--- A sibling in the same module names the function it refers to, not
--- a command; a name another public symbol already carries means that
--- symbol; and a function whose own documentation names the other knows
--- of it already. None is noted.
local function test_references_and_known_names_are_not_noted(dir: string)
  local known = standard(dir)
  assert(#near.notes("cosmic.json", {
    { source_symbol = "Json.decode_object", text = "An object.", line = 3 },
  }, known) == 0)
  assert(#near.notes("tools.io", {
    { source_symbol = "Io.close", text = "Closes it.", line = 3 },
  }, known) == 0)
  assert(#near.notes("tools.paths", {
    { source_symbol = "Paths.which", text = "Proc.find, with a default.", line = 3 },
  }, known) == 0)
  assert(#near.notes("tools.paths", {
    { source_symbol = "Paths.which", text = "Like `find`, with a default.", line = 3 },
  }, known) == 0)
  -- A bare verb that happens to be the other's name names nothing.
  assert(#near.notes("tools.paths", {
    { source_symbol = "Paths.which", text = "Finds the program on the PATH.", line = 3 },
  }, known) == 1)
  -- A name a public type carries is taken too.
  local sourced = known_of(dir, { ["cosmic/rand.tl"] = joined(
    "local record Rand",
    "  record Source",
    "  end",
    "end",
    "",
    "--- Bytes from the system, unlike a `Source`.",
    "function Rand.entropy(count: integer): string",
    "  return tostring(count)",
    "end",
    "",
    "return Rand") }, { "Rand.Source", "Rand.entropy" })
  assert(#near.notes("cosmic.store", {
    { source_symbol = "Store.source", text = "A module's source.", line = 3 },
  }, sourced) == 0)
end

--- Only a command or C call is taken as what a function stands in for:
--- documentation backticks keywords, fields and examples as well.
local function test_only_a_command_is_a_stand_in(dir: string)
  local keyworded = known_of(dir, { ["cosmic/json.tl"] = joined(
    "local record Json",
    "end",
    "",
    "--- Any value; narrow it with `is`, then `finish` the reader.",
    "function Json.decode(text: string): any",
    "  return text",
    "end",
    "",
    "return Json") }, { "Json.decode" })
  assert(#near.notes("tools.m", {
    { source_symbol = "M.is", text = "Whether.", line = 1 },
    { source_symbol = "M.finish", text = "Ends.", line = 2 },
  }, keyworded) == 0)
  -- cosmic.removed names removed functions as examples, not stand-ins.
  local removed = known_of(dir, { ["cosmic/removed.tl"] = joined(
    "local record module",
    "end",
    "",
    "--- What replaced a removed name, as for (`os`, `getenv`).",
    "function module.message(name: string, field: string): string",
    "  return name .. field",
    "end",
    "",
    "return module") }, { "module.message" })
  assert(#near.notes("tools.m", {
    { source_symbol = "M.getenv", text = "A variable.", line = 1 },
  }, removed) == 0)
end

--- A name another function backticks as its own parameter is not what
--- it stands in for, even a command's name.
local function test_a_parameter_is_not_a_stand_in(dir: string)
  local list = known_of(dir, { ["cosmic/fs.tl"] = joined(
    "local record Fs",
    "end",
    "",
    "--- Every entry of a directory; `sort` orders them by name.",
    "function Fs.list(path: string, sort?: boolean): {string}",
    "  return {}",
    "end",
    "",
    "return Fs") }, { "Fs.list" })
  assert(#near.notes("cosmic.stream", {
    { source_symbol = "Stream.sort", text = "Sorts lines.", line = 3 },
  }, list) == 0)
end

--- A method named like a command is called on a value and stands in for
--- nothing.
local function test_a_method_is_not_a_stand_in(dir: string)
  local list = known_of(dir, { ["cosmic/fs.tl"] = joined(
    "local record Fs",
    "end",
    "",
    "--- Removes a file, as `unlink` does.",
    "function Fs.remove(path: string): boolean",
    "  return true",
    "end",
    "",
    "return Fs") }, { "Fs.remove" })
  local function noted(method: boolean): integer
    return #near.notes("tools.lru", {
      { source_symbol = "Lru.unlink", text = "Drops an entry.", line = 3, method = method },
    }, list)
  end
  assert(noted(false) == 1)
  assert(noted(true) == 0)
end

--- Two doc comments in nearly the same words are noted; short ones
--- are not compared, and a function is never compared with itself.
local function test_nearly_the_same_words_are_noted(dir: string)
  local long = known_of(dir, { ["cosmic/proc.tl"] = joined(
    "local record Proc",
    "end",
    "",
    "--- Where the program name would run from, searched along the PATH",
    "--- directories in order, first executable file wins.",
    "function Proc.find(name: string): string",
    "  return name",
    "end",
    "",
    "return Proc") }, { "Proc.find" })
  local notes = near.notes("cosmic.proc", {
    { source_symbol = "Proc.locate", line = 12,
      text = "Where the program name would run from: searched along PATH " ..
        "directories in order, the first executable file wins." },
    { source_symbol = "Proc.find", line = 20,
      text = "Where the program name would run from, searched along the PATH " ..
        "directories in order, first executable file wins." },
  }, long)
  assert(#notes == 1, tostring(#notes))
  assert(notes[1]:find("^12: Proc.locate: Proc.find %(cosmic.proc%) is documented in nearly"),
    notes[1])
  local short = known_of(dir, { ["cosmic/proc.tl"] = joined(
    "local record Proc",
    "end",
    "",
    "--- Where it runs.",
    "function Proc.find(name: string): string",
    "  return name",
    "end",
    "",
    "return Proc") }, { "Proc.find" })
  assert(#near.notes("tools.x", {
    { source_symbol = "X.find", text = "Where it runs.", line = 1 },
  }, short) == 0)
end

--- A database built before the `docs` table existed offers nothing,
--- rather than failing every fix.
local function test_a_database_without_docs_offers_nothing()
  local bare = assert(Sqlite.memory())
  local found, trouble = near.known({ bare })
  assert(found ~= nil and #found == 0, trouble)
end

--- A database whose `docs` is a view of rows a test's store withholds fails the read, and is not taken for one that
--- documents nothing.
local function test_a_database_that_withholds_its_docs_fails()
  local withheld = assert(Sqlite.memory())
  assert(withheld:exec(closure_store.withheld_view("docs")))
  local found, trouble = near.known({ withheld })
  assert(found == nil and trouble:find("store_text = true", 1, true) ~= nil, trouble)
end

--- The symbols read for a few candidates give the notes the whole library gives: a word cut from a longer one
--- (`caf` of `café`) or said on an `@entry` line, which the index of words lacks, makes no pair, and a module is
--- the first database's though only a later one's row of it shares a word. A command's stand-in is found too.
local function test_the_symbols_read_for_candidates_give_the_notes_of_all(dir: string)
  local function proc(text: string): string
    return joined("local record Proc", "end", "", text, "function Proc.find(name: string): string", "  return name",
      "end", "", "return Proc")
  end
  local first = fixture.database(dir, { ["cosmic/proc.tl"] = proc("--- Another matter."), ["cosmic/fs.tl"] = joined(
    "local record Fs",
    "end",
    "",
    "--- Copies every byte between two open descriptors until none remain.",
    "function Fs.copy(from: integer, to: integer)",
    "end",
    "",
    "--- Seven words tell nothing, café debé fadé gabé.",
    "--- @entry daemon keeper runner starter",
    "function Fs.told(path: string): string",
    "  return path",
    "end",
    "",
    "--- Makes a directory, as `mkdir -p` does.",
    "function Fs.make(path: string)",
    "end",
    "",
    "return Fs") })
  local second = fixture.database(dir, {
    ["cosmic/proc.tl"] = proc("--- Where a program would run from on this very host."),
  })
  local databases = { first, second }
  local all = assert(near.known(databases))
  local function noted(name: string, text: string): integer, integer
    local mine: {near.Candidate} = { { source_symbol = name, text = text, line = 1 } }
    local found = assert(near.known(databases, mine))
    local notes = near.notes("tools.x", mine, found)
    assert(table.concat(notes, "\n") == table.concat(near.notes("tools.x", mine, all), "\n"), text)
    return #notes, #found
  end
  local notes, read = noted("X.pump", "Copies every byte between two open descriptors until none remains.")
  assert(notes == 1 and read == 1, tostring(notes) .. " notes of " .. tostring(read) .. " symbols")
  noted("X.seek", "Where a program would run from on this very host.")
  -- Four of eight words are looked up, the rarest: here those that no index holds.
  noted("X.tell", "Seven words tell nothing, caf deb fad gab.")
  noted("X.tell", "Seven words tell nothing, daemon keeper runner starter.")
  notes, read = noted("X.mkdir", "A new place.")
  assert(notes == 1 and read == #all, "a command was not compared with the whole library")
  notes, read = noted("X.short", "Too short.")
  assert(notes == 0 and read == 0, "a comment too short to compare read the library")
end

--- One index of the library, made once and handed to the notes of each
--- module, notes what an index made for each module alone notes: a name
--- the module itself declares is no other module's, so `which` is taken
--- for every module but the one declaring `A.which`.
local function test_an_index_made_once_notes_as_one_made_each_time()
  local library: {near.Known} = {
    { module = "cosmic.a", symbol = "A.which", source_symbol = "A.which",
      signature = "function A.which()", text = "Looks a name up.", kind = "function" },
    { module = "cosmic.proc", symbol = "Proc.find", source_symbol = "Proc.find",
      signature = "function Proc.find()", kind = "function",
      text = "Where a program would run from, as `which` finds it." },
  }
  local prepared = near.index(library)
  local candidates: {near.Candidate} = {
    { source_symbol = "X.which", text = "Finds a program.", line = 1 },
  }
  local counts: {string: integer} = { ["cosmic.a"] = 1, ["tools.x"] = 0 }
  for module, count in pairs(counts) do
    local alone = near.notes(module, candidates, library)
    local shared = near.notes(module, candidates, library, prepared)
    assert(#shared == count, module .. ": " .. table.concat(shared, "\n"))
    assert(table.concat(alone, "\n") == table.concat(shared, "\n"), module)
  end
end

--- The notes of documents in nearly the same words are those a comparison of every pair finds: looking only at the
--- functions a candidate's rarest words lead to misses none. The documents draw from a few words, so many pairs share
--- most of theirs, around the share that makes a note.
local function test_the_rarest_words_find_every_pair_a_full_comparison_does()
  local vocabulary: mut {string} = {}
  for i = 1, 14 do
    local word = "word" .. string.char(96 + i) .. "x"
    vocabulary[#vocabulary + 1] = word
  end
  local seed = 7
  local function draw(limit: integer): integer
    seed = (seed * 1103515245 + 12345) % 2147483648
    return seed % limit + 1
  end
  --- A document of distinct words, and the set of them.
  local function document(): string, {string: boolean}
    local set: mut {string: boolean} = {}
    local list: mut {string} = {}
    for _ = 1, 6 + draw(6) do
      local word = assert(vocabulary[draw(#vocabulary)])
      if set[word] ~= true then
        set[word] = true
        list[#list + 1] = word
      end
    end
    return table.concat(list, " ") .. ".", set
  end
  local library: mut {near.Known} = {}
  local sets: mut {{string: boolean}} = {}
  for i = 1, 60 do
    local text, set = document()
    local name = "K.f" .. tostring(i)
    library[#library + 1] = { module = "cosmic.k", symbol = name, source_symbol = name,
      signature = "function " .. name .. "()", text = text, kind = "function" }
    sets[#sets + 1] = set
  end
  local function size(set: {string: boolean}): integer
    local n = 0
    for _ in pairs(set) do
      n = n + 1
    end
    return n
  end
  local prepared = near.index(library)
  local found = 0
  for c = 1, 40 do
    local text, mine = document()
    local candidate: near.Candidate = { source_symbol = "x.g" .. tostring(c), text = text, line = c }
    local want: mut {string} = {}
    local a = size(mine)
    for i, other in ipairs(library) do
      local theirs = assert(sets[i])
      local b, together = size(theirs), 0
      for word in pairs(mine) do
        if theirs[word] == true then together = together + 1 end
      end
      if a >= 6 and b >= 6 and together / (a + b - together) >= 0.75 then
        want[#want + 1] = tostring(c) .. ": x.g" .. tostring(c) .. ": " .. other.source_symbol ..
          " (cosmic.k) is documented in nearly the same words; see cosmic docs " .. other.source_symbol
      end
    end
    local got = near.notes("x", { candidate }, library, prepared)
    assert(table.concat(got, "\n") == table.concat(want, "\n"), text .. "\ngot:\n" .. table.concat(got, "\n") ..
        "\nwant:\n" .. table.concat(want, "\n"))
    found = found + #want
  end
  assert(found > 0, "no pair was similar: the case tests nothing")
end
