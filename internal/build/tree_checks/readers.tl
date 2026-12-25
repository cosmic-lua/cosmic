--- The checks of the tree over who reads what: every reader of the compiler's identity named, every reader of a meta
--- row a key leaves out named in internal/build/meta_keys.tl, the build directory
--- spelled by its module alone, every shared cache one that `cosmic cache` lists, every familiar command finding what
--- stands in for it, `package` read by the files that may, text loaded only where allowed.

local cache_places = require("internal.build.cache_places")
local key_parts = require("internal.build.key_parts")
local meta_keys = require("internal.build.meta_keys")
local docs = require("internal.build.docs")
local Doc = require("cosmic.doc")
local Lexer = require("lang.lexer")
local String = require("cosmic.string")
local _ = require("internal.build.reads.all")
local type build_schema = require("internal.build.schema")
local type Build = build_schema.Build

local record tree_readers
end

--- Whether `line` reads one of the `meta` rows `entry.keys` by its quoted
--- name, as [`Store.meta`] takes it (or a function of the module that
--- passes it on, `meta_of`); or reads a row by a name no reader can see:
--- [`Store.meta`] called with anything but a string, or with a string and
--- more (`"image_" .. rest`); or takes [`Store.meta`] as a value, in code,
--- (after an `=`, a `,` or a `(`), where an alias or a callback would read
--- any row. A declaration of the
--- function is none of these.
local function reads(line: string, entry: key_parts.MetaReaders): boolean
  -- Each read below names `meta`: a line without it is looked at no further.
  if line:find("meta", 1, true) == nil then return false end
  if line:find("^%s*function ") ~= nil then return false end
  for _, name in ipairs(entry.keys) do
    for _, quote in ipairs({ '"', "'" }) do
      for _, call in ipairs({ "meta", "meta_of" }) do
        if line:find(call .. "%(%s*" .. quote .. name .. quote) ~= nil then return true end
      end
    end
  end
  if line:find("Store%.meta%(%s*[^\"'%s]") ~= nil then return true end
  if line:find("Store%.meta%(%s*[\"'][^\"']*[\"']%s*%.%.") ~= nil then return true end
  if line:find("^%s*%-%-") == nil then
    local at = 1
    while true do
      local first, last = line:find("Store%.meta", at, false)
      if first == nil or last == nil then break end
      local rest = line:sub(last + 1)
      local before = line:sub(1, first - 1)
      if rest:find("^%s*%(") == nil and rest:find("^[%w_\"'`]") == nil and
          before:find("[=,(]%s*$") ~= nil and before:find("==%s*$") == nil then
        return true
      end
      at = last + 1
    end
  end
  return false
end

--- Whether `line`, code rather than a whole-line comment, quotes `key`.
local function quotes(line: string, key: string): boolean
  if line:find("^%s*%-%-") ~= nil then return false end
  return line:find('"' .. key .. '"', 1, true) ~= nil or line:find("'" .. key .. "'", 1, true) ~= nil
end

--- Each module of `db` that reads a row of the group `group` of
--- [`internal.build.key_parts`]' [`meta_readers`] (`compiler`, `image_hash`)
--- and `named` (by default the group's `readers` and `carriers`) does not
--- name, and then each it names that no longer reads one.
---
--- A module reads one through [`Store.meta`], or in SQL over a handle
--- [`Store.databases`] returns: a module that refers to that function, by
--- the checker's `uses` rows, and quotes the row's name. [`Store.meta`]
--- raises for a row a test's store withholds, but a query finds no row, so
--- this check alone sees a read in SQL.
---
-- TODO: see a module that is only handed such a handle, and one that runs a
-- statement or binds a key another module spells, once the checker's report
-- says which calls a value of [`Store.databases`] reaches.
--- A worker is given such a row only where its closure holds a reader the
--- map names ([`internal.build.key_parts`]'s `reads_meta`): the compiler's identity
--- is given by the running tool and held in the key of that test alone,
--- and a closure store carries `image_hash` for it alone. A reader the map
--- misses would leave a verdict standing that turned on a value no key
--- held, or be given no row.
function tree_readers.meta_readers(db: Build, group: string, named?: {string}): {string}
  local entry = key_parts.meta_group(group)
  if entry == nil then
    return { group .. " is no group of internal/build/key_parts.tl's `meta_readers`" }
  end
  local rows, trouble = db:rows(
    "SELECT path, CAST(inflate(source) AS TEXT) FROM modules ORDER BY path")
  if rows == nil then
    return { "reading the modules' sources: " .. tostring(trouble) }
  end
  local openers, openers_trouble = db:rows(
    "SELECT DISTINCT from_module FROM uses WHERE module = 'cosmic.store' AND symbol IN ('databases', 'Store.databases')")
  if openers == nil then
    return { "reading the uses of Store.databases: " .. tostring(openers_trouble) }
  end
  local opens: mut {string: boolean} = {}
  for _, row in ipairs(openers) do
    opens[row:text(1)] = true
  end
  local found: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    local source = row:text(2)
    local queries = opens[row:text(1)] == true
    local function reads_row(line: string): boolean
      if reads(line, entry) then return true end
      if queries then
        for _, key in ipairs(entry.keys) do
          if quotes(line, key) then return true end
        end
      end
      return false
    end
    -- A source that never names `meta` has no line that reads it.
    for line in String.lines(if source:find("meta", 1, true) ~= nil then source else "" end) do
      if reads_row(line) then
        found[row:text(1)] = true
        break
      end
    end
  end
  local listed: mut {string: boolean} = {}
  local names: mut {string} = {}
  if named ~= nil then
    for _, name in ipairs(named) do
      names[#names + 1] = name
    end
  else
    for _, name in ipairs(entry.readers) do
      names[#names + 1] = name
    end
    for _, name in ipairs(entry.carriers) do
      names[#names + 1] = name
    end
  end
  for _, name in ipairs(names) do
    listed[name] = true
  end
  local what = table.concat(entry.keys, "/")
  local missing, stale: mut {string}, mut {string} = {}, {}
  for name in pairs(found) do
    if listed[name] ~= true then
      missing[#missing + 1] = name .. " reads the meta row " .. what .. ", but " ..
        "internal/build/key_parts.tl's `meta_readers." .. group .. "` does not name it, so no key " ..
        "of a test that runs it holds it"
    end
  end
  for name in pairs(listed) do
    if found[name] ~= true then
      stale[#stale + 1] = name .. " is named in internal/build/key_parts.tl's " ..
        "`meta_readers." .. group .. "`, but no longer reads the meta row " .. what .. " -- remove it"
    end
  end
  table.sort(missing)
  table.sort(stale)
  for _, line in ipairs(stale) do
    missing[#missing + 1] = line
  end
  return missing
end

--- Each module of `db`, tests, fixtures and [`internal.build.meta_keys`]
--- apart, that quotes the key of a row `rows` (by default
--- [`internal.build.meta_keys`]' own) leaves out of a key but that row's
--- `readers` does not name, and then each it names that no longer
--- quotes it. A reader the registry misses could turn a verdict on a row
--- no key holds, so it is argued in the registry first.
function tree_readers.left_out_readers(db: Build, rows?: {meta_keys.Row}): {string}
  local registry = rows or meta_keys.rows
  local modules, trouble = db:rows(
    "SELECT path, CAST(inflate(source) AS TEXT) FROM modules WHERE file GLOB '*.tl' AND " ..
      "file NOT GLOB '*_test.tl' AND file NOT GLOB '*_fixture.tl' AND path <> 'internal.build.meta_keys' " ..
      "ORDER BY path")
  if modules == nil then
    return { "reading the modules' sources: " .. tostring(trouble) }
  end
  local missing, stale: mut {string}, mut {string} = {}, {}
  for _, row in ipairs(registry) do
    local found: mut {string: boolean} = {}
    for _, module in ipairs(modules) do
      local source = module:text(2)
      if source:find(row.key, 1, true) ~= nil then
        for line in String.lines(source) do
          if quotes(line, row.key) then
            found[module:text(1)] = true
            break
          end
        end
      end
    end
    local listed: mut {string: boolean} = {}
    for _, name in ipairs(row.readers) do
      listed[name] = true
      if found[name] ~= true then
        stale[#stale + 1] = name .. " is named among the readers of the meta row " .. row.key ..
          " in internal/build/meta_keys.tl, but no longer quotes it -- remove it"
      end
    end
    for name in pairs(found) do
      if listed[name] ~= true then
        missing[#missing + 1] = name .. " quotes the meta row " .. row.key .. ", which a key of a test leaves " ..
          "out, but internal/build/meta_keys.tl does not name it among the row's readers: say there why its " ..
          "read turns no verdict, or hold the row"
      end
    end
  end
  table.sort(missing)
  table.sort(stale)
  for _, line in ipairs(stale) do
    missing[#missing + 1] = line
  end
  return missing
end

--- The files of the tree that may spell a path under the build directory
--- themselves rather than ask [`internal.build.paths`], each with why.
local spelled: {string: string} = {
  ["internal/build/key_parts.tl"] = "names the build directory in a verdict key by the name a " ..
    "declaration gives it, `o` below the tree's marker, wherever the host keeps it",
  ["ci/orchestration.tl"] = "checks that a source archive it made holds no o/, a checkout's " ..
    "build directory by its name in the tree, which ci/ cannot ask internal.build.paths for: it runs " ..
    "on the pinned release from a copy of ci/ alone",
  ["ci/run_local_proof.tl"] = "plants a fake cosmic at o/bin of a fixture checkout, where " ..
    "bin/cosmic looks for it there; ci/ runs from a copy of ci/ alone and cannot ask internal.build.paths",
  ["internal/build/identity.tl"] = "skips a checkout-local o/ from the input walk (a stale ci/o, " ..
    "from when ci/ was a tree of its own), by its name in the tree, which a stale one " ..
    "keeps wherever the build directory goes",
  ["eval/check/grade.tl"] = "names the o/ of an arena whose cosmic is from before internal.build.paths and " ..
    "cannot say where its build directory is",
}

--- Whether `line`, code rather than a comment, joins a path to `/o`: a
--- build directory spelled by hand.
local function spells_build_directory(line: string): boolean
  if line:find("^%s*%-%-") ~= nil then return false end
  return line:find("%.%.%s*([\"'])/o%1") ~= nil or line:find("%.%.%s*[\"']/o/") ~= nil
end

--- Each line of a module of `db` but a test that spells a path under the
--- build directory by hand -- `root .. "/o"` -- where `excused` (by
--- default [`spelled`]) does not name its file, as `<file>:<line>: ...`,
--- and then each file `excused` names that no longer does. Only
--- [`internal.build.paths`] says where a build directory is, so boot, the verbs and
--- the rebuild lock cannot come to name different ones.
function tree_readers.build_directory(db: Build, excused?: {string: string}): {string}
  excused = excused or spelled
  local rows, trouble = db:rows(
    "SELECT file, CAST(inflate(source) AS TEXT) FROM modules " ..
      "WHERE file GLOB '*.tl' AND file NOT GLOB '*_test.tl' ORDER BY file")
  if rows == nil then
    return { "reading the modules' sources: " .. tostring(trouble) }
  end
  local out: mut {string} = {}
  local found: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    local number = 0
    for line in String.lines(row:text(2)) do
      number = number + 1
      if spells_build_directory(line) then
        found[row:text(1)] = true
        if excused[row:text(1)] == nil then
          out[#out + 1] = row:text(1) .. ":" .. tostring(number) .. ": spells the build directory " ..
            "by hand; ask internal.build.paths' `resolve` for it, or for the path under it"
        end
      end
    end
  end
  local stale: mut {string} = {}
  for file in pairs(excused) do
    if found[file] ~= true then
      stale[#stale + 1] = file .. ": excused in internal/build/tree_checks/readers.tl's `spelled`, but no " ..
        "longer spells the build directory -- remove it"
    end
  end
  table.sort(stale)
  for _, line in ipairs(stale) do
    out[#out + 1] = line
  end
  return out
end

--- What a newcomer types first, and the function that stands in for it.
local stand_ins_expected: {{string}} = {
  { "which", "Proc.find" },
  { "command -v", "Proc.find" },
  { "Proc.which", "Proc.find" },
  { "cp -R", "Fs.copy_tree" },
  { "mkdir -p", "Fs.mkdirs" },
  { "rm -rf", "Fs.remove_tree" },
  { "unlink", "Fs.remove" },
  { "ls", "Fs.list" },
  { "find type", "Fs.walk" },
  { "mktemp", "Fs.mkdtemp" },
  { "realpath", "Fs.absolute" },
  { "mv", "Fs.rename" },
  { "ln -s", "Fs.symlink" },
  { "touch", "Fs.set_mtime" },
  { "nproc", "Proc.cpu_count" },
  { "isatty", "Proc.tty" },
  { "getpid", "Proc.pid" },
  { "curl", "Http.download" },
  { "wget", "Http.download" },
  { "tar -x", "Archive.extract" },
  { "unzip", "Archive.extract" },
  { "sha256sum", "Hash.hex_sha256" },
  { "sleep", "Clock.sleep" },
  { "getentropy", "Rand.entropy" },
  { "getenv", "Env.get" },
  { "urandom", "Rand.entropy" },
}

--- Each of `cases` (by default the tree's own), a command or call and
--- the function that stands in for it, that `cosmic docs <command>`,
--- looked up the way a project sees the standard library in `db`, does
--- not show that function first, after any raw [`cosmic.sys`]
--- binding of that name. What a newcomer types first is the command or
--- call they would have used elsewhere, so a doc comment that stops
--- naming its command is caught here, not by the next person who writes
--- the function again.
function tree_readers.stand_ins(db: Build, cases?: {{string}}): {string}
  local looked, trouble = docs.view({ db }, { true })
  if looked == nil then
    return { "reading the docs: " .. trouble }
  end
  local out: mut {string} = {}
  for _, case in ipairs(cases or stand_ins_expected) do
    local query, wanted = case[1], case[2]
    if query == nil or wanted == nil then
      out[#out + 1] = "a stand-in case is the query a newcomer types and the function that stands in for it"
    else
      local found, lookup_trouble = Doc.lookup(looked, query)
      local first = "nothing"
      if found == nil then
        first = "nothing (" .. tostring(lookup_trouble) .. ")"
      else
        -- A raw binding of the same name may come first; what stands in
        -- for it must come right after.
        for _, entry in ipairs(found) do
          if entry.module ~= "cosmic.sys" then
            first = entry.source_symbol
            break
          end
        end
      end
      if first ~= wanted then
        out[#out + 1] = "`cosmic docs " .. query .. "` answers " .. first .. " first, not " ..
          wanted .. " -- name the command in " .. wanted .. "'s doc comment"
      end
    end
  end
  return out
end

--- Whether `text` holds `word` with no letter, digit or `_` on either side of it, as a token that is the word does, or
--- after the escape `\z`, which a string's value leaves out: a source that does not is not lexed.
local function holds_word(text: string, word: string): boolean
  local from = 1
  while true do
    local first, last = text:find(word, from, true)
    if first == nil or last == nil then return false end
    if text:find("^[%w_]", last + 1) == nil and (first == 1 or text:find("^[%w_]", first - 1) == nil or
        text:sub(math.max(first - 2, 1), first - 1) == "\\z") then
      return true
    end
    from = last + 1
  end
end

--- The files that may read `package`, tests apart: the table that holds the loaded modules, the searchers that find them, `preload`,
--- `searchpath`, `loadlib` and the search paths. A module that reads them can load a module by a name it computes, which
--- the build does not see as an edge, so `require`, the one way the build follows, is the only way the rest load one.
local packagers: {string: string} = {
  ["internal/build/link_resolve.tl"] = "refuses a step into `package.loaded` or `package.preload` when it resolves a name",
  ["internal/build/removed_fix.tl"] = "reads the catalog from `package.loaded`",
  ["cmd/cosmic/sandbox.tl"] = "asks whether the core preloads a module",
  ["internal/build/test_child.tl"] = "names the modules a test's child has loaded, for the test that asks what a child loaded",
  ["internal/build/test_worker.tl"] = "holds `require` to a test's closure through the searchers and `package.loaded`",
  ["cosmic/store.tl"] = "reads the store's searcher",
}

--- Each read of `package` in `text`, that of the file `file` of the tree, unless it is one of `files` (by default [`packagers`]), as
--- `<file>:<line>: reads \`package\`...`: a name `package` that is no field (`t.package`, `s:package()`, `{ package = 1 }`, a field `package: T` declared),
--- so that an alias (`local p = package`), an index (`package["searchers"]`) and each field are all found.
function tree_readers.package_readers(file: string, text: string, files?: {string: string}): {string}
  local permitted = files or packagers
  local out: mut {string} = {}
  -- A test is exempt: the worker holds it to its closure, so a test that reads `package` can load nothing the build
  -- does not follow, and it is no module a program carries.
  if permitted[file] == nil and file:match("_test%.tl$") == nil and
      holds_word(text, "package") then
    local tokens = Lexer.lex(text, file).tokens
    for i, word in ipairs(tokens.text) do
      if word == "package" and tokens.kind[i] == "identifier" then
        local before, after = tokens.text[i - 1], tokens.text[i + 1]
        local is_field = before == "." or before == ":" or after == ":" or
          ((before == "{" or before == ",") and after == "=")
        if not is_field then
          out[#out + 1] = file .. ":" .. tostring(tokens.y[i]) .. ": reads `package`, which only the files " ..
            "internal/build/tree_checks/readers.tl's `packagers` names may: a module loads what it needs by `require` of a " ..
            "literal name, which the build follows, and not through the searchers or the table of loaded modules"
        end
      end
    end
  end
  return out
end

--- The files that turn text into a chunk, tests apart: `load` and the names of its family, which build a function from
--- Lua text. What such a chunk is handed is what it can reach, and a chunk of text no checker read reaches the
--- library with the checks the library would otherwise rely on being dead. So each file here loads text the build
--- itself wrote or a constant, and the reason says which; a file that loads other text is a path by which unchecked Lua
--- reaches `cosmic.*`, and is not added without the owner's say.
local loaders: {string: string} = {
  ["internal/build/child_policy_database_fixture.tl"] = "the main of a fixture program, a constant chunk of the test support",
  ["internal/build/database_start_fixture.tl"] = "the modules of a fixture database, compiled by the build and loaded to test a start",
  ["cosmic/fuzz.tl"] = "the constant chunk `return __cosmic_tc`, the hook a checked run defines",
  ["internal/build/load_module.tl"] = "the named loader: the constant chunk `return require((...))`",
  ["internal/build/lua_tail.tl"] = "the Lua the compiler wrote, loaded in an environment of its own to dump its bytecode or to probe its locals",
  ["cmd/cosmic/sandbox.tl"] = "the script the checker compiled ([`internal.build.standalone`]'s `code`), as the main of a sealed program",
  ["internal/build/repl.tl"] = "the constant chunks that give an entry of `cosmic repl` its globals, run it and read a table it gave",
  ["internal/build/standalone.tl"] = "the Lua the checker compiled from a file or a `-e` chunk, or kept from such a compile",
  ["internal/build/template_fixture.tl"] = "the Lua of a template a test compiled, loaded to render the test's page",
  ["internal/build/test_worker.tl"] = "the constant chunk that reads a value's metatable in the form the compiler writes",
  ["cosmic/errors_example.tl"] = "shows what a chunk built by `load` does with a method that is missing",
  ["cosmic/removed_example.tl"] = "shows what a chunk built by `load` is told of a removed name",
  ["lang/check_programs.tl"] = "the Lua the checker wrote of the programs it is tested on",
}

--- Each use of `load`, `loadfile`, `dofile` or `loadstring` as a name in `text`, that of the file `file` of the tree,
--- unless it is one of `files` (by default [`loaders`]) or a test, as `<file>:<line>: ...`: a name that is no field (`t.load`, `s:load()`, a field
--- `load: T` declared) and no function being defined, so that a call, an alias and an argument are all found.
function tree_readers.text_loaders(file: string, text: string, files?: {string: string}): {string}
  local permitted = files or loaders
  local named: {string: boolean} = { load = true, loadfile = true, dofile = true, loadstring = true }
  local out: mut {string} = {}
  if permitted[file] == nil and file:match("_test%.tl$") == nil and
      file:match("%.tl$") ~= nil and (holds_word(text, "load") or holds_word(text, "loadfile") or
          holds_word(text, "dofile") or holds_word(text, "loadstring")) then
    local tokens = Lexer.lex(text, file).tokens
    local told = "which only the files internal/build/tree_checks/readers.tl's `loaders` names may: a function built from text is a " ..
      "path by which Lua no checker read reaches `cosmic.*`; load a module by `require` of a literal name"
    for i, word in ipairs(tokens.text) do
      local before, after = tokens.text[i - 1], tokens.text[i + 1]
      if named[word] == true and tokens.kind[i] == "identifier" then
        -- A field of the globals table is the function itself, whatever the receiver is called.
        local receiver = tokens.text[i - 2]
        local is_field = before == "." or before == ":" or after == ":" or before == "function" or
          ((before == "{" or before == ",") and after == "=")
        if before == "." and (receiver == "_G" or receiver == "_ENV") then is_field = false end
        if not is_field then
          out[#out + 1] = file .. ":" .. tostring(tokens.y[i]) .. ": uses `" .. word .. "`, " .. told
        end
      elseif (word == "_G" or word == "_ENV") and tokens.kind[i] == "identifier" then
        -- `_G["load"]` and `rawget(_G, "load")` name it by a string.
        local by_string = false
        if (after == "[" or after == ",") and tokens.kind[i + 2] == "string" then
          local value = tokens.value[i + 2]
          by_string = value ~= nil and named[value] == true
        end
        if by_string then
          out[#out + 1] = file .. ":" .. tostring(tokens.y[i]) .. ": uses a function of the globals by its name, " .. told
        end
      end
    end
  end
  return out
end

--- The one file that sends descriptors, tests apart, and why.
local senders: {string: string} = {
  ["internal/cosmic/handoff.tl"] = "holds each socket it sends until the receiver has it, as macOS needs",
}

--- Each use of `sendfds` as a field in `text`, that of the file `file` of the tree, unless it is one of `files` (by default
--- [`senders`]) or a test, as `<file>:<line>: ...`: the call and the function taken as a value alike, whatever name holds the module.
function tree_readers.descriptor_senders(file: string, text: string, files?: {string: string}): {string}
  local permitted = files or senders
  local out: mut {string} = {}
  if permitted[file] == nil and file:match("_test%.tl$") == nil and
      file:match("%.tl$") ~= nil and holds_word(text, "sendfds") then
    local tokens = Lexer.lex(text, file).tokens
    for i, word in ipairs(tokens.text) do
      local before = tokens.text[i - 1]
      local by_string = before == "[" and tokens.kind[i] == "string" and tokens.value[i] == "sendfds"
      if (word == "sendfds" and before == ".") or by_string then
        out[#out + 1] = file .. ":" .. tostring(tokens.y[i]) .. ": uses `sendfds`, which only the files " ..
          "internal/build/tree_checks/readers.tl's `senders` names may: macOS shuts a socket sent and closed before the " ..
          "receiver took it; send one with `internal.cosmic.handoff`'s `pass`, which holds it"
      end
    end
  end
  return out
end

--- The files that may ask for a shared cache by a name that is no literal, each with the functions of its own that pass
--- one on, whose second argument is then the name: `location` is called from other files too.
local cache_passers: {string: {string}} = {
  ["internal/build/shared_sqlite.tl"] = { "location" },
  ["internal/build/zig.tl"] = { "located", "named" },
  ["internal/build/zig_caches.tl"] = { "located" },
  -- It asks for each name of its own lists.
  ["internal/build/cache_places.tl"] = {},
}

--- Each place in `text`, that of the file `file` of the tree, that gives a shared cache ([`Fs.cache_dir`]) a name which
--- `known` (by default [`cache_places.known`]) does not hold, or a name that is no literal where `passers` (by default
--- [`cache_passers`]) does not name the file, or that takes `cache_dir` as a value, as
--- `<file>:<line>: ...`. It is for a new cache that nobody listed, and does not see every way round it: a passer under
--- another name, a file that `passers` names, a path joined by hand. A test and an example are exempt.
function tree_readers.cache_names(file: string, text: string, known?: {string}, passers?: {string: {string}}): {string}
  local out: mut {string} = {}
  local passed = passers or cache_passers
  if file:match("_test%.tl$") ~= nil or file:match("_example%.tl$") ~= nil then return out end
  local own = passed[file]
  if not holds_word(text, "cache_dir") and own == nil and text:find("shared_sqlite.location", 1, true) == nil then
    return out
  end
  local listed: mut {string: boolean} = {}
  for _, name in ipairs(known or cache_places.known()) do
    listed[name] = true
  end
  local tokens = Lexer.lex(text, file).tokens
  local words, kinds = tokens.text, tokens.kind
  local function refuse(at: integer, why: string)
    out[#out + 1] = file .. ":" .. tostring(tokens.y[at]) .. ": " .. why
  end
  --- Judges the name that token `at` begins, for the call at token `call`.
  local function judge(call: integer, at: integer)
    local after = words[at + 1]
    if kinds[at] == "string" and (after == "," or after == ")") then
      local name = (words[at] or ""):sub(2, -2)
      if listed[name] ~= true then
        refuse(call, "makes the shared cache " .. name .. ", which `cosmic cache` does not know; add it to `shared` or " ..
            "`kept` in internal/build/cache_places.tl")
      end
    elseif own == nil then
      refuse(call, "asks for a shared cache by a name that is no literal, so whether `cosmic cache` knows it cannot be " ..
          "told; write the name there")
    end
  end
  local aliased = false
  for i, word in ipairs(words) do
    if kinds[i] == "identifier" then
      local owner = if words[i - 1] == "." then words[i - 2] else nil end
      local before = if owner ~= nil then words[i - 3] else words[i - 1] end
      local called = words[i + 1] == "(" and before ~= "function"
      if word == "cache_dir" then
        -- Another function of the name takes no argument and is no field; `cache_dir = Fs.cache_dir` keeps the name.
        if called and words[i + 2] ~= ")" then
          judge(i, i + 2)
        elseif owner ~= nil and before == "=" and words[i - 4] == "cache_dir" then
          aliased = true
        elseif (owner ~= nil or aliased) and words[i + 1] ~= "(" then
          refuse(i, "takes `cache_dir` as a value, so the names it is given cannot be told; call it")
        end
      elseif called then
        local passes = word == "location" and owner == "shared_sqlite"
        for _, name in ipairs(own or {}) do
          passes = passes or (name == word and owner == nil)
        end
        if passes then
          local at, depth = i + 2, 0
          while words[at] ~= nil and (depth > 0 or words[at] ~= ",") do
            if words[at] == "(" then
              depth = depth + 1
            elseif words[at] == ")" then
              depth = depth - 1
            end
            at = at + 1
          end
          judge(i, at + 1)
        end
      end
    end
  end
  return out
end

--- Each `@param` or `@return` line of a comment in `text`, that of the Teal file `file` of the tree, as
--- `<file>:<line>: ...`. A signature gives the names and types already, and nothing holds such a line to it. A line of a
--- string is none, and the core's C headers keep theirs, which their declarations are made from.
function tree_readers.doc_tags(file: string, text: string): {string}
  local out: mut {string} = {}
  if text:find("@param", 1, true) == nil and text:find("@return", 1, true) == nil then
    return out
  end
  local tokens = Lexer.lex(text, file).tokens
  for at = 1, #tokens.text do
    for _, comment in ipairs(tokens.comments[at] or {}) do
      local tag = comment.text:match("^%-%-+%s*@(%a+)")
      if tag == "param" or tag == "return" then
        out[#out + 1] = file .. ":" .. tostring(comment.y) .. ": a comment has an `@" .. tag .. "` line; say it in the " ..
          "comment's prose, a parameter by its name in backticks, or remove the line where the signature says it all"
      end
    end
  end
  return out
end

return tree_readers
