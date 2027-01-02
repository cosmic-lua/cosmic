--- `cosmic --standalone <file.tl> [args...]`: runs one file against this binary's own embedded standard library and
--- nothing else.
---
--- `cosmic <file.tl>` runs a file in the same way, and gives it the modules of its project that it requires too
--- ([`standalone.reached`], [`standalone.compiled`]). Only a program's main, a test, and a file that reaches a template, a
--- declaration or a module with a name of the tool's build the tree first, which stages the tree into its build directory and compiles every module in it.
--- A standalone run fits a script whose job is to repair the tree: [`bin/zig`] rebuilds a stale core, so it cannot
--- require a fresh core to run. A standalone run reads only the one file, checks and compiles it in memory with the
--- embedded compiler, and calls it. Nothing is staged, no build directory is written, the tree around the file is never
--- read, and the binary's age against that tree does not matter.
---
--- Checking a file types every standard module it requires, which costs far more than running it, so clean compiles
--- are cached. Compiled Lua is stored under `$XDG_CACHE_HOME/cosmic/standalone` (defaults to
--- `$HOME/.cache/cosmic/standalone`). Each cache file is named by the sha256 of this binary's own boot hash, the kind
--- of source (a file or a `cosmic -e` chunk), and its bytes, so a different binary or a single changed byte compiles
--- afresh. That cache is the only thing a run writes; if it cannot be written, caching is skipped.
---
--- Cached Lua runs without another check, so the cache lives only where [`Fs.cache_dir`] guarantees no other user can
--- write: a directory owned by this user, created with mode 0700, never a shared fallback such as `/tmp`. Each cache
--- file is written with mode 0600. If no such directory exists (for example, neither variable is set) or the binary
--- records no boot hash (a test's closure store), every run compiles afresh. A cached compile is removed thirty days
--- after its use was last dated, as [`internal.build.cache_lifetime`] removes a build directory. A run that reads a
--- cache file updates its modification time when that time is over a day old, so a file read in the last 29 days
--- stays. A run that compiles afresh sweeps the directory at most once a day.
---
--- `COSMIC_COMPILED` can name a file with programs that `cosmic compile --pack` compiled before ([`internal.build.compiled_pack`]). A run looks
--- there first, by the same keys, and runs that Lua without another check too. Nothing is written there.
---
--- The file may require only `cosmic.*` modules (the binary's own, typed from its own sources). The checker refuses
--- any other `require`. The checker is as strict as a tree build, except for unused names. A run lets an unused name
--- pass. `cosmic check --standalone <file.tl>` ([`standalone.refusal`]) refuses it and never calls the file: a gate
--- on one script that reads neither the tree around it nor its siblings.
---
--- What the file returns is its entry point, called as `cosmic
--- <file.tl>` calls one (see `argv`): a function, or a record whose
--- `main` field is a function. That shape lets a test `require` the same file for its parts. Its return value is the
--- exit status, judged like a file run's (internal/build/exit_status.tl): nil is 0, and anything other than a whole
--- number from 0 to 255 (or text naming one) reports an error with the file's name and exits 2.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Store = require("cosmic.store")
local OwnRequire = require("internal.cosmic.own_require")
local Compiled = require("internal.cosmic.compiled")
local CompiledPack = require("internal.build.compiled_pack")
local CodeText = require("internal.build.code_text")
local type Driver = require("lang.driver")
local type Checker = require("lang.alone")
local Globals = require("internal.cosmic.globals")
local LibraryNames = require("internal.cosmic.library_names")
local exit_status = require("internal.build.exit_status")
local type importer = require("internal.build.importer")
local log = require("internal.build.logger").log
local source_run = require("internal.cosmic.source_run")
local sys = require("cosmic.sys")

local record standalone
  --- A loaded chunk, or the entry point a chunk returns.
  type Main = OwnRequire.Main
  --- The result of [`standalone.refusal`] for a file.
  record Refusal
    --- Why the checker refuses the file, or "" if the file is clean.
    why: string
    --- The number of errors `why` reports, and how many of them `cosmic fix` rewrites ([`lang.rewrite`]).
    errors: integer
    mended: integer
    --- The number of syntax errors, or 0 if the file parses. `mended` does not count syntax errors.
    syntax: integer
  end
  --- A file and the modules of its project that it requires, directly or through another ([`standalone.reached`]).
  record Reached
    file: string
    --- The module the file is.
    name: string
    text: string
    --- The modules by name, among them those that the project does not have (`absent`). Excludes `cosmic.*`.
    modules: {string: source_run.Chunk.Module}
    --- The directory of the project.
    root: string
    --- The names of `modules` that the file and each module require themselves, by module.
    requires: {string: {string}}
    --- The digest of the text of the file and of each module that is not absent, by module.
    digests: {string: string}
  end
  --- A checked file and its modules, as Lua ([`standalone.compiled`]).
  record Compiles
    reached: Reached
    --- The Lua of the file and of each module that is not absent, by module.
    code: {string: string}
    --- Whether this call checked any of them, and has kept all that it checked.
    kept_anew: boolean
    --- The key in the compile cache of each module in `code`, or none if this binary records no boot hash.
    keys: {string: string}
  end
end

--- Where compiled Lua is kept: its key, and its path in the compile cache if there is one.
local record Place
  key: string
  path: string?
end

--- What this call takes compiled Lua from, beside the compile cache: the pack that `COSMIC_COMPILED` names, or why it cannot be
--- used, or "" if it names none.
local record Packed
  pack: CompiledPack.Pack?
  mut trouble: string
end

--- Returns where a clean compile of `source` by this binary is kept, or nil if the binary records no boot hash. The path is nil
--- if [`Fs.cache_dir`] returns no cache directory. `kind` says how `source` was checked, and with what. A database with
--- no boot hash (such as a test's closure store) does not tie its sources to a build, so a cache key without a boot
--- hash would outlive edits to the modules `source` was checked against.
local function place_of(source: string, kind: string, variables?: {string:string}): Place?
  local boot = Store.meta("boot_hash") or ""
  if boot == "" then
    return nil
  end
  -- The kind stands ahead of a separator, so no source spells another kind's key.
  local key = Hash.hex_sha256(boot .. "\0grammar-new\0" .. kind .. "\0" .. source)
  local dir, _ = Fs.cache_dir("standalone", { environment = variables })
  return { key = key, path = if dir ~= nil then dir .. "/" .. key .. ".lua" else nil end }
end

--- Opens the pack of compiled programs that `variables`, or this process's environment, names.
local function packed_in(variables?: {string:string}): Packed
  local pack, trouble = CompiledPack.open(Store.meta("boot_hash") or "", variables)
  return { pack = pack, trouble = trouble }
end

--- Closes the pack. If this call `compiled` and the pack that the environment names cannot be used, says why.
local function done_with(packed: Packed, compiled: boolean)
  local pack = packed.pack
  if pack ~= nil then local _, _ = pack.file:close() end
  if compiled and packed.trouble ~= "" then
    log:complain("warning: COSMIC_COMPILED: " .. packed.trouble)
  end
end

--- One day in seconds: how old a cached compile's mtime gets before a run that reads it updates the mtime.
local day_s <const> = 24 * 3600

--- The file whose modification time records the last sweep of the directory.
local swept_name <const> = ".swept"

--- Returns the current time in whole seconds using sys alone, so a cache hit loads no extra modules.
local function seconds_now(): integer
  local ns, _ = sys.clock_gettime(sys.CLOCK_REALTIME)
  return (ns or 0) // 1000000000
end

--- Updates the modification time of the cached compile at `path` to now if it is over a day old: one stat on most
--- runs, and a write once a day.
local function used(path: string)
  local st, _ = sys.lstat(path)
  local now = seconds_now()
  if st ~= nil and st.kind == "file" and now - st.mtime > day_s then
    local _, _ = Fs.set_mtime(path, now)
  end
end

--- Removes cached compiles and temporary files from `dir` that are over thirty days old, unless a sweep ran within
--- the last day. A cached compile is a regular file named with a lower-case hex SHA-256 and `.lua`, or `.requires` ([`standalone.reached`]); a temporary file
--- is an interrupted write's `.writing.` file ([`Fs.write`]) for one. Files that cannot be removed stay for the next
--- sweep. If a run writes or updates an entry between the sweep's check and its removal, the entry is lost and the
--- next run compiles it again: the key names the bytes, so nothing else is lost.
local function sweep(dir: string)
  local retire = require("internal.build.retire")
  local now = seconds_now()
  local swept = dir .. "/" .. swept_name
  if not retire.begin(swept, now) then return end
  local names, _ = Fs.list(dir)
  for _, name in ipairs(names or {}) do
    local key = name:match("^([0-9a-f]+)%.lua$") or name:match("^([0-9a-f]+)%.requires$") or name:match("^([0-9a-f]+)%.%l+%.writing%.")
    if key ~= nil and #key == 64 then
      local st, _ = sys.lstat(dir .. "/" .. name)
      if st ~= nil and st.kind == "file" and now - st.mtime > retire.KEPT_S then
        local _, _ = Fs.remove(dir .. "/" .. name)
      end
    end
  end
end

--- State held by [`checked`]: the keys checked once, and one retained checker for the last key checked again.
local record Held
  mut seen: mut {string: boolean}
  mut count: integer
  mut key: string?
  mut kept: Checker.Kept?
end
local held: Held = { seen = {}, count = 0, key = nil, kept = nil }
--- The maximum number of keys [`held`] remembers as seen. Past this limit the table is cleared, so a process that
--- checks many names keeps a small table. Only one checker is ever kept.
local HELD_MOST <const> = 64

--- Checks `source` (named `file`) alone ([`Alone.checked`]) as [`standalone.code`] requests. If `own` is true, the
--- tool's own modules are available. If `strict` is true, unused names are refused. If `own` is true and `strict` is
--- false (a `-e` chunk), `c and x or y` (and_ternary) and mixed operators (mixed_operators) are also allowed. Returns
--- nil and an error message if the standalone options cannot be obtained.
local function checked(file: string, source: string, own: boolean, strict: boolean): Checker.Made?, string
  local Alone = require("lang.alone")
  local key = file .. "\0" .. tostring(own) .. tostring(strict)
  local kept = held.kept
  if kept ~= nil and held.key == key then
    -- Cleared during the check so a check that raises leaves no half-built state for the next call.
    held.kept, held.key = nil, nil
    local made = kept:check(source)
    held.kept, held.key = kept, key
    return made, ""
  end
  local options, trouble = Alone.options()
  if options == nil then
    return nil, file .. ": " .. trouble
  end
  if own then
    options = { globals = options.globals, types = options.types,
      standard = Alone.carried_own(), project = options.project }
  end
  -- A run is not a review: unused names are allowed, as in an agent's snippet. `cosmic check`, `cosmic fix` and a
  -- tree's tests still refuse them.
  options.lax = not strict
  -- A `-e` chunk is a throwaway that no tree keeps, so `c and x or y` and mixed operators are also allowed.
  options.throwaway = own and not strict
  -- Apply the tree build's extra contracts during `cosmic check` as well, so a file that passes alone passes in its
  -- tree.
  options.contracts = strict
  -- A file's entry point must have a declaration, as `cosmic fix` requires in a tree; a chunk's exit code does not.
  local entry = not own
  if held.seen[key] == nil then
    if held.count >= HELD_MOST then
      held.seen, held.count = {}, 0
    end
    held.seen[key] = true
    held.count = held.count + 1
    return Alone.checked(file, source, options, nil, entry, entry), ""
  end
  -- Drop the previous checker first so two are never held at once.
  held.kept, held.key = nil, nil
  local made = Alone.keeping(file, options, nil, entry, entry)
  local answer = made:check(source)
  held.kept, held.key = made, key
  return answer, ""
end

--- Returns the Lua that is kept at `place`, in `packed` or in the compile cache, or nil if there is none. Dates the use of what
--- the cache has.
local function kept_at(place: Place?, packed: Packed): string?
  if place == nil then return nil end
  local pack = packed.pack
  if pack ~= nil then
    local lua, trouble = CompiledPack.take(pack, place.key)
    if lua ~= nil then return lua end
    if trouble ~= "" then packed.trouble = trouble end
  end
  local path = place.path
  if path == nil then return nil end
  -- A cache that cannot be read is a miss.
  local read, _ = Fs.read(path)
  if read ~= nil then used(path) end
  return read
end

--- Records in `outcome` what `made`, a refusal, says of the file.
local function tell_outcome(made: Checker.Made, outcome: importer.Outcome)
  outcome.refused = true
  local errors, syntax = 0, 0
  for _, line in ipairs(made.told) do
    local problem = line.problem
    if problem ~= nil then
      errors = errors + 1
      if problem.stage == "syntax" then syntax = syntax + 1 end
      if problem.code == "require_unknown" then outcome.unfound = true end
    end
  end
  outcome.errors, outcome.syntax, outcome.mended = errors, syntax, #(made.edits or {}) + (made.later or 0)
end

--- Checks and compiles `source` (the file `file`) from Teal to Lua. Uses the cache if this binary compiled these
--- exact bytes cleanly before, and caches the result otherwise. Finds the cache through `variables` if given (as
--- [`Fs.cache_dir`] does), or this process's environment otherwise. Returns nil and all checker errors if the file is
--- not clean. The third result is true if this call checked `source` and has kept the Lua.
---
--- The first check of a file name in a process builds and drops its own program, so a run that checks one file holds
--- no checker while the file runs. A later check of that name with the same `own` and `strict` flags keeps a checker
--- alive ([`Alone.keeping`]), avoiding re-lowering the standard library. Only one checker is kept at a time: the one
--- for the last file name checked more than once.
---
--- The new checker ([`internal.build.pipeline`]) imposes no ceiling on the file and takes `cosmic.*` from this
--- binary. If `own` is true (as `cosmic -e` requests), the file may also require the tool's own modules, typed from
--- their sources ([`lang.standard_text`]'s `own`). The binary's database holds those sources alongside the standard
--- library, so the compiled Lua is cached under its own key kind ([`place_of`]). A run allows unused names and
--- unexpected failure returns ([`lang.syntax_contracts`]); `strict` (as `cosmic check` requests) refuses both, as a
--- tree build does.
function standalone.code(file: string, source: string, variables?: {string:string}, own?: boolean,
                         outcome?: importer.Outcome, strict?: boolean): (nil, string) | (string, string, boolean)
  -- A chunk that takes the tool's own modules is checked against more than a file is, so its Lua is kept apart. A strict
  -- check is kept apart from a run, which lets an unused name pass.
  local kind = (if own == true then "own" else "file" end) .. (if strict == true then "-strict" else "" end)
  local place = place_of(source, kind, variables)
  local cached = if place ~= nil then place.path else nil end
  local packed = packed_in(variables)
  local code = kept_at(place, packed)
  done_with(packed, code == nil)
  local anew = false
  if code == nil then
    -- Only a cache miss loads the checker and the embedded declarations for the standard library (and the tool's
    -- modules when `own` is true). A cached run loads none of the checker's hundred modules
    -- (cmd/cosmic/standalone_cache_tool_test.tl enforces this).
    local made, trouble = checked(file, source, own == true, strict == true)
    if made == nil then
      return nil, trouble
    end
    if made.code == nil then
      if outcome ~= nil then tell_outcome(made, outcome) end
      return nil, table.concat(made.lines, "\n")
    end
    code = made.code
    if cached ~= nil then
      anew = Fs.write(cached, code, 0x180) == true
      sweep((assert(cached:match("^(.*)/[^/]+$"))))
    end
  end
  return code, "", anew
end

--- Returns whether the module name `name` is one of the tool's own, or of the language's libraries (`string`), which
--- `require` gives in place of a project's.
local function taken(name: string): boolean
  return package.loaded[name] ~= nil or Store.holds(name) == true
end

--- Returns the path of the kept list of what the texts of the program `file` in the project at `root` require, or nil if
--- there is no cache.
local function requires_path(file: string, root: string): string?
  local whole, _ = Fs.absolute(root)
  local place = place_of((whole or root) .. "\0" .. file, "requires")
  local path = if place ~= nil then place.path else nil end
  return if path ~= nil then path:gsub("%.lua$", ".requires") else nil end
end

--- Returns what texts require, by the digest of the text, as the file at `path` keeps it: a line for each text, its digest and then the names.
local function kept_requires(path: string): mut {string: {string}}
  local out: mut {string: {string}} = {}
  local text, _ = Fs.read(path)
  if text ~= nil then used(path) end
  for digest, rest in (text or ""):gmatch("(%x+)([^\n]*)\n") do
    local names: mut {string} = {}
    for name in rest:gmatch("%S+") do
      names[#names + 1] = name
    end
    out[digest] = names
  end
  return out
end

--- Keeps `all`, which has the form of [`kept_requires`], at `path`. Leaves out a text that requires a name with a space, or an empty one.
local function keep_requires(path: string, all: {string: {string}})
  local lines: mut {string} = {}
  for digest, names in pairs(all) do
    local fits = true
    for _, name in ipairs(names) do
      fits = fits and name:find("^%S+$") ~= nil
    end
    if fits then lines[#lines + 1] = digest .. " " .. table.concat(names, " ") .. "\n" end
  end
  table.sort(lines)
  local _, _ = Fs.write(path, table.concat(lines), 0x180)
end

--- Returns `file` (module `name`, with text `source`) and what it reaches in the project at the directory `root`, "."
--- for the working directory. Reads the names from the tokens of each file, so it loads no checker, and keeps them in the
--- compile cache, as to lex a large program takes longer than to load it. A file that does
--- not lex reaches nothing, and the checker refuses it.
---
--- Returns nil if the file runs only in a build of its tree: a program's main (`cmd/<name>/main.tl`, which serves
--- `static/` and documents its program from the build), a test, and a file that reaches a module that the build makes
--- from another source than Teal (a template) or types from a declaration, or that has a name
--- that is [`taken`].
function standalone.reached(file: string, name: string, source: string, root: string): standalone.Reached?
  if name:match("_test$") ~= nil or ("." .. name):match("%.cmd%.[^.]+%.main$") ~= nil then
    return nil
  end
  local Nearby = require("lang.chunk_requires")
  if taken(name) then return nil end
  local modules: mut {string: source_run.Chunk.Module} = {}
  local requires: mut {string: {string}} = {}
  local digests: mut {string: string} = {}
  local pending: mut {{string}} = { { name, file, source } }
  local path = requires_path(file, root)
  local kept: {string: {string}} = if path ~= nil then kept_requires(path) else {} end
  local all: mut {string: {string}} = {}
  local anew = false
  while #pending > 0 do
    local one = assert(table.remove(pending))
    local own: mut {string} = {}
    local digest = Hash.hex_sha256(one[3]!)
    digests[one[1]!] = digest
    local named = kept[digest]
    if named == nil then
      named = CodeText.requires(one[3]!, one[2]!)
      anew = anew or named ~= nil
    end
    if named ~= nil then all[digest] = named end
    for _, required in ipairs(named or {}) do
      if required == "cosmic" or required:sub(1, 7) == "cosmic." then continue end
      own[#own + 1] = required
      if modules[required] ~= nil then continue end
      local near = Nearby.file({ root }, required)
      if near ~= nil then
        if taken(required) then return nil end
        modules[required] = { file = near.file, text = near.text, declared = false }
        pending[#pending + 1] = { required, near.file, near.text }
      else
        local stem = root .. "/" .. required:gsub("%.", "/")
        for _, ending in ipairs({ ".tmpl", "/init.tmpl", ".d.tl", "/init.d.tl" }) do
          local there, _ = Fs.status(stem .. ending)
          if there ~= nil and there.exists then return nil end
        end
        modules[required] = { file = required, text = "", declared = false, absent = true }
      end
    end
    if requires[one[1]!] == nil then requires[one[1]!] = own end
  end
  if anew and path ~= nil then keep_requires(path, all) end
  return { file = file, name = name, text = source, root = root, modules = modules, requires = requires, digests = digests }
end

--- Returns the part of a cache key that stands for the modules `name` reaches: each one's name and the digest of its
--- text, or `-` for one that is absent. A module is checked against their types, so its Lua is kept for them.
local function reached_key(reached: standalone.Reached, name: string, digests: {string: string}): string
  local seen: mut {string: boolean} = {}
  local names: mut {string} = {}
  local pending: mut {string} = { name }
  while #pending > 0 do
    for _, required in ipairs(reached.requires[assert(table.remove(pending))] or {}) do
      if seen[required] ~= true then
        seen[required] = true
        names[#names + 1] = required
        pending[#pending + 1] = required
      end
    end
  end
  table.sort(names)
  local parts: mut {string} = {}
  for _, required in ipairs(names) do
    parts[#parts + 1] = required .. " " .. (digests[required] or "-")
  end
  return table.concat(parts, "\n")
end

--- Returns the modules in the project at `root` whose name ends in `name`, as a refusal of `require(name)` names them.
local function meant_in(root: string, name: string): {string}
  local found: mut {string} = {}
  local tail = "/" .. name:gsub("%.", "/") .. ".tl"
  local skip_input = require("internal.build.identity").skip_input
  local paths, _ = Fs.walk(root, { skip = function(entry: string, last: string, _kind: string): boolean
    return skip_input(entry, last)
  end })
  for _, path in ipairs(paths or {}) do
    if path:sub(-#tail) == tail then
      found[#found + 1] = "`" .. path:gsub("%.tl$", ""):gsub("/", ".") .. "` (" .. path .. ")"
    end
  end
  table.sort(found)
  return found
end

--- Checks and compiles `reached.file` and the modules it reaches, in one build, with the leniency of a run
--- ([`standalone.code`]). Each module is cached by its text and those of the modules it reaches, and one that the cache
--- holds is read only for its types. Returns nil and all checker errors if one is not clean. `outcome` works as in
--- [`standalone.code`].
function standalone.compiled(reached: standalone.Reached, outcome?: importer.Outcome): standalone.Compiles?, string
  local file, name, modules = reached.file, reached.name, reached.modules
  if next(modules) == nil then
    local code, trouble, anew = standalone.code(file, reached.text, nil, nil, outcome)
    if code == nil then return nil, trouble end
    local place = place_of(reached.text, "file")
    return { reached = reached, code = { [name] = code }, kept_anew = anew == true,
      keys = if place ~= nil then { [name] = place.key } else {} end }, ""
  end
  local digests = reached.digests
  local paths: mut {string: string} = {}
  local keys: mut {string: string} = {}
  local packed = packed_in()
  local code: mut {string: string} = {}
  local near: mut {string: Checker.Nearby} = {}
  local function look(each: string, text: string, kind: string): string?
    local place = place_of(text, kind .. "\n" .. reached_key(reached, each, digests))
    if place ~= nil then
      keys[each] = place.key
      local path = place.path
      if path ~= nil then paths[each] = path end
    end
    return kept_at(place, packed)
  end
  local own = look(name, reached.text, "file")
  local whole = own ~= nil
  -- The file may be required by a module it reaches, a circle that the check refuses. Its own Lua is `own`.
  for each, module in pairs(modules) do
    if module.absent == true then continue end
    local kept = if each == name then nil else look(each, module.text, "module") end
    near[each] = { file = module.file, text = module.text, written = kept ~= nil }
    if kept ~= nil then code[each] = kept else whole = false end
  end
  done_with(packed, not whole)
  if own ~= nil and whole then
    code[name] = own
    return { reached = reached, code = code, kept_anew = false, keys = keys }, ""
  end
  local Alone = require("lang.alone")
  local options, trouble = Alone.options()
  if options == nil then
    return nil, file .. ": " .. trouble
  end
  local carried = Alone.carried()
  options.lax = true
  options.nearby = near
  options.meant = function(module: string, _file: string): {string}
    return meant_in(reached.root, module)
  end
  options.standard = function(module: string): Driver.Source?
    local one = near[module]
    if one == nil then return carried(module) end
    return require("lang.driver").source(module, one.file, one.text, "tl")
  end
  local made = Alone.checked(file, reached.text, options, nil, true, true)
  local main = made.code
  if main == nil then
    if outcome ~= nil then tell_outcome(made, outcome) end
    return nil, table.concat(made.lines, "\n")
  end
  code[name] = main
  for each, lua in pairs(made.nearby or {}) do
    code[each] = lua
  end
  local swept: string? = nil
  local kept_anew = true
  for each, path in pairs(paths) do
    if near[each] ~= nil and near[each]!.written == true then continue end
    local lua = code[each]
    local written = if lua ~= nil then Fs.write(path, lua, 0x180) else nil end
    if written ~= true then kept_anew = false end
    swept = path:match("^(.*)/[^/]+$")
  end
  if swept ~= nil then sweep(swept) end
  return { reached = reached, code = code, kept_anew = kept_anew and swept ~= nil, keys = keys }, ""
end

--- Returns a pack ([`internal.build.compiled_pack`]) of the programs `all`, or nil if this binary records no boot hash.
function standalone.packed(all: {standalone.Compiles}): string?
  local boot = Store.meta("boot_hash") or ""
  if boot == "" then return nil end
  local lua: mut {string: string} = {}
  for _, compiles in ipairs(all) do
    for name, key in pairs(compiles.keys) do
      lua[key] = assert(compiles.code[name])
    end
  end
  return CompiledPack.text(boot, lua)
end

--- Gives `require` the modules of `compiles`, the file among them, as the modules of a build are given. Returns nil on success, or an error message if one does not load.
function standalone.provide(compiles: standalone.Compiles): string?
  local globals = Globals.table()
  for name, code in pairs(compiles.code) do
    local chunk, trouble = OwnRequire.load(name, code, globals)
    if chunk == nil then return trouble end
    -- `require` gives a module its name alone, and the file gets the run's words ([`LoadModule.run`]).
    package.preload[name] = if name == compiles.reached.name then chunk
      else function(...: any): (any...) return chunk(name, name) end end
  end
  local reached = compiles.reached
  source_run.chunk = { modules = reached.modules, require = globals["require"],
    main = { file = reached.file, text = reached.text, declared = false } }
  return nil
end

--- Returns the modules that `source` (the Teal file `file`) requires by literal name, in source order, parsed using
--- the same checker syntax tree as [`standalone.code`]. Returns nil and an error message if the file does not parse.
function standalone.requires(file: string, source: string): {string}?, string
  return require("lang.alone").requires(file, source)
end

--- Returns true if `cosmic check` can check `file` with no build of its tree, by its path and `source` alone. That
--- holds when `file`:
---
--- - is not a program's main (`cmd/<name>/main.tl`, which serves `static/` and documents its program from the build)
--- - is not a test (`_test.tl`, whose tests come from the tree compile)
--- - requires by literal name only `cosmic.*` modules ([`internal.build.code_text`]'s `requires`), which the binary
---   carries
---
--- Such a file compiles alone as it would in its tree. The caller decides whether the tree is cosmic's own (where `cosmic.*` modules come from its sources rather than the binary).
function standalone.runs_alone(file: string, source: string): boolean
  if file:match("_test%.tl$") ~= nil or ("/" .. file):match("/cmd/[^/]+/main%.tl$") ~= nil then
    return false
  end
  local required = CodeText.requires(source, file)
  if required == nil then
    return false
  end
  for _, name in ipairs(required) do
    if name:sub(1, 7) ~= "cosmic." then
      return false
    end
  end
  return true
end

--- Checks and compiles `source` (a `cosmic -e` chunk named `file`) to a loaded chunk. It checks `source` like a file
--- at the root of the working directory's tree, except that unused names and `c and x or y` are allowed. The chunk
--- may require that tree's modules ([`lang.chunk_requires`]) as well as `cosmic.*` and the tool's own modules; each
--- reached module is checked with the chunk and runs on its first `require`. Results are not cached because reached
--- modules may change. `outcome` works as in [`standalone.code`].
function standalone.compile_nearby(file: string, source: string, outcome?: importer.Outcome):
    standalone.Main?, string
  local Alone = require("lang.alone")
  local Nearby = require("lang.chunk_requires")
  local options, trouble = Alone.options()
  if options == nil then
    return nil, file .. ": " .. trouble
  end
  local found: mut {string: Alone.Nearby} = {}
  local carried = Alone.carried_own()
  local near = Nearby.provider({ "." }, found)
  local modules: mut {string: source_run.Chunk.Module} = {}
  options = { globals = options.globals, types = options.types, project = options.project, nearby = found,
    standard = function(module: string): Driver.Source?
      local own = carried(module)
      if own == nil then
        local beside = near(module)
        if beside == nil then
          modules[module] = { file = module, text = "", declared = false, absent = true }
        end
        return beside
      end
      if not LibraryNames.has(module) then
        modules[module] = { file = own.filename, text = own.text, declared = own.filename:match("%.d%.tl$") ~= nil }
      end
      return own
    end }
  options.lax = true
  options.throwaway = true
  local made = Alone.checked(file, source, options, nil, false, false)
  local code = made.code
  if code == nil then
    if outcome ~= nil then outcome.refused = true end
    return nil, table.concat(made.lines, "\n")
  end
  local nearby: mut {string: OwnRequire.Near} = {}
  for name, lua in pairs(made.nearby or {}) do
    local module = assert(found[name])
    nearby[name] = { file = module.file, code = lua }
    modules[name] = { file = module.file, text = module.text, declared = false }
  end
  local none: {string: boolean} = {}
  local own, unmade = OwnRequire.globals(none, nearby)
  if own == nil then return nil, unmade end
  -- What [`cosmic.load`] gives a file that the chunk loads.
  source_run.chunk = { modules = modules, require = own["require"] }
  return OwnRequire.load(file, code, own)
end

--- Checks and compiles `source` (the Teal file `file`) with [`standalone.code`] and loads the result as a chunk.
--- Loads it under `module` if given (as a tree build does), or `file` otherwise. `own` and `outcome` work as in
--- [`standalone.code`].
function standalone.compile(file: string, source: string, variables?: {string:string}, own?: boolean,
                            outcome?: importer.Outcome, module?: string, strict?: boolean): standalone.Main?, string
  local code, trouble = standalone.code(file, source, variables, own, outcome, strict)
  if code == nil then
    return nil, trouble
  end
  return OwnRequire.load(module or file, code, Globals.table())
end

--- Calls `fn` (the top level or main of a program the tool runs) with the remaining arguments and returns its result.
--- Calls `fn` through [`Compiled.call`] so an `error(e, 2)` inside `fn` does not blame any line of the tool.
function standalone.call(fn: standalone.Main, ...: any): any
  local value: any = Compiled.call(fn, ...)
  return value
end

--- Returns the entry point of `produced`: `produced` itself if it is a function, its `main` field if that field is a
--- function, or nil otherwise.
function standalone.entry(produced: any): standalone.Main?
  if produced is standalone.Main then -- checked: is_on_record
    return produced
  end
  if produced is {any: any} then
    local main: any = produced["main"]
    if main is standalone.Main then -- checked: is_on_record
      return main
    end
  end
  return nil
end

--- Returns the first non-`cosmic.*` module that `file` requires by literal name and that resolves to a file in the
--- enclosing project. A module resolves as `<name>.tl`, `<name>/init.tl` or `<name>.tmpl` (with dots as slashes)
--- beside `file` or in an ancestor directory up to the project root that `cosmic <file>` would build: the working
--- directory if `file` is under it, or `file`'s own directory otherwise (`root_of` in [`cmd/cosmic/dispatch.tl`]).
--- Returns nil if no such module exists or if the file does not parse.
local function project_module(file: string, source: string): string?
  local required, _ = standalone.requires(file, source)
  if required == nil then
    return nil
  end
  local absolute, _ = Fs.absolute(file)
  if absolute == nil then
    return nil
  end
  local here, _ = Fs.absolute(".")
  local top = if here ~= nil and Fs.within(absolute, here) then here else Fs.dirname(absolute) end
  for _, name in ipairs(required) do
    if name:sub(1, 7) ~= "cosmic." and name ~= "cosmic" then
      local stem = name:gsub("%.", "/")
      local directory = Fs.dirname(absolute)
      while true do
        for _, candidate in ipairs({ stem .. ".tl", stem .. "/init.tl", stem .. ".tmpl" }) do
          local there_status, _ = Fs.status(directory .. "/" .. candidate)
          local there = there_status ~= nil and there_status.exists
          if there == true then
            return name
          end
        end
        local parent = Fs.dirname(directory)
        if directory == top or parent == directory then
          break
        end
        directory = parent
      end
    end
  end
  return nil
end

--- Returns the hint shown when `file` is refused standalone and requires a module of its project
--- ([`project_module`]), or "". `by_environment` has the same meaning as in [`standalone.run`].
local function project_hint(file: string, source: string, by_environment?: boolean): string
  local needed = project_module(file, source)
  if needed == nil then return "" end
  if by_environment == true then
    return file .. " belongs to a project (it requires " .. needed .. ", a module of the project), and " ..
      "COSMIC_STANDALONE=1 (as under `cosmic sandbox`) runs a file alone, with only cosmic.* modules: run it as " ..
      "`COSMIC_STANDALONE=0 cosmic " .. file .. "`, which builds its project, in a build directory it must be able to write"
  end
  return file .. " belongs to a project (it requires " .. needed .. ", a module of the project), and --standalone " ..
    "finds only cosmic.* modules: drop --standalone, or check it with `cosmic check " .. file .. "`"
end

--- Returns true if `file` requires, by a literal name, a module that is not `cosmic.*`.
local function requires_other(file: string, source: string): boolean
  local required, _ = standalone.requires(file, source)
  for _, name in ipairs(required or {}) do
    if name:sub(1, 7) ~= "cosmic." and name ~= "cosmic" then return true end
  end
  return false
end

--- Returns why the checker refuses `source` (the file `file`) when checked alone. It checks as a standalone run does,
--- and also refuses what `strict` refuses ([`standalone.code`]), as a tree's build does. The file is not run.
function standalone.refusal(file: string, source: string): standalone.Refusal
  local outcome: importer.Outcome = { refused = false }
  local code, trouble = standalone.code(file, source, nil, nil, outcome, true)
  if code ~= nil then return { why = "", errors = 0, mended = 0, syntax = 0 } end
  local hint = if outcome.refused then project_hint(file, source) else "" end
  return { why = trouble .. (if hint ~= "" then "\n" .. hint else "" end), errors = outcome.errors or 0,
    mended = outcome.mended or 0, syntax = outcome.syntax or 0 }
end

--- Sets the global `arg` as `lua file a b` does: `arg[0]` is `file` and `arg[1]...` are the words of `argv` from slot 3.
function standalone.set_arg(argv: {string}, file: string): {integer: string}
  -- `arg[0]` is the script, so the table is keyed by position and not a sequence.
  local arguments: mut {integer: string} = {}
  for slot = 3, #argv do
    arguments[slot - 2] = assert(argv[slot])
  end
  arguments[0] = file
  -- The script's top level finds the arguments in `arg`, as `lua file a b` gives them.
  rawset(_G as mut {string:mut {integer:string}}, "arg", arguments) -- checked: cast_refused, unchecked_binding
  return arguments
end

--- Starts measuring the program if `COSMIC_MEASURE` names a file ([`cosmic.measure`]). A file that cannot be written
--- does not stop the program.
function standalone.measure()
  if sys.getenv("COSMIC_MEASURE") == nil then return end
  local begun, why = require("cosmic.measure").begin()
  if begun == nil then log:complain("COSMIC_MEASURE: " .. tostring(why)) end
end

--- Runs `argv[2]`, a file or a folder that holds a main.tl, standalone. `argv` is the whole command line with
--- `--standalone` at slot 1, so the file sees the arguments after its own path, and its path at `argv[0]`.
--- `by_environment` says that COSMIC_STANDALONE=1, and not the command line, made this run standalone. The message for
--- a file refused for a module that is not `cosmic.*` then names that variable. If the module belongs to the file's
--- project, the message says so and how to run the file. It leaves out the checker's own finding, that the project has
--- no such module, because that is wrong there. A file the checker refuses or that does not parse exits
--- [`exit_status.uncompiled`].
---
--- When given, `name` is the file's module name, as passed by a file run that runs it
--- alone. Its chunk is loaded as that module, as its tree loads it (a traceback and coverage name the module).
function standalone.run(argv: {string}, by_environment?: boolean, name?: string): integer
  local file = argv[2]
  if file == "--check" then
    log:complain("--standalone --check was removed: use `cosmic check --standalone <file.tl>`")
    return 2
  end
  if file == nil then
    log:complain("usage: cosmic --standalone <file.tl|folder> [args...]")
    return 2
  end
  if file == "" then
    log:complain("--standalone: an empty file name")
    return 2
  end
  file = require("internal.build.program_folder").file_of(file)
  local source, read_trouble = Fs.read(file)
  if source == nil then
    log:complain(tostring(read_trouble))
    return 5
  end
  local outcome: importer.Outcome = { refused = false }
  local chunk, trouble = standalone.compile(file, source, nil, nil, outcome, name)
  if chunk == nil then
    local unfound = outcome.unfound == true
    local hint = if unfound then project_hint(file, source, by_environment) else "" end
    if hint ~= "" then
      log:complain(hint)
      return exit_status.uncompiled
    end
    local shown = require("lang.error_render").annotated(trouble, function(named: string): string?
      local text, _ = Fs.read(named)
      return text
    end)
    local _, _ = Fs.stderr:write(require("cosmic.terminal_text").lines(shown) .. "\n")
    if unfound and by_environment == true and requires_other(file, source) then
      log:complain("this file ran alone, where only cosmic.* modules are found, because COSMIC_STANDALONE=1 " ..
          "(as under `cosmic sandbox`): COSMIC_STANDALONE=0 builds the tree around it, which finds its own")
    end
    return if outcome.refused then exit_status.uncompiled else 5 end
  end
  standalone.measure()
  local arguments = standalone.set_arg(argv, file)
  -- The arguments become `...` at the file's top level, as in a `cosmic -e` chunk.
  local main = standalone.entry(standalone.call(chunk, table.unpack(argv, 3)))
  if main == nil then
    return 0
  end
  return exit_status.of(file, standalone.call(main, arguments))
end

return standalone
