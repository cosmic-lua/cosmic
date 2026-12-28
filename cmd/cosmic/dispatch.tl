--- What the binary's main does with its command line, as a module rather than main itself so tests can run a verb
--- in-process ([`cmd.cosmic.invoke`]). [`cmd/cosmic/main.tl`] hands [`Dispatch.main`] every command line except a
--- test worker (`cosmic test --worker`) and the sandbox probe (`cosmic test --sandbox-probe`). It runs those two
--- itself so neither loads anything from this module. Here, `cosmic test --worker` is `test` refusing an option it
--- does not know.
---
--- A bare path runs a file, and a folder that holds a main.tl runs that file. cosmic checks the file and the modules of
--- its tree that it requires, and runs it ([`run_alone`]). Where the file needs a build, cosmic builds the tree that it
--- sits in into that tree's own database, and then requires the module ([`run`]).

local exit_status = require("internal.build.exit_status")
local help_source = require("internal.build.help_source")
local logger = require("internal.build.logger")
local type verb_spec = require("cmd.cosmic.verb_spec")
local type tree_type = require("internal.build.tree")

local log = logger.log

-- Require modules lazily inside the code that needs them. A verb's command line then loads only that verb's module
-- ([`verb_list.find`]). `-e`, `--version` and `--standalone`, which a test's child runs most, load nothing that the
-- verbs or their help read. internal/build/dispatch_tool_test.tl holds `-e` to that. Only `cosmic help` of a verb
-- loads its spec.

--- The tree of a file run, which its modules are named from, and why it is that one.
local record Root
  --- The tree's directory, absolute.
  dir: string
  --- Which rule chose it, as a hint names it: the working directory, or the file's own directory.
  chosen: string
  --- The file run, absolute.
  file: string
end

--- Returns the tree of a file run. When the file sits under the working directory, it chooses the working
--- directory. That way, `cosmic cmd/notes` from a project's root builds the project as `test` and `build` do,
--- and the file reaches the rest of the project. Otherwise it chooses the file's own directory, so a file anywhere
--- else runs on its own. `/` holds every file and is no project's root, so a run from `/` (cron, a service) also uses
--- the file's own directory.
local function root_of(file: string): Root?, string
  local Fs = require("cosmic.fs")
  local resolved, trouble = Fs.absolute(file)
  if resolved == nil then
    return nil, tostring(trouble)
  end
  local here, _ = Fs.absolute(".")
  if here ~= nil and here ~= "/" and Fs.within(resolved, here) then
    return { dir = here, chosen = "the working directory, which holds the file", file = resolved }, ""
  end
  return {
    dir = Fs.dirname(resolved),
    chosen = "the file's own directory, since the working directory " ..
      (if here == "/" then "is `/`" else "does not hold the file" end),
    file = resolved,
  }, ""
end

--- Returns the refusal message when `tree_root` is `/`, or nil for any other tree. A tree of `/` would stage the
--- whole file system, so the run refuses it before anything is staged. Only a file in `/` itself has a tree of `/`.
local function refused_root(file: string, tree_root: Root): string?
  if tree_root.dir ~= "/" then return nil end
  return file .. ": this run would build the tree of `/`, " .. tree_root.chosen .. ", and cosmic does not build `/`; " ..
    "move the file into a directory of its own"
end

--- Returns a hint suffix for a refusal of `word` (given where a file to run goes) if `cmd/<word>` here is a program's
--- folder, or "" otherwise.
local function program_meant(word: string): string
  local name = word:gsub("/+$", "")
  -- `cmd/..` would name a folder outside cmd/, and an absolute path is not a program's name.
  if name == "" or name:sub(1, 1) == "/" or name:match("^%.+$") ~= nil then return "" end
  local folder = "cmd/" .. name
  return if require("internal.build.program_folder").main_of(folder) ~= nil then
    "; did you mean " .. folder .. "?" else "" end
end

--- Returns the refusal of the folder `word`, which holds no main.tl. The refusal says what to run instead.
local function no_program(word: string): string
  local meant = program_meant(word)
  local within = require("internal.build.program_folder").within(word)
  return word .. " is a folder with no main.tl, so it is not a program" .. (if meant ~= "" then meant
    elseif #within > 0 then "; the programs in it: " .. table.concat(within, ", ")
    else ": name a .tl file in it, or write its main.tl" end)
end

--- Returns the module name for `file` from its path relative to `root`. A directory's `init.tl` is the directory's
--- module, as the build's `inputs` view (internal/build/work.tl) names it.
local function module_of(root: string, file: string): string?, string
  local Fs = require("cosmic.fs")
  local String = require("cosmic.string")
  local resolved, trouble = Fs.absolute(file)
  if resolved == nil then
    return nil, tostring(trouble)
  end
  -- A tree of `/` would stage the whole file system, and `root .. "/"` would check for `//`. A file run refuses `/`
  -- first, by the rule that chose it ([`refused_root`]).
  if root == "/" then
    return nil, file .. ": cosmic does not build the tree of `/`"
  end
  if not String.starts_with(resolved, root .. "/") then
    return nil, file .. " is not inside " .. root
  end
  local relative = resolved:sub(#root + 2)
  if String.ends_with(relative, ".lua") then
    return nil, file .. " is Lua, and cosmic runs Teal, checked: rename it to " ..
      (relative:gsub("%.lua$", ".tl")) .. " and run `cosmic fix` on it to see what the checker asks of it"
  end
  if not String.ends_with(relative, ".tl") then
    return nil, file .. " is not a Teal source: cosmic runs a file that ends in .tl, or a folder that holds a main.tl"
  end
  local name = relative:gsub("/init%.tl$", ""):gsub("%.tl$", "")
  return (name:gsub("/", ".")), ""
end

--- Returns `trouble` (the reason a file run's build failed), appending a `--standalone` hint when the failing file is
--- not the file run and the file run requires no project module. `--standalone` finds only `cosmic.*` modules. It can
--- run such a file past a refused file beside it, but cannot run a file that requires a project module directly or
--- through another. A file that does not parse gets no hint. `file` is the path named on the command line.
local function with_standalone_hint(trouble: string, file: string, name: string): string
  local culprit = trouble:match("^([^:\n]+):")
  if culprit == nil or not (culprit:match("%.tl$") ~= nil or culprit:match("%.tmpl$") ~= nil) then
    return trouble
  end
  local module = culprit:gsub("%.tmpl$", ""):gsub("%.tl$", ""):gsub("/init$", ""):gsub("/", ".")
  if module == name then
    return trouble
  end
  local Fs = require("cosmic.fs")
  local source, _ = Fs.read(file)
  if source == nil then
    return trouble
  end
  -- The requires as the checker's syntax tree reads them, the way `--standalone` itself reads them.
  local required, _ = require("internal.build.standalone").requires(file, source)
  if required == nil then
    return trouble
  end
  for _, needed in ipairs(required) do
    if needed:sub(1, 7) ~= "cosmic." then
      return trouble
    end
  end
  return trouble .. "\n" .. "cosmic: " .. culprit .. " is not the file run, but a run builds the tree around its file; " ..
    "`cosmic --standalone " .. file .. "` (or COSMIC_STANDALONE=1) runs the file alone"
end

--- Returns `trouble` (the reason a file run's build failed). When the checker reports a `require` of a module the
--- tree does not hold (`require_unknown`), it appends the run's tree and the rule that chose it. A file run
--- from below or outside its project's root has a smaller tree that lacks modules named from the project's root.
--- The line states only what the run knows. It cannot tell which project the file belongs to.
local function with_tree_hint(trouble: string, root: Root): string
  if trouble:find("(require_unknown)", 1, true) == nil then
    return trouble
  end
  -- The build's "did you mean `proj.m`" stays beside this line. It is the fix when the tree is the right one, and a
  -- run from a directory above the project cannot tell when the tree is not.
  return trouble .. "\n" .. "cosmic: this run found modules in the tree " .. root.dir .. ", " .. root.chosen ..
    "; a module is named from the tree's root, so if the file belongs to a project elsewhere, run it from that " ..
    "project's root"
end

--- Runs module `name` (file `file` in `tree_root`), which `require` finds by now, as do those it requires. `argv` is the
--- run's command line, with the file at slot 1.
local function start(file: string, argv: {string}, tree_root: Root, name: string): integer
  local standalone = require("internal.build.standalone")
  -- `arg[0]` is the script, so the table is keyed by position and not a sequence.
  local arguments: mut {integer: string} = {}
  arguments[0] = file
  local words: mut {string} = {}
  for slot = 2, #argv do
    arguments[slot - 1] = argv[slot]
    words[#words + 1] = assert(argv[slot])
  end
  -- The file's top level finds its words in `arg` and in its `...`, as `lua file a b` gives them.
  rawset(_G as mut {string:mut {integer:string}}, "arg", arguments) -- checked: cast_refused, unchecked_binding
  -- What [`Proc.relaunch`] takes as `script`, so the program can start itself again.
  local source_run = require("internal.cosmic.source_run")
  source_run.script = tree_root.file
  source_run.root = tree_root.dir
  -- What [`Assets.default`] reads to serve a program's own `cmd/<name>/static/` from disk, as a built one carries it.
  source_run.main = name
  if require("internal.cosmic.wasm").here then require("internal.build.page_tool").started() end
  standalone.measure()
  local load_module = require("internal.build.load_module")
  local entry = standalone.entry(load_module.run(name, words))
  if entry ~= nil then
    return exit_status.of(file, standalone.call(entry, arguments))
  end
  return 0
end

--- [`start`]s module `name` from the projection `database` written by a build of the tree.
local function run_projected(file: string, argv: {string}, tree_root: Root, name: string, database: string): integer
  local Store = require("cosmic.store")
  -- Another build of the tree may have replaced `database` since this run wrote it. In that case, this run uses that
  -- build. The projection is the tool's own output of this run, not a file it was handed.
  local attached, attach_trouble = Store.attach(database, { unchecked_bytecode = true })
  if not attached then
    log:complain(tostring(attach_trouble))
    return 5
  end
  require("internal.cosmic.source_run").projection = database
  return start(file, argv, tree_root, name)
end

--- Runs `file` (module `name` of `tree_root`) like `run` does, without taking the working database's write lock held
--- by another run. It runs only when the last good run still holds ([`internal.build.run_stamp`]):
---
--- - the database read without writing ([`work.settled_read`]) matches the tree
--- - the tool is as new as cosmic's own tree ([`reboot.settled`])
--- - the projection that run left is the one a build would write again
---
--- Returns nil if any condition does not hold or cannot be read. The caller then waits for the lock. It attaches the
--- projection as [`run_projected`] does, so a build publishing another projection meanwhile is one a locked run meets
--- too. `standing` is what the tree is to the running tool ([`tree.standing`]).
local function run_unlocked(file: string, argv: {string}, tree_root: Root, name: string,
                            standing: tree_type.Standing): integer?
  local build_paths = require("internal.build.paths")
  local root = tree_root.dir
  local dir, _ = build_paths.optional(root)
  if dir == nil then return nil end
  local db, _ = require("internal.build.work").settled_read(root, standing)
  if db == nil then return nil end
  if standing.own and not require("internal.build.reboot").settled(db) then
    local _, _ = db:close()
    return nil
  end
  local run_stamp = require("internal.build.run_stamp")
  local key = run_stamp.key(db, standing.own, run_stamp.tool_as_written(), name)
  local _, _ = db:close()
  local database = build_paths.under(dir).projection
  if key == nil or not run_stamp.holds(dir, key, name, database) then return nil end
  return run_projected(file, argv, tree_root, name, database)
end

-- TODO: treat a module of the tree that a run calls as an entry point ([`Declarations.Input.entry`]). The checker
-- treats only a program's cmd/<name>/main.tl and a file run alone as entry points, since any module of a tree may be
-- run.

--- Runs a file as a module, loading it once its tree is built. The file's top level finds its arguments in the global
--- `arg` and in its `...`.
---
--- If the file returns a function, cosmic calls it with one argument: an array of the arguments after the file's own
--- path on the command line. The array is indexed from 1 like any ordinary Lua array, so `#argv` and `ipairs(argv)`
--- see only those arguments and nothing before them. The file's own path is at `argv[0]`, as in C, Lua and shells. No
--- length or loop starts before 1, so a caller that wants its own name reads `argv[0]` directly. If the file returns
--- a record whose `main` field is a function, cosmic calls that field the same way.
---
--- The function's return value sets the exit code, as in a built program (see internal/build/exit_status.tl). Nil
--- exits 0. Anything other than a whole number from 0 to 255, or text naming one, exits 2. If the file returns no
--- function, the exit code is 0.
---
--- `argv` is the whole command line with `file` at slot 1. The file sees only what follows `file` as its own `argv`.
local function run(file: string, argv: {string}): integer
  local Clock = require("cosmic.clock")
  local clock = require("internal.build.clock")
  local type importer = require("internal.build.importer")
  local Store = require("cosmic.store")
  local tree = require("internal.build.tree")
  local build_paths = require("internal.build.paths")
  local work = require("internal.build.work")
  -- [`Dispatch.main`] has put the main.tl in place of a folder that holds one.
  local there, _ = require("cosmic.fs").status(file)
  if there ~= nil and there.is_dir then
    log:complain(no_program(file))
    return 5
  end
  local tree_root, trouble = root_of(file)
  if tree_root == nil then
    log:complain(trouble)
    return 5
  end
  local refused = refused_root(file, tree_root)
  if refused ~= nil then
    log:complain(refused)
    return 5
  end
  local root = tree_root.dir
  local name, why = module_of(root, file)
  if name == nil then
    log:complain(why)
    return 5
  end

  local started = Clock.monotonic_ns()
  local standing, standing_trouble = tree.standing(root)
  if standing == nil then
    log:complain(standing_trouble)
    return 5
  end
  -- In a project, a tool older than the checkout it was built from rebuilds from that checkout and re-enters this
  -- command line first ([`reboot.checkout_exit`]). cosmic's own tree is checked below. A release is not built from a
  -- checkout.
  if not standing.own and Store.meta("built_from") ~= nil then
    local code = require("cmd.cosmic.stale").checkout_exit(argv, root)
    if code ~= nil then
      return code
    end
  end
  -- When another run holds the write lock, a module whose last good run still matches the tree runs without waiting
  -- for the lock ([`run_unlocked`]).
  local doing = "running " .. file
  local opening, try_trouble = work.try_open(root, doing)
  if opening == nil then
    log:complain(try_trouble)
    return 5
  end
  local held = opening.handle
  if held == nil and opening.other_schema == nil then
    local code = run_unlocked(file, argv, tree_root, name, standing)
    if code ~= nil then
      return code
    end
  end
  if held == nil then
    local waited, open_trouble = work.open(root, nil, doing)
    if waited == nil then
      log:complain(open_trouble)
      return 5
    end
    held = waited
  end
  local handle = held
  local staged, stage_trouble = work.stage(handle, standing)
  if staged == nil then
    local _, _ = work.close(handle)
    log:complain(stage_trouble)
    return 5
  end

  -- A stale tool refuses, or rebuilds itself or has zig boot the core
  -- and re-enters this command line ([`reboot.guard`]).
  if standing.own then
    local code = require("internal.build.reboot").guard(handle, root, argv)
    if code ~= nil then
      return code
    end
  end

  local run_stamp = require("internal.build.run_stamp")
  local database = build_paths.under(handle.dir).projection

  -- If nothing the build reads has changed since the last good run of this module, the projection that run left is
  -- the one a build would write again ([`internal.build.run_stamp`]).
  local stamp_key = run_stamp.key(handle.db, standing.own, run_stamp.tool_as_written(), name)
  if stamp_key ~= nil and run_stamp.holds(handle.dir, stamp_key, name, database) then
    local _, _ = work.close(handle)
    return run_projected(file, argv, tree_root, name, database)
  end

  -- The compiler this binary is, as the build that made it recorded.
  local tool = run_stamp.own_tool()
  local outcome: importer.Outcome = { refused = false }
  local result, compile_trouble = require("internal.build.importer").compile_for(handle, tool, name,
    require("internal.build.shared_compiles").for_build(), outcome)
  if result == nil then
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, 0, 0, "FAIL")
    local hinted = with_tree_hint(with_standalone_hint(compile_trouble, file, name), tree_root)
    local _, _ = work.close(handle)
    log:complain(require("lang.error_render").annotated(hinted, function(named: string): string?
      local text, _ = require("cosmic.fs").read(root .. "/" .. named)
      return text
    end))
    return if outcome.refused then exit_status.uncompiled else 5 end
  end
  local writer = require("internal.build.writer")
  local written, write_trouble = writer.write_recorded(handle, database, result, started, staged)
  -- Keyed again over the plan this build made, the one the next run's stage finds, and the links the write signed
  -- ([`internal.build.run_stamp`]).
  local signed = writer.signed()
  local made_key = if written and signed.signature ~= "" and #result.refused == 0 and #result.left_out == 0 then
    run_stamp.key_of(tool, name, signed.rows, signed.links) else nil end
  local _, _ = work.close(handle)
  if not written then
    log:complain(write_trouble)
    return 5
  end
  if made_key ~= nil then
    run_stamp.mark(handle.dir, made_key, name, signed.signature)
  end

  -- A file [`importer.compile`] refused (one whose top-level `return` collides with the tail generated for its tests)
  -- is left out of the database. The requested file compiled, so this only warns.
  for _, line in ipairs(result.refused) do
    log:complain("warning: " .. line)
  end
  -- A broken file that the run does not reach is also left out of the database, and the run continues without it
  -- ([`importer.compile_for`]). `cosmic docs` and `uses` still read it from its last good rows
  -- ([`internal.build.left_rows`]).
  for _, line in ipairs(result.left_out) do
    log:complain("warning: " .. line)
  end
  -- Only a build whose run is kept is found again.
  if made_key ~= nil then require("internal.build.page_tool").anew(argv) end
  return run_projected(file, argv, tree_root, name, database)
end

--- Runs `file` without a build of its tree: checks only the file and the modules of the tree that it requires, directly
--- or through another ([`standalone.compiled`]). Other files of the tree are never read, and only the compile cache is
--- written.
---
--- Returns nil when the file must run in a build of its tree: where the file or a module of it needs one
--- ([`standalone.reached`]), and in cosmic's own tree, whose `cosmic.*` modules are its sources. A tool built from a
--- checkout checks itself against that checkout first, as a tree run does ([`reboot.checkout_exit`]). A release is
--- not built from a checkout. `argv` is the whole command line, with the file at slot 1.
local function run_alone(file: string, argv: {string}): integer?
  local Fs = require("cosmic.fs")
  local standalone = require("internal.build.standalone")
  local source, _ = Fs.read(file)
  if source == nil then
    return nil
  end
  local tree_root, _ = root_of(file)
  if tree_root == nil or tree_root.dir == "/" then
    return nil
  end
  local name, _ = module_of(tree_root.dir, file)
  if name == nil then
    return nil
  end
  local standing, _ = require("internal.build.tree").standing(tree_root.dir)
  if standing == nil or standing.own then
    return nil
  end
  -- The modules' files are named from the working directory where that is the tree, as a build names them.
  local reached = standalone.reached(file, name, source, if tree_root.dir == Fs.absolute(".") then "." else tree_root.dir end)
  if reached == nil then
    return nil
  end
  if require("cosmic.store").meta("built_from") ~= nil then
    local code = require("cmd.cosmic.stale").checkout_exit(argv, tree_root.dir)
    if code ~= nil then
      return code
    end
  end
  local type importer = require("internal.build.importer")
  local outcome: importer.Outcome = { refused = false }
  local compiles, trouble = standalone.compiled(reached, outcome)
  if compiles == nil then
    local shown = require("lang.error_render").annotated(trouble, function(named: string): string?
      local text, _ = Fs.read(named)
      return text
    end)
    local _, _ = Fs.stderr:write(require("cosmic.terminal_text").lines(with_tree_hint(shown, tree_root)) .. "\n")
    return if outcome.refused then exit_status.uncompiled else 5 end
  end
  if compiles.kept_anew then require("internal.build.page_tool").anew(argv) end
  local unloaded = standalone.provide(compiles)
  if unloaded ~= nil then
    log:complain(unloaded)
    return 5
  end
  return start(file, argv, tree_root, name)
end

--- Returns the spec for the verb named by `word`, loading only that verb's module, or nil if `word` names no verb. A
--- bare verb ([`Spec.bare`]) prints no summary because its output is data. cmd/cosmic/json.tl says why.
local function spec_of(word: string): verb_spec.Spec?
  if word == "help" then return require("cmd.cosmic.help").spec end
  return require("cmd.cosmic.verb_list").find(word)
end

local record Dispatch
end

help_source.provide(function(): {string: string} return require("cmd.cosmic.help").texts() end)

help_source.provide_verbs(function(): help_source.Verbs
  return require("cmd.cosmic.help").verbs()
end)

--- Loads [`cosmic.removed`] into `package.loaded` for [`lang.removed_fix`], which reads it there without
--- requiring it. The catalog only affects error text, so it stays outside the compiler's identity, as this module
--- does. If the tool's store does not carry the module, the load fails and no fix is offered.
local function load_removed_catalog()
  local _, _ = pcall(require, "cosmic.removed")
end

--- Runs `cosmic --profile <dir> <command...>` with `COSMIC_PROFILE=<dir>`, so each cosmic process writes
--- `<dir>/<pid>.prof` (`cosmic help profile`). The core reads `COSMIC_PROFILE` at startup before any Lua runs. If
--- `COSMIC_PROFILE` is already set, this process runs the command directly. Otherwise it starts the tool again with
--- `COSMIC_PROFILE` set and returns the child's exit code (or 128 plus the signal that ended it). Returns 2 if it
--- refuses the command line, or 5 if the child cannot start. `argv` is the command line, with `--profile` at slot 1.
local function profiled(argv: {string}, main: function({string}): integer): integer
  local dir = argv[2]
  if dir == nil or dir == "" or dir:sub(1, 1) == "-" or argv[3] == nil then
    log:complain("--profile takes a directory and the command to profile, `cosmic --profile <dir> " ..
        "<file.tl|verb> ...`, not " .. (if dir == nil then "nothing" else dir end) ..
        "; see `cosmic help profile`")
    return 2
  end
  local rest: mut {string} = {}
  for slot = 3, #argv do
    rest[#rest + 1] = argv[slot]
  end
  local Env = require("cosmic.env")
  if Env.get("COSMIC_PROFILE") == dir then
    return main(rest)
  end
  -- Creates parent directories as `cosmic test --profile` does. The core creates only the final directory.
  local made, made_trouble = require("cosmic.fs").mkdirs(dir)
  if not made then
    log:complain("--profile: " .. tostring(made_trouble))
    return 5
  end
  local Proc = require("cosmic.proc")
  local relaunch, trouble = Proc.relaunch()
  if relaunch == nil then
    log:complain("--profile: cannot start the tool again: " .. tostring(trouble))
    return 5
  end
  local environment = Env.all()
  for name, value in pairs(relaunch.env) do
    environment[name] = value
  end
  environment["COSMIC_PROFILE"] = dir
  local again: mut {string} = {}
  for _, given in ipairs(relaunch.argv) do
    again[#again + 1] = given
  end
  for _, given in ipairs(rest) do
    again[#again + 1] = given
  end
  -- A child, not an exec: the tool's descriptors (its artifact's) are closed across an exec.
  local Child = require("cosmic.child")
  local result, run_trouble = Child.run(again, { env = environment, fds = relaunch.fds, cwd = relaunch.cwd,
    timeout_ns = Child.FOREVER, process_group = false })
  if result == nil then
    log:complain("--profile: cannot start the tool again: " .. tostring(run_trouble))
    return 5
  end
  local code = result.code
  if code ~= nil then return code end
  return 128 + (result.signal or 0)
end

--- Whether `argv` asks for help alone: `help`, `--help` or `-h`, or a verb and one of the two.
local function asks_help(argv: {string}): boolean
  local word, second = argv[1], argv[2]
  if word == "help" or word == "--help" or word == "-h" then return true end
  return word ~= nil and (second == "--help" or second == "-h") and spec_of(word) ~= nil
end

--- Runs the command line and returns its exit code. `argv` is the
--- command line, the verb at slot 1.
function Dispatch.main(argv: {string}): integer
  local word = argv[1]
  if word == "--profile" then
    return profiled(argv, Dispatch.main)
  end
  -- Handled as `help eval` before the lean-tool rebuild below, which the recursive call runs itself.
  local second_word = argv[2]
  if word == "-e" and (second_word == "--help" or second_word == "-h") then
    return Dispatch.main({ "help", "eval" })
  end
  -- A lean tool (internal.build.writer's `lean_key`) rebuilds itself before running anything except `--version` or an
  -- editor session handed to it. If the rebuild fails, it still shows help.
  if require("cosmic.store").meta("lean") ~= nil and not require("cmd.cosmic.stale").goes_on(argv) then
    local lean = require("internal.build.reboot").lean_exit(argv)
    if lean ~= nil and not asks_help(argv) then return lean end
  end
  -- Load before `-e` and `-` as well. Both check their chunk like a file, so an error for a withheld global can say
  -- what to use instead.
  load_removed_catalog()
  if word == "-e" then
    -- The one-liner: a checked chunk of Teal, like --standalone with no tree and no staleness.
    return require("cmd.cosmic.eval").run(argv)
  end
  if word == "-" then
    -- A chunk read from standard input, run as `-e` runs one: `echo 'print(1)' | cosmic -`. Read here, not
    -- through cosmic.flags, which `-e` never loads.
    local Fs = require("cosmic.fs")
    if require("cosmic.proc").tty(Fs.stdin.fd) then
      log:complain("- runs standard input as a chunk, and standard input is a terminal: pipe the code in, " ..
          "or give a file; see `cosmic help -e`")
      return 5
    end
    local Stream = require("cosmic.stream")
    local chunk, why = Stream.read_all(Stream.from_fd(Fs.stdin.fd))
    if chunk == nil then
      log:complain("standard input: " .. tostring(why))
      return 5
    end
    local spelled: mut {string} = { "-e", chunk }
    for slot = 2, #argv do
      spelled[#spelled + 1] = argv[slot]
    end
    return require("cmd.cosmic.eval").run(spelled, "stdin")
  end
  if word == "--version" then
    -- Prints which build this is (the digest recorded by its release), with no tree and no staleness check.
    return logger.verdict("--version", require("cmd.cosmic.version").run(argv))
  end
  if word == "--standalone" then
    -- Runs one file against this binary's own standard library, with no tree staging, build, or staleness check (see
    -- internal.build.standalone). bin/zig and bin/vendor use this so a stale core never blocks the tool that rebuilds
    -- it.
    local standalone = require("internal.build.standalone")
    return standalone.run(argv)
  end
  -- A folder that holds a main.tl stands for that file from here on, in every way to run a file. A verb of the same
  -- name comes first: `cosmic build` is the verb, and `cosmic ./build` is the program in build/.
  local main_file = if word ~= nil then require("internal.build.program_folder").main_of(word) else nil end
  if word ~= nil and main_file ~= nil and spec_of(word) == nil then
    local named: mut {string} = { main_file }
    for slot = 2, #argv do
      named[#named + 1] = assert(argv[slot])
    end
    word, argv = main_file, named
  end
  -- COSMIC_STANDALONE=1 runs a file (a first word ending in .tl, which no verb does) like `--standalone`, without
  -- writing a build directory. cosmic.child sets this for policy-controlled runs, where the user may have no writable
  -- build directory.
  if word ~= nil and word:sub(-3) == ".tl" and require("cosmic.env").get("COSMIC_STANDALONE") == "1" then
    local shifted: mut {string} = { "--standalone" }
    for _, given in ipairs(argv) do
      shifted[#shifted + 1] = given
    end
    return require("internal.build.standalone").run(shifted, true)
  end
  if word ~= nil and word:sub(-3) == ".tl" and require("cosmic.env").get("COSMIC_STANDALONE") ~= "0" then
    local code = run_alone(word, argv)
    if code ~= nil then
      return code
    end
  end
  local Env = require("cosmic.env")
  local Flags = require("cosmic.flags")
  local Fs = require("cosmic.fs")
  local String = require("cosmic.string")
  local sys = require("cosmic.sys")
  local verb = if word == nil or word == "-h" or word == "--help" then "help" else word end
  local chosen = spec_of(verb)
  -- A verb normally runs the command line parsed by Flags.dispatch (via its spec's `parsed`). `sandbox`, `bom` and
  -- `todos` parse their own lines. A command line that names a program (`mcp`, `tailscale run`) is parsed again in
  -- full; here only the words before the program are parsed. `-e`, `--standalone` and `--version` stay outside
  -- Flags.dispatch on purpose because they must run when the tree cannot build. They load neither cosmic.flags nor
  -- cmd.cosmic.cli, which internal/build/dispatch_tool_test.tl enforces for `-e`.

  -- Load only this verb's CLI module; [`cmd.cosmic.cli`] loads every verb's.
  local load_command = require("cmd.cosmic.verb_help").commands[verb]
  local command = if chosen ~= nil and load_command ~= nil then load_command() else nil end
  local options: {string: boolean | Flags.Option} = {}
  if chosen ~= nil and command ~= nil and command.spec ~= nil then options = command.spec end
  -- A default subcommand with no typed name (like `fetch`'s `get`) runs when none is named, so its options apply to
  -- the verb.
  local default_sub: string? = nil
  local listed_subs = if command ~= nil then command.subcommands else nil end
  if listed_subs ~= nil then
    for name, sub in pairs(listed_subs) do
      if sub.typed == "" then
        default_sub = name
        if sub.spec ~= nil then options = sub.spec end
      end
    end
  end
  -- The words of a program a verb runs are not the verb's to read.
  local own: {string} = argv
  if chosen ~= nil and chosen.program_slot ~= nil then
    local at = chosen.program_slot(argv)
    if at ~= nil then
      local before: mut {string} = {}
      for slot, given in ipairs(argv) do
        if slot < at then before[#before + 1] = given end
      end
      own = before
    end
  end
  -- True when the verb is typed by name and parsed by Flags.dispatch. `help`, file runs, and verbs spelled as options
  -- parse their own lines.
  local typed_by_name = chosen ~= nil and verb ~= "help" and verb:sub(1, 1) ~= "-"
  local verb_subcommands = if command ~= nil then command.subcommands else nil end
  local asks_sub_help = verb_subcommands ~= nil and own[2] == "help"
  if chosen ~= nil and verb ~= "help" and (asks_sub_help or Flags.asks_help(own, 2, options)) then
    -- `cosmic <verb> --help` is `cosmic help <verb>`, and `cosmic <verb> <sub> --help` and
    -- `cosmic <verb> help <sub>` are `cosmic help <verb> <sub>`.
    local asked = verb
    -- Collects subcommand names after the verb, plus the first word that names none. If the first level has a default
    -- subcommand, an unmatched word belongs to it instead (`cosmic fetch <url> --help`).
    local asked_subs: mut {string} = {}
    local level = verb_subcommands
    local first = if asks_sub_help then 3 else 2 end
    local slot = first
    while level ~= nil do
      local typed = own[slot]
      if typed == nil or typed:sub(1, 1) == "-" then break end
      local found = level[typed]
      if found == nil and slot == first and default_sub ~= nil then break end
      asked_subs[#asked_subs + 1] = typed
      level = if found ~= nil then found.subcommands else nil end
      slot = slot + 1
    end
    typed_by_name = false
    local own_spec = require("cmd.cosmic.help").spec
    verb = "help"
    chosen = {
      name = "help",
      run = function(line: {string}): integer
        return require("cmd.cosmic.help").page(line, asked, asked_subs)
      end,
      bare = own_spec.bare,
      reads = own_spec.reads,
      recheck_on_refusal = false,
      guide = own_spec.guide,
      tests = own_spec.tests,
    }
  end
  if chosen ~= nil and verb ~= "help" and require("cmd.cosmic.verb_list").tree_paths[verb] ~= nil then
    -- A tree verb started below an established tree's root runs at the
    -- root ([`cmd.cosmic.tree_root`]), its paths still read from here.
    local tree_root = require("cmd.cosmic.tree_root")
    local answer = tree_root.move(argv, options, Env.read("HOME"), Env.read("COSMIC_TREE"))
    local moved, refused, note = answer.move, answer.refused, answer.note
    if refused ~= "" then
      log:complain(verb .. ": " .. refused)
      return 2
    end
    if note ~= "" then
      log:complain(verb .. ": " .. note)
    end
    if moved ~= nil then
      local entered, enter_trouble = sys.chdir(moved.root)
      if not entered then
        log:complain(verb .. ": " .. moved.root .. ": " .. enter_trouble)
        return 5
      end
      log:complain(verb .. " runs in " .. moved.root ..
          ", the tree this directory is in;\n  paths below are relative to " .. moved.root)
      argv = moved.argv
      -- No verb that moves to the tree root and uses `parsed` runs a program, so the whole command line belongs to
      -- the verb.
      own = argv
    end
  end
  if chosen ~= nil then
    -- Before the verb's line is read: a stale tool would refuse an option the tree added.
    if chosen.fresh == true then
      local stale = require("cmd.cosmic.stale").exit(argv, chosen.reads == true)
      if stale ~= nil then return stale end
    end
    -- A writing verb that checks the tool as it runs only checks against cosmic's own tree. In a project, check it
    -- against the checkout here ([`reboot.checkout_exit`]). Fresh verbs and read-only verbs do this in
    -- [`reboot.stale_exit`].
    if not chosen.bare and chosen.fresh ~= true and chosen.reads ~= true then
      local here, here_trouble = Fs.absolute(".")
      if here == nil then
        log:complain(verb .. ": " .. tostring(here_trouble))
        return 5
      end
      local stale = require("cmd.cosmic.stale").checkout_exit(argv, here)
      if stale ~= nil then
        return stale
      end
    end
    -- Flags.dispatch reads the verb's line first, as for a program's command. Because of that, every verb refuses a
    -- mistyped option the same way, naming the intended option and its usage. The verb then runs the line
    -- Flags.dispatch read (its spec's `parsed`), or reads the line it was given.
    local code: integer
    local vetted = command ~= nil and typed_by_name and chosen.own_line ~= true
    local refusal, help = "", ""
    local read: verb_spec.Read? = nil
    if command ~= nil and vetted then
      refusal, read, help = require("cmd.cosmic.verb_spec").read(verb, command, own)
    end
    -- Whether a refusal (exit 2) might come from a stale tool rejecting an option the tree added. If so, the tool
    -- rebuilds and runs the command again here.
    local rechecks = not chosen.bare and chosen.fresh ~= true and chosen.recheck_on_refusal ~= false
    local function rebuilt(): integer?
      return require("internal.build.reboot").stale_exit(argv, chosen.reads == true)
    end
    local parsed = chosen.parsed
    if refusal ~= "" then
      -- Check for staleness before reporting the refusal, so only the rebuilt tool decides whether the line is
      -- refused.
      local stale = if rechecks then rebuilt() else nil end
      if stale ~= nil then return stale end
      log:complain(refusal)
      return logger.verdict(verb, 2)
    end
    if help ~= "" then
      -- `help` after a group of subcommands (`cache trim help`): Flags.dispatch already handled it, so there is
      -- nothing to run.
      local bare = require("internal.build.bare")
      return bare.written(bare.complainer(verb, bare.err), bare.out(help .. "\n"))
    end
    if parsed ~= nil and read ~= nil and own == argv then
      -- The verb runs the line Flags.dispatch parsed instead of parsing again. If a program's arguments were trimmed,
      -- `own` is a new table, so the verb parses `argv` itself.
      code = parsed(read)
    else
      code = assert(chosen.run, verb .. " runs its own line, or the one read")(argv)
    end
    if code == 2 and rechecks then
      -- TODO: delay errors a verb reports on a line Flags.dispatch accepted (such as mutually exclusive options)
      -- until this check runs. Otherwise a stale tool prints its refusal before rebuilding, and again if the rebuilt
      -- tool also refuses the line. Waits on a logger that buffers a verb's refusal until main flushes it.
      code = rebuilt() or code
    end
    return logger.verdict(verb, code)
  end
  if verb:sub(1, 1) == "-" then
    local hint = require("cmd.cosmic.verb_list").hints[verb]
    if hint ~= nil then
      log:complain("no such option: " .. verb .. "; " .. hint)
      return 2
    end
    local spelled: mut {string} = { "--help" }
    for option in pairs(require("cmd.cosmic.help").as_option) do
      spelled[#spelled + 1] = option
    end
    log:complain("no such option: " .. verb .. require("cosmic.flags").meant(verb, spelled))
    log:complain("run `cosmic help` to list all commands and options")
    return 2
  end
  local gone = require("cmd.cosmic.verb_list").removed[verb]
  if gone ~= nil then
    local there, _ = Fs.status(verb)
    -- A directory of that name is no file to run.
    if there == nil or not there.exists or there.is_dir then
      log:complain("cosmic " .. verb .. " was removed: " .. gone)
      return 2
    end
  end
  -- A directory with that name is not a runnable file, so it does not hide the hint (for example, `cosmic bench` in a
  -- project with a bench/).
  local hint = require("cmd.cosmic.verb_list").hints[verb]
  if hint ~= nil then
    local there, _ = Fs.status(verb)
    if there == nil or not there.exists or there.is_dir then
      log:complain("no such verb: " .. verb .. "; " .. hint .. "; see `cosmic help`")
      return 2
    end
  end
  -- A word that cannot be a runnable file is reported as a mistyped verb rather than a missing file.
  if not verb:find("/", 1, true) and not String.ends_with(verb, ".tl") then
    local exists_status, _ = Fs.status(verb)
    local exists = exists_status ~= nil and exists_status.exists
    if exists ~= true then
      -- Verbs typed by name: all `cosmic help` pages except those invoked by a file or an option.
      local untyped: {string:boolean} = { run = true, standalone = true, eval = true, version = true }
      local typed: mut {string} = {}
      for _, known in ipairs(require("cmd.cosmic.cli").order) do
        if untyped[known] == nil then typed[#typed + 1] = known end
      end
      local program = program_meant(verb)
      local what = if verb == "" then "an empty word names none" else
        verb .. (if program ~= "" then program else require("cosmic.flags").meant(verb, typed) end) end
      log:complain("no such verb or file: " .. what .. "; see `cosmic help`")
      return 2
    end
  end
  return run(verb, argv)
end

return Dispatch
