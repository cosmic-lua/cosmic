--- Tree checks over who reads what:
---
--- - every reader of the compiler's identity is listed
--- - every reader of a meta row excluded from a key is listed in internal/build/meta_keys.tl
--- - the build directory is spelled only by its own module
--- - every shared cache is listed by `cosmic cache`
--- - every familiar command finds what stands in for it
--- - `package` is read only by allowed files
--- - text is loaded only where allowed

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

--- Returns true if `line` does any of the following:
---
--- - reads one of the `meta` rows in `entry.keys` by its quoted name via [`Store.meta`] (or `meta_of`, a helper in
---   the module that forwards it)
--- - reads a row by a name this check cannot see: calls [`Store.meta`] with anything other than a string, or with a
---   string followed by more (`"image_" .. rest`)
--- - takes [`Store.meta`] as a value in code (after `=`, `,`, or `(`), where an alias or callback could read any row
---
--- Returns false for a function declaration.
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

--- Returns true if `line` is code (not a whole-line comment) and quotes `key`.
local function quotes(line: string, key: string): boolean
  if line:find("^%s*%-%-") ~= nil then return false end
  return line:find('"' .. key .. '"', 1, true) ~= nil or line:find("'" .. key .. "'", 1, true) ~= nil
end

--- Returns each module in `db` that reads a row of `group` in [`internal.build.key_parts`]' [`meta_readers`]
--- (`compiler`, `image_hash`) but is not listed in `named` (defaulting to the group's `readers` and `carriers`),
--- followed by each module in `named` that does not read a row.
---
--- A module reads a row either through [`Store.meta`] or in SQL over a handle returned by [`Store.databases`]
--- (detected when the module refers to [`Store.databases`] in the checker's `uses` rows and quotes the row's name).
--- [`Store.meta`] raises for a row that a test's store withholds, but a SQL query finds no row, so only this check
--- catches a SQL read.
---
-- TODO: see a module that is only handed such a handle, and one that runs a
-- statement or binds a key another module spells, once the checker's report
-- says which calls a value of [`Store.databases`] reaches.
--- A worker receives such a row only if its closure includes a reader listed in the map
--- ([`internal.build.key_parts`]'s `reads_meta`). The running tool supplies the compiler's identity, which only
--- that test's key holds, and a closure store carries `image_hash` for that test alone. A reader missing from the map
--- would either leave a verdict standing that depended on a value no key held, or receive no row.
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
        "`meta_readers." .. group .. "`, but does not read the meta row " .. what .. " -- remove it"
    end
  end
  table.sort(missing)
  table.sort(stale)
  for _, line in ipairs(stale) do
    missing[#missing + 1] = line
  end
  return missing
end

--- Returns each module in `db` (excluding tests, fixtures, and [`internal.build.meta_keys`]) that quotes a meta key
--- excluded by `rows` (defaulting to [`internal.build.meta_keys`]' own list) without being listed in that row's
--- `readers`, followed by each module in `readers` that does not quote the key. A reader missing from the registry
--- could make a verdict depend on a row no key holds, so it must be justified in the registry first.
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
          " in internal/build/meta_keys.tl, but does not quote it; remove it"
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

--- Files in the tree that may spell a path under the build directory themselves instead of asking
--- [`internal.build.paths`], and the reason for each.
local spelled: {string: string} = {
  ["internal/build/key_parts.tl"] = "names the build directory in a verdict key by the name a " ..
    "declaration gives it, `o` below the tree's marker, wherever the host keeps it",
  ["internal/ci/orchestration.tl"] = "checks that a source archive it made holds no o/, a checkout's " ..
    "build directory by its name in the tree, which internal/ci/ cannot ask internal.build.paths for: it runs " ..
    "on the pinned release from a copy of internal/ci/ alone",
  ["eval/check/grade.tl"] = "names the o/ of an arena whose cosmic is from before internal.build.paths and " ..
    "cannot say where its build directory is",
}

--- Returns true if `line` is code (not a comment) that joins a path to `/o`, spelling a build directory by hand.
local function spells_build_directory(line: string): boolean
  if line:find("^%s*%-%-") ~= nil then return false end
  return line:find("%.%.%s*([\"'])/o%1") ~= nil or line:find("%.%.%s*[\"']/o/") ~= nil
end

--- Returns findings for every non-test module line in `db` that spells a path under the build directory by hand (such
--- as `root .. "/o"`) if `excused` (defaults to [`spelled`]) does not list its file, formatted as
--- `<file>:<line>: ...`. Also reports any file in `excused` that does not spell such a path. Only
--- [`internal.build.paths`] defines where a build directory is, so boot, the verbs and the rebuild lock cannot name
--- different directories.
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
      stale[#stale + 1] = file .. ": excused in internal/build/tree_checks/readers.tl's `spelled`, but does " ..
        "not spell the build directory; remove it"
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

--- Checks each pair of command or call and stand-in function in `cases` (defaults to the tree's own) against `db`,
--- looked up the way a project sees the standard library. Returns a finding for each case where
--- `cosmic docs <command>` does not show the stand-in function first, after any raw [`cosmic.sys`] binding of that
--- name. Newcomers type the command or call they used elsewhere, so this catches a doc comment that omits its command
--- before someone writes the function again.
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

--- Returns true if `text` contains `word` with no letter, digit or `_` on either side, or immediately after `\z`
--- (which a string value strips). Used to skip lexing a source that cannot hold `word` as a token.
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

--- Files other than tests that may read `package` (loaded modules, searchers, `preload`, `searchpath`, `loadlib` and
--- search paths). A module that reads `package` can load a module by a computed name, which the build does not track
--- as an edge. Other modules must load modules only with `require`, which the build follows.
local packagers: {string: string} = {
  ["internal/build/link_resolve.tl"] = "refuses a step into `package.loaded` or `package.preload` when it resolves a name",
  ["lang/removed_fix.tl"] = "reads the catalog from `package.loaded`",
  ["cmd/cosmic/sandbox.tl"] = "asks whether the core preloads a module",
  ["internal/build/test_child.tl"] = "lists the modules a test's child has loaded, for the test that asks what a child loaded",
  ["internal/build/test_worker.tl"] = "holds `require` to a test's closure through the searchers and `package.loaded`",
  ["cosmic/store.tl"] = "reads the store's searcher",
  ["internal/build/standalone.tl"] = "gives `require` the modules of a project that a file run checked itself",
}

--- Returns each read of `package` in `text` (the source of `file`), formatted as
--- `<file>:<line>: reads \`package\`...`, unless `file` is in `files` (defaults to [`packagers`]). Matches any
--- identifier `package` that is not a field (`t.package`, `s:package()`, `{ package = 1 }`, or a declared
--- `package: T` field), so aliases (`local p = package`), indexing (`package["searchers"]`) and field accesses are
--- all found.
function tree_readers.package_readers(file: string, text: string, files?: {string: string}): {string}
  local permitted = files or packagers
  local out: mut {string} = {}
  -- Tests are exempt: the worker holds a test to its closure, so reading `package` cannot load anything the build
  -- does not follow, and programs do not carry tests.
  if permitted[file] == nil and file:match("_test%.tl$") == nil and
      holds_word(text, "package") then
    local tokens = Lexer.lex(text, file).tokens
    for i, word in ipairs(tokens.text) do
      if word == "package" and tokens.kind[i] == "identifier" then
        local before, after = tokens.text[i - 1], tokens.text[i + 1]
        local is_field = before == "." or before == ":" or after == ":" or
          ((before == "{" or before == ",") and after == "=")
        if not is_field then
          out[#out + 1] = file .. ":" .. tostring(tokens.y[i]) .. ": reads `package`, which only files in " ..
            "internal/build/tree_checks/readers.tl's `packagers` may: a module loads what it needs by `require` of a " ..
            "literal name, which the build follows, and not through the searchers or the table of loaded modules"
        end
      end
    end
  end
  return out
end

--- Files other than tests that may turn Lua text into a chunk using `load` or its related functions. An unchecked
--- chunk can reach whatever it is handed without the checks the library relies on. Each entry here loads either a
--- constant or text written by the build, and its reason states which. A file that loads other text lets unchecked
--- Lua reach `cosmic.*` and must not be added without the owner's approval.
local loaders: {string: string} = {
  ["internal/build/child_policy_database_fixture.tl"] = "the main of a fixture program, a constant chunk of the test support",
  ["internal/build/database_start_fixture.tl"] = "the modules of a fixture database, compiled by the build and loaded to test a start",
  ["cosmic/fuzz.tl"] = "the constant chunk `return __cosmic_tc`, the hook a checked run defines",
  ["internal/build/load_module.tl"] = "the named loader: the constant chunk `return require((...))`",
  ["internal/build/lua_tail.tl"] = "the Lua the compiler wrote, loaded in an environment of its own to dump its bytecode or to probe its locals",
  ["cmd/cosmic/sandbox.tl"] = "the script the checker compiled ([`internal.build.standalone`]'s `code`), as the main of a sealed program",
  ["internal/build/repl.tl"] = "the constant chunks that give an entry of `cosmic repl` its globals, run it and read a table it gave",
  ["internal/cosmic/own_require.tl"] = "the constant chunk that is the `require` of a text the checker compiled",
  ["internal/build/template_fixture.tl"] = "the Lua of a template a test compiled, loaded to render the test's page",
  ["internal/build/test_worker.tl"] = "the constant chunk that reads a value's metatable in the form the compiler writes",
  ["cosmic/errors_example.tl"] = "shows what a chunk built by `load` does with a method that is missing",
  ["cosmic/removed_example.tl"] = "shows what a chunk built by `load` is told of a removed name",
  ["lang/check_programs.tl"] = "the Lua the checker wrote of the programs it is tested on",
}

--- Returns each use of `load`, `loadfile`, `dofile` or `loadstring` in `text` (the source of `file`), formatted as
--- `<file>:<line>: ...`, unless `file` is a test or is listed in `files` (defaults to [`loaders`]). Matches any
--- identifier that is not a field (`t.load`, `s:load()`, or a declared `load: T` field) and not a function being
--- defined, so calls, aliases and arguments are all found.
function tree_readers.text_loaders(file: string, text: string, files?: {string: string}): {string}
  local permitted = files or loaders
  local named: {string: boolean} = { load = true, loadfile = true, dofile = true, loadstring = true }
  local out: mut {string} = {}
  if permitted[file] == nil and file:match("_test%.tl$") == nil and
      file:match("%.tl$") ~= nil and (holds_word(text, "load") or holds_word(text, "loadfile") or
          holds_word(text, "dofile") or holds_word(text, "loadstring")) then
    local tokens = Lexer.lex(text, file).tokens
    local told = "which only files in internal/build/tree_checks/readers.tl's `loaders` may: a function built from text is a " ..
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

--- The only non-test file that may send descriptors, and the reason.
local senders: {string: string} = {
  ["internal/cosmic/handoff.tl"] = "holds each socket it sends until the receiver has it, as macOS needs",
}

--- Returns each use of `sendfds` as a field in `text` (the source of `file`), formatted as `<file>:<line>: ...`,
--- unless `file` is a test or is listed in `files` (defaults to [`senders`]). Matches both calls and references to
--- `sendfds` as a value, regardless of the variable name holding the module.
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
        out[#out + 1] = file .. ":" .. tostring(tokens.y[i]) .. ": uses `sendfds`, which only files in " ..
          "internal/build/tree_checks/readers.tl's `senders` may: macOS shuts a socket sent and closed before the " ..
          "receiver took it; send one with `internal.cosmic.handoff`'s `pass`, which holds it"
      end
    end
  end
  return out
end

--- Files that may request a shared cache using a non-literal name, mapped to their own helper functions that forward
--- a cache name as their second argument. `location` is also called from other files.
local cache_passers: {string: {string}} = {
  ["internal/build/shared_sqlite.tl"] = { "location" },
  ["internal/build/zig.tl"] = { "located", "named" },
  ["internal/build/zig_caches.tl"] = { "located" },
  -- Requests each name in its own lists.
  ["internal/build/cache_places.tl"] = {},
}

--- Checks `text` (the source of `file`) for invalid shared cache names in [`Fs.cache_dir`] calls and returns findings
--- as `<file>:<line>: ...`. Reports any cache name not in `known` (defaults to [`cache_places.known`]), any
--- non-literal name if `file` is not in `passers` (defaults to [`cache_passers`]), and any use of `cache_dir` as a
--- value. This check catches unlisted new caches, not every workaround such as an aliased passer, a file listed in
--- `passers` or a path joined by hand. Tests and examples are exempt.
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
  --- Checks the cache name starting at token `at` for the call at token `call`.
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
        -- Another function with the same name takes no argument and is not a field; `cache_dir = Fs.cache_dir` keeps
        -- the name.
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

--- Returns each `@param` or `@return` comment line in `text` (the Teal source of `file`), formatted as
--- `<file>:<line>: ...`. The signature already gives the names and types, and nothing keeps these tags in sync with
--- it. Lines inside strings are ignored, and the core's C headers keep their tags because their declarations are
--- generated from them.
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
