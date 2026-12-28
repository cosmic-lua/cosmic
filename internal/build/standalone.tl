--- `cosmic --standalone <file.tl> [args...]`: one file, run against
--- this binary's own embedded standard library and nothing else.
---
--- `cosmic <file.tl>` of a file that requires a module of its project
--- builds the tree the file sits in first -- stages it into its build
--- directory, compiles every module it holds, and refuses to go on when
--- the running binary is stale against that tree; of one that requires
--- only `cosmic.*` modules, it runs as this does ([`standalone.runs_alone`]).
--- Building is right for a project, and wrong for a script whose job is
--- to repair the tree: [`bin/zig`], which rebuilds a stale core, cannot itself need a
--- fresh one. A standalone run reads the one file, checks and compiles
--- it in memory with the embedded compiler, and calls it. Nothing is
--- staged, no build directory is written, the tree around the file is
--- never read, and the binary's age against that tree does not matter.
---
--- Checking a file types every standard module it requires, which
--- costs far more than running it, so a clean compile is remembered:
--- its Lua is kept under `$XDG_CACHE_HOME/cosmic/standalone` (default
--- `$HOME/.cache/cosmic/standalone`), named by the sha256 of this
--- binary's own boot hash, the kind of source (a file, or a chunk of
--- `cosmic -e`) and its bytes, so a different binary or a single changed
--- byte compiles afresh. That cache is the one
--- thing a run writes; one that cannot be written is skipped. Cached
--- Lua is run without another check, so the cache lives only where
--- [`Fs.cache_dir`] vouches no other user can write -- a directory of
--- this user's own, 0700 when made, never a shared fallback such as
--- `/tmp` -- and each file is written 0600; with no such directory
--- (neither variable set, say), or a binary that records no boot hash
--- (a test's closure store), every run compiles afresh. A kept compile
--- is removed thirty days after its use was last dated, as
--- [`internal.build.cache_lifetime`] removes a build directory: a run that reads
--- one dates its use (the file's modification time) when that is over a
--- day old, so one read in the last 29 days stays, and a run that
--- compiles afresh sweeps the directory, at most once a day.
---
--- The file may require `cosmic.*` modules only -- the binary's own,
--- typed from its own sources -- and a `require` of anything else is
--- refused by the checker. The checker is as strict as a tree build's,
--- but for a name the file
--- never uses, which a run lets pass and `cosmic check --standalone <file.tl>`
--- refuses ([`standalone.refusal`]), which never calls the file: a gate on one script that reads neither the tree around
--- it nor its siblings.
---
--- What the file returns is its entry point, called as `cosmic
--- <file.tl>` calls one (see `argv`): a function, or a record whose
--- `main` field is one -- the shape that lets a test `require` the same
--- file for its parts. What that returns is the exit status, judged as
--- a file run's is (internal/build/exit_status.tl): nil is 0, and anything but a
--- whole number from 0 to 255, or text naming one, is complained about
--- with the file's name and exits 2.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Store = require("cosmic.store")
local Compiled = require("internal.cosmic.compiled")
local CodeText = require("internal.build.code_text")
local type Driver = require("internal.build.driver")
local type Checker = require("internal.build.pipeline")
local Globals = require("internal.cosmic.globals")
local Loading = require("internal.cosmic.loading")
local exit_status = require("internal.build.exit_status")
local type importer = require("internal.build.importer")
local log = require("internal.build.logger").log
local sys = require("cosmic.sys")

local record standalone
  --- A loaded chunk, or the entry point one returns.
  type Main = function(...: any): (any...)
  --- The Lua of a module of the working directory's tree, and its file, for [`standalone.loaded_with`].
  record Near
    file: string
    code: string
  end
  --- What [`standalone.refusal`] says of a file.
  record Refusal
    --- Why the checker refuses it, "" where it is clean.
    why: string
    --- How many errors `why` tells, and how many of them `cosmic fix` rewrites ([`lang.rewrite`]).
    errors: integer
    mended: integer
    --- How many of the errors are of the syntax, 0 in a file that parses: `mended` counts none of these.
    syntax: integer
  end
end

--- Where a clean compile of `source` by this binary is kept: nil when
--- there is no cache directory [`Fs.cache_dir`] will vouch for, or the
--- binary records no boot hash, and so no cache. A database with no boot
--- hash (a test's closure store) names no build its sources are fixed in,
--- so a key without one would outlive an edit of the modules the source was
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

--- A day, in seconds: how old a kept compile's date of use gets before a run that reads it dates it again.
local day_s <const> = 24 * 3600

--- The file whose modification time dates the last sweep of the directory.
local swept_name <const> = ".swept"

--- The time, in whole seconds, by sys alone: a cache hit loads no more modules for it.
local function seconds_now(): integer
  local ns, _ = sys.clock_gettime(sys.CLOCK_REALTIME)
  return (ns or 0) // 1000000000
end

--- Dates the use of the kept compile at `path` now, where its date is over a day old: one stat on most runs, and a
--- write once a day.
local function used(path: string)
  local st, _ = sys.lstat(path)
  local now = seconds_now()
  if st ~= nil and st.kind == "file" and now - st.mtime > day_s then
    local _, _ = Fs.set_mtime(path, now)
  end
end

--- Removes from `dir` each kept compile (a SHA-256 in lower-case hex, then `.lua`, a regular file) whose use was last
--- dated over thirty days ago, and each temporary a killed write of one left ([`Fs.write`]'s `.writing.` name) as old,
--- unless a sweep ran in the day before. What cannot be removed stays for the next sweep. A run that writes or dates
--- an entry between the sweep's look and its removal loses it, and the next run compiles it again: the key names
--- the bytes, so nothing else is lost.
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

--- The Lua of a `require` that returns each of `modules` by its name, runs each of `nearby` at its first `require` (again
--- after one that raised, as Lua's does), and asks `load_module` for any other. With `allowed`, it loads only the names
--- `allowed` lets, and `env` has no `load`, `loadfile` or `dofile` that loads code.
local OWN_REQUIRE <const> = "local modules, load_module, nearby, allowed, env = ... local loaded = {} " ..
  "if allowed ~= nil then for _, n in ipairs({'load', 'loadfile', 'dofile'}) do env[n] = function() " ..
  "error(n .. ': this chunk loads no code but the modules it may require', 2) end end end " ..
  "return function(name) local found = modules[name] if found ~= nil then return found end " ..
  "if allowed ~= nil and not allowed(name) then error('require(\"' .. tostring(name) .. '\"): " ..
  "this chunk may not load that module', 2) end " ..
  "local near = nearby[name] if near == nil then return load_module(name) end " ..
  "if loaded[name] == nil then loaded[name] = true local ok, value = pcall(near, name) " ..
  "if not ok then loaded[name] = nil error(value, 0) end if value ~= nil then loaded[name] = value end end " ..
  "return loaded[name] end"

--- `code`, Lua the checker wrote of `file`, loaded as `file`'s chunk, its globals `env`.
local function loaded_in(file: string, code: string, env: mut {string: any}): standalone.Main?, string
  local chunk, chunk_trouble = Compiled.load(code, "@" .. file, env)
  if chunk == nil then
    return nil, file .. ": " .. tostring(chunk_trouble)
  end
  return chunk, ""
end

--- Gives the program that is to run `loader`, which loads a file by the checker, for [`cosmic.load`].
function standalone.lend(loader: function(asked: Loading.Asked): Loading.Loaded)
  Loading.loader = loader
end

--- `code`, Lua the checker wrote of `file`, loaded as `file`'s chunk, with a `require` that resolves each of
--- `modules` by its name, as a module the binary does not hold: the module of an MCP server a snippet of cosmic agent
--- requires ([`cmd/cosmic/agent_worker.tl`]). Each of `nearby`, the Lua of a module of the working directory's tree by its
--- name, with its file ([`Pipeline.Alone.nearby`]), runs at its first `require`, in the same globals, as a tree runs it.
--- With `allowed`, the chunk is held to the code it says: a `require` of any other name raises, and `load`, `loadfile`
--- and `dofile` raise too, so the chunk loads no code but what it may require.
function standalone.loaded_with<M>(file: string, code: string, modules: {string: M},
                                   nearby?: {string: standalone.Near},
                                   allowed?: function(name: string): boolean): standalone.Main?, string
  local globals = Globals.table()
  local own: mut {string: any} = {}
  for k, v in pairs(globals) do
    own[k] = v
  end

  local loaders: mut {string: standalone.Main} = {}
  for name, near in pairs(nearby or {}) do
    local chunk, trouble = loaded_in(near.file, near.code, own)
    if chunk == nil then
      return nil, trouble
    end
    loaders[name] = chunk
  end
  local made = assert(load(OWN_REQUIRE, "=own_require", "t", globals))
  own["require"] = made(modules, globals["require"], loaders, allowed, own)
  return loaded_in(file, code, own)
end

--- What [`checked`] holds: the keys checked once, and one checker that lives on, for the key last checked again.
local record Held
  mut seen: mut {string: boolean}
  mut count: integer
  mut key: string?
  mut kept: Checker.Kept?
end
local held: Held = { seen = {}, count = 0, key = nil, kept = nil }
--- How many keys [`held`] remembers as seen; past this they are forgotten, so a process that checks many names keeps
--- a small table. Only one checker is ever kept.
local HELD_MOST <const> = 64

--- What the checker makes of `source`, the file `file`, alone ([`Pipeline.checked_alone`]) as [`standalone.code`] asks:
--- with the tool's own modules where `own`, and an unused name refused where `strict`; `own` and not `strict`, a chunk
--- of `-e`, also lets a `c and x or y` (and_ternary) and operators that mix (mixed_operators) pass. nil and why where
--- the options of a file alone cannot be had.
local function checked(file: string, source: string, own: boolean, strict: boolean): Checker.Alone?, string
  local Pipeline = require("internal.build.pipeline")
  local key = file .. "\0" .. tostring(own) .. tostring(strict)
  local kept = held.kept
  if kept ~= nil and held.key == key then
    -- Taken while it checks, so a check that raises leaves no half-made build to answer the next.
    held.kept, held.key = nil, nil
    local made = kept:check(source)
    held.kept, held.key = kept, key
    return made, ""
  end
  local options, trouble = Pipeline.alone()
  if options == nil then
    return nil, file .. ": " .. trouble
  end
  if own then
    options = { globals = options.globals, types = options.types,
      standard = Pipeline.carried_own(), project = options.project }
  end
  -- A run is no review: an unused name is let pass, as an agent's snippet lets it pass. `cosmic check`, `cosmic fix`
  -- and a tree's tests still refuse it.
  options.lax = not strict
  -- A chunk of `-e` is a throwaway no tree keeps: a `c and x or y` or a mix of operators in it is let pass too.
  options.throwaway = own and not strict
  -- What a tree's build holds the file to besides the checker, `cosmic check` holds it to as well, so a file that passes
  -- alone passes in its tree.
  options.contracts = strict
  -- A file's entry point is held to a declaration, as `cosmic fix` holds it in a tree; a chunk's exit code is not.
  local entry = not own
  if held.seen[key] == nil then
    if held.count >= HELD_MOST then
      held.seen, held.count = {}, 0
    end
    held.seen[key] = true
    held.count = held.count + 1
    return Pipeline.checked_alone(file, source, options, nil, entry, entry), ""
  end
  -- The checker kept before is dropped first, so two are never held at once.
  held.kept, held.key = nil, nil
  local made = Pipeline.kept_alone(file, options, nil, entry, entry)
  local answer = made:check(source)
  held.kept, held.key = made, key
  return answer, ""
end

--- `file`'s Teal, checked and compiled to Lua -- from the cache when this
--- binary compiled these exact bytes cleanly before, and kept there when
--- not. The cache is found through `variables` when given (as
--- [`Fs.cache_dir`] finds it), and this process's own otherwise. nil and
--- every complaint of the checker when the file is not clean. The first
--- check of a file name in a process builds a program of its own and drops it, so a run that checks one file holds no
--- checker while the file runs; a later check of that name, as the same `own` and `strict` ask, keeps a checker that
--- lives on ([`Pipeline.kept_alone`]), so what the earlier texts lowered of the standard library is not lowered again.
--- One such checker is kept at a time: that of the name last checked again. The new
--- checker ([`internal.build.pipeline`]) holds the file to no ceiling and takes `cosmic.*` from this binary. With `own`, as `cosmic -e` asks, the file
--- may also require the tool's own modules, which the checker types from their sources ([`internal.build.standard_text`]'s `own`):
--- the binary's database holds those as it holds the standard library's, so its Lua is kept as a file's is, under a
--- key of its own kind ([`cached_path`]). A run lets a name the file never uses pass, and a failure returned as no reader expects one
--- ([`internal.build.syntax_contracts`]); `strict`, as `cosmic check` asks, refuses both, as a tree build does.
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
    -- What the checker reads besides the file is the declarations of the standard library (and for `own` the tool's
    -- modules), which the tool carries, read only for a file the cache does not hold. So is the checker itself: a
    -- cached run loads none of its hundred modules (cmd/cosmic/standalone_cache_tool_test.tl holds it to that).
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

--- The modules `source`, which is `file`'s Teal, requires by a literal name, in the order they stand: read by the syntax tree
--- of the checker that compiles the file ([`standalone.code`]). nil and why where the file does not parse.
function standalone.requires(file: string, source: string): {string}?, string
  return require("internal.build.pipeline").requires(file, source)
end

--- Whether `cosmic <file>` runs `file` as `--standalone` does, by its path and `source` alone: where it is no
--- program's main (`cmd/<name>/main.tl`, whose run serves its `static/` and documents its program from the build)
--- and no test (`_test.tl`, whose tests the tree's compile gives it), and requires by a literal name only
--- `cosmic.*` modules ([`internal.build.code_text`]'s `requires`), which the binary carries. Such a file
--- compiles alone as it would in its tree, and a standalone run of it builds nothing. Whether the tree is
--- cosmic's own, whose `cosmic.*` modules are its sources and not the binary's, the caller says.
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

--- `source`, a chunk of `cosmic -e` named `file`, checked as a file at the root of the working directory's tree is (but
--- for an unused name and a `c and x or y`, which a chunk lets pass), and compiled to a
--- loaded chunk: it requires that tree's modules ([`internal.build.chunk_requires`]) as well as `cosmic.*` and the tool's own, and each it
--- reaches is checked with it and runs at its first `require`. Not cached: the modules it reaches may change under it.
--- `outcome` as [`standalone.code`] says.
function standalone.compile_nearby(file: string, source: string, outcome?: importer.Outcome):
    standalone.Main?, string
  local Pipeline = require("internal.build.pipeline")
  local Nearby = require("internal.build.chunk_requires")
  local options, trouble = Pipeline.alone()
  if options == nil then
    return nil, file .. ": " .. trouble
  end
  local found: mut {string: Pipeline.Nearby} = {}
  local carried = Pipeline.carried_own()
  local near = Nearby.provider({ "." }, found)
  options = { globals = options.globals, types = options.types, project = options.project, nearby = found,
    standard = function(module: string): Driver.Source?
      return carried(module) or near(module)
    end }
  options.lax = true
  options.throwaway = true
  local made = Pipeline.checked_alone(file, source, options, nil, false, false)
  local code = made.code
  if code == nil then
    if outcome ~= nil then outcome.refused = true end
    return nil, table.concat(made.lines, "\n")
  end
  local nearby: mut {string: standalone.Near} = {}
  for name, lua in pairs(made.nearby or {}) do
    nearby[name] = { file = assert(found[name]).file, code = lua }
  end
  local none: {string: boolean} = {}
  return standalone.loaded_with(file, code, none, nearby)
end

--- `file`'s Teal, checked and compiled to a loaded chunk ([`standalone.code`],
--- loaded as `file`'s, or as the module `module`'s where given, as its tree loads it), `own` and `outcome` as it says
--- there.
function standalone.compile(file: string, source: string, variables?: {string:string}, own?: boolean,
                            outcome?: importer.Outcome, module?: string, strict?: boolean): standalone.Main?, string
  local code, trouble = standalone.code(file, source, variables, own, outcome, strict)
  if code == nil then
    return nil, trouble
  end
  return loaded_in(module or file, code, Globals.table())
end

--- What `fn`, the top level or the main of a program the tool runs, returns for the arguments after it: called as [`Compiled.call`]
--- calls it, so an `error(e, 2)` in it blames no line of the tool's.
function standalone.call(fn: standalone.Main, ...: any): any
  local value: any = Compiled.call(fn, ...)
  return value
end

--- The entry point `produced` names: itself when it is a function, its
--- `main` field when that is one, nil otherwise.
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

--- The first module `file` requires by a literal name that is no `cosmic.*` module but a file of the project the file sits
--- in: found as `<name>.tl`, `<name>/init.tl` or `<name>.tmpl` (the name's dots as slashes) beside the file or in a directory
--- above it, as far up as the root `cosmic <file>` would build as the project: the working directory when the file sits
--- under it, the file's own directory otherwise (`root_of` in [`cmd/cosmic/dispatch.tl`]). nil where there is none, or the file does
--- not parse.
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

--- What `file`, refused alone, is told where it requires a module of its project ([`project_module`]), or "";
--- `by_environment` as [`standalone.run`] says.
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

--- Whether `file` requires, by a literal name, a module that is not `cosmic.*`.
local function requires_other(file: string, source: string): boolean
  local required, _ = standalone.requires(file, source)
  for _, name in ipairs(required or {}) do
    if name:sub(1, 7) ~= "cosmic." and name ~= "cosmic" then return true end
  end
  return false
end

--- Why the checker refuses `source`, the file `file`, checked alone as a run checks it but for what `strict` refuses
--- ([`standalone.code`]), as a tree's build does. The file is not run.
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
  -- Its top level finds them in `arg`, as `lua file a b` gives them.
  rawset(_G as mut {string:mut {integer:string}}, "arg", arguments) -- checked: cast_refused, unchecked_binding
  return arguments
end

--- Has the program that is to run measure itself where `COSMIC_MEASURE` names a file for that ([`cosmic.measure`]). One that cannot
--- be written stops no program.
function standalone.measure()
  if sys.getenv("COSMIC_MEASURE") == nil then return end
  local begun, why = require("cosmic.measure").begin()
  if begun == nil then log:complain("COSMIC_MEASURE: " .. tostring(why)) end
end

--- Runs `argv[2]` standalone: `argv` is the whole command line, `--standalone`
--- at slot 1, so the file sees what follows its own path, and its path at
--- `argv[0]`. `by_environment` says that COSMIC_STANDALONE=1 made this run
--- standalone, not the command line, so that a file refused for a module that is
--- not `cosmic.*` is told of it. One that is a module of the file's project is all that such a file is told: the
--- checker's own finding, that the project has no such module, is wrong of it. A file the checker refuses or that does not parse exits [`exit_status.uncompiled`].
--- `name`, where given, is the module the file is, as a file run that runs it alone names it: its chunk is loaded as
--- that module's, as its tree loads it (a traceback and coverage name the module).
function standalone.run(argv: {string}, by_environment?: boolean, name?: string): integer
  local file = argv[2]
  if file == "--check" then
    log:complain("--standalone --check was removed: use `cosmic check --standalone <file.tl>`")
    return 2
  end
  if file == nil then
    log:complain("usage: cosmic --standalone <file.tl> [args...]")
    return 2
  end
  if file == "" then
    log:complain("--standalone: an empty file name")
    return 2
  end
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
    local shown = require("internal.build.error_render").annotated(trouble, function(named: string): string?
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
  -- The words are the `...` of the file's top level, as they are of a chunk of `cosmic -e`.
  local main = standalone.entry(standalone.call(chunk, table.unpack(argv, 3)))
  if main == nil then
    return 0
  end
  return exit_status.of(file, standalone.call(main, arguments))
end

return standalone
