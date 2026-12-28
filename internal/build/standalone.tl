--- `cosmic --standalone <file.tl> [args...]`: runs one file against this binary's own embedded standard library and
--- nothing else.
---
--- When `cosmic <file.tl>` runs a file that requires a project module, it builds the tree the file sits in first. It
--- stages the tree into its build directory, compiles every module in it, and refuses to proceed when the running
--- binary is stale against that tree. When a file requires only `cosmic.*` modules, `cosmic <file.tl>` runs it
--- standalone ([`standalone.runs_alone`]). Building fits a project, not a script whose job is to repair the tree:
--- [`bin/zig`] rebuilds a stale core, so it cannot require a fresh core to run. A standalone run reads only the one
--- file, checks and compiles it in memory with the embedded compiler, and calls it. Nothing is staged, no build
--- directory is written, the tree around the file is never read, and the binary's age against that tree does not
--- matter.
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
end

--- Returns the cache path for a clean compile of `source` by this binary, or nil if [`Fs.cache_dir`] returns no cache
--- directory or the binary records no boot hash. A database with no boot hash (such as a test's closure store) does
--- not tie its sources to a build, so a cache key without a boot hash would outlive edits to the modules `source` was
--- checked against.
local function cached_path(source: string, variables?: {string:string}, own?: boolean, strict?: boolean): string?
  local boot = Store.meta("boot_hash") or ""
  if boot == "" then
    return nil
  end
  local dir, _ = Fs.cache_dir("standalone", { environment = variables })
  if dir == nil then
    return nil
  end
  -- A chunk that takes the tool's own modules is checked against more than a file is, so its Lua is kept apart. The
  -- kind is a word ahead of a separator, so no source spells another kind's key. A strict check is kept apart from a
  -- run, which lets an unused name pass.
  local kind = (if own == true then "own" else "file" end) .. (if strict == true then "-strict" else "" end)
  local key = Hash.hex_sha256(boot .. "\0grammar-new\0" .. kind .. "\0" .. source)
  return dir .. "/" .. key .. ".lua"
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
--- the last day. A cached compile is a regular file named with a lower-case hex SHA-256 and `.lua`; a temporary file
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
    local key = name:match("^([0-9a-f]+)%.lua$") or name:match("^([0-9a-f]+)%.lua%.writing%.")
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

--- Checks and compiles `source` (the file `file`) from Teal to Lua. Uses the cache if this binary compiled these
--- exact bytes cleanly before, and caches the result otherwise. Finds the cache through `variables` if given (as
--- [`Fs.cache_dir`] does), or this process's environment otherwise. Returns nil and all checker errors if the file is
--- not clean.
---
--- The first check of a file name in a process builds and drops its own program, so a run that checks one file holds
--- no checker while the file runs. A later check of that name with the same `own` and `strict` flags keeps a checker
--- alive ([`Alone.keeping`]), avoiding re-lowering the standard library. Only one checker is kept at a time: the one
--- for the last file name checked more than once.
---
--- The new checker ([`internal.build.pipeline`]) imposes no ceiling on the file and takes `cosmic.*` from this
--- binary. If `own` is true (as `cosmic -e` requests), the file may also require the tool's own modules, typed from
--- their sources ([`lang.standard_text`]'s `own`). The binary's database holds those sources alongside the standard
--- library, so the compiled Lua is cached under its own key kind ([`cached_path`]). A run allows unused names and
--- unexpected failure returns ([`lang.syntax_contracts`]); `strict` (as `cosmic check` requests) refuses both, as a
--- tree build does.
function standalone.code(file: string, source: string, variables?: {string:string}, own?: boolean,
                         outcome?: importer.Outcome, strict?: boolean): string?, string
  local cached = cached_path(source, variables, own, strict)
  local code: string?
  if cached ~= nil then
    -- A cache that cannot be read is a miss.
    local read, _ = Fs.read(cached)
    code = read
    if read ~= nil then used(cached) end
  end
  if code == nil then
    -- Only a cache miss loads the checker and the embedded declarations for the standard library (and the tool's
    -- modules when `own` is true). A cached run loads none of the checker's hundred modules
    -- (cmd/cosmic/standalone_cache_tool_test.tl enforces this).
    local made, trouble = checked(file, source, own == true, strict == true)
    if made == nil then
      return nil, trouble
    end
    if made.code == nil then
      if outcome ~= nil then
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
      return nil, table.concat(made.lines, "\n")
    end
    code = made.code
    if cached ~= nil then
      local _, _ = Fs.write(cached, code, 0x180)
      sweep((assert(cached:match("^(.*)/[^/]+$"))))
    end
  end
  return code, ""
end

--- Returns the modules that `source` (the Teal file `file`) requires by literal name, in source order, parsed using
--- the same checker syntax tree as [`standalone.code`]. Returns nil and an error message if the file does not parse.
function standalone.requires(file: string, source: string): {string}?, string
  return require("lang.alone").requires(file, source)
end

--- Returns true if `cosmic <file>` can run `file` as `--standalone` based on its path and `source` alone. That holds
--- when `file`:
---
--- - is not a program's main (`cmd/<name>/main.tl`, which serves `static/` and documents its program from the build)
--- - is not a test (`_test.tl`, whose tests come from the tree compile)
--- - requires by literal name only `cosmic.*` modules ([`internal.build.code_text`]'s `requires`), which the binary
---   carries
---
--- Such a file compiles alone as it would in its tree, and a standalone run builds nothing. The caller decides
--- whether the tree is cosmic's own (where `cosmic.*` modules come from its sources rather than the binary).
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
