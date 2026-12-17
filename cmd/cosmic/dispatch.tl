--- What the binary's main does with its command line, as a module
--- rather than the main itself, so a test can run a verb in-process
--- ([`cmd.cosmic.invoke`]): [`cmd/cosmic/main.tl`] hands [`Dispatch.main`] every
--- command line but a test's worker's (`cosmic test --worker`) and the
--- sandbox probe's (`cosmic test --sandbox-probe`), which it runs itself,
--- so neither loads anything of this module's. So `cosmic test --worker`
--- here is `test` refusing an option it does not know.
---
--- A bare path runs a file: cosmic builds the tree that file sits in,
--- into that tree's own database, and then requires the module. The
--- database is the only module source at run time, so running a file
--- and building a project are one path.

local exit_status = require("internal.build.exit_status")
local help_source = require("internal.build.help_source")
local logger = require("internal.build.logger")
local type verb_spec = require("cmd.cosmic.verb_spec")
local type flags = require("cosmic.flags")
local type tree_type = require("internal.build.tree")

local log = logger.log

-- Require modules lazily inside what needs them, so a verb's command line
-- loads that verb's module alone ([`verb_list.find`]), and `-e`,
-- `--version` and `--standalone`, which a test's child runs most, load
-- none of what the verbs and their help read (internal/build/dispatch_tool_test.tl
-- holds `-e` to that). Only `cosmic help` of a verb loads its spec, and
-- `cosmic help exit` loads them all.

--- What [`line_refusal`] read of a line Flags.dispatch took.
local record Read
  --- The line's options and words, as the command it chose read them.
  line: flags.Parsed
  --- Whether that command is the verb itself, not one of its subcommands.
  top: boolean
end

--- `command` as [`line_refusal`] hands it over: its options, usage and subcommands, each with a `run` that only
--- keeps the line it is given in `read`; `top` is true for the verb itself.
local function described_only(command: flags.Command, read: mut {Read}, top: boolean): flags.Command
  local given = command.subcommands
  local subcommands: mut {string:flags.Command} = {}
  if given ~= nil then
    for word, sub in pairs(given) do
      subcommands[word] = described_only(sub, read, false)
    end
  end
  -- `typed` stays: a subcommand typed by no word (`fetch`'s `get`) is what a line naming none runs.
  return { spec = command.spec, usage = command.usage, typed = command.typed,
    subcommands = if given ~= nil then subcommands else nil end, run = function(line: flags.Parsed): integer
      read[1] = { line = line, top = top }
      return 0
    end }
end

--- Why Flags.dispatch refuses the line `own` of the verb `verb`, whose options `command` names, or "" and what it
--- read where it takes it: "test: no such option: --jbs; did you mean --jobs?; usage: cosmic test [options]
--- [path...]". Nothing is run: the verb runs the line read after, or reads its own.
local function line_refusal(verb: string, command: flags.Command, own: {string}): string, Read?
  local read: mut {Read} = {}
  local ran, why = require("cosmic.flags").dispatch(own, 1, { [verb] = described_only(command, read, true) },
    "cosmic")
  if ran == nil then return why, nil end
  return "", read[1]
end

--- The tree a file run builds, and why it is that one.
local record Root
  --- The tree's directory, absolute.
  dir: string
  --- Which rule chose it, as a hint names it: the working directory, or the file's own directory.
  chosen: string
  --- The file run, absolute.
  file: string
end

--- The tree a file run builds: the working directory when the file
--- sits under it, so `cosmic cmd/notes/main.tl` from a project's root
--- builds the project as `test` and `build` do and the file reaches
--- the rest of it; the file's own directory otherwise, so a file
--- anywhere else runs on its own.
local function root_of(file: string): Root?, string
  local Fs = require("cosmic.fs")
  local resolved, trouble = Fs.absolute(file)
  if resolved == nil then
    return nil, tostring(trouble)
  end
  local here, _ = Fs.absolute(".")
  if here ~= nil and Fs.within(resolved, here) then
    return { dir = here, chosen = "the working directory, which holds the file", file = resolved }, ""
  end
  return {
    dir = Fs.dirname(resolved),
    chosen = "the file's own directory, since the working directory does not hold the file",
    file = resolved,
  }, ""
end

--- Why a file run of the tree `tree_root` is refused before anything is staged: a tree of `/` would stage the whole
--- file system. Nil for any other tree. Names the rule that chose `/`, and the way out it leaves.
local function refused_root(file: string, tree_root: Root): string?
  if tree_root.dir ~= "/" then return nil end
  local own = tree_root.chosen:find("^the file's own directory") ~= nil
  return file .. ": this run would build the tree of `/`, " .. tree_root.chosen .. ", and cosmic does not build `/`; " ..
    "run the file from its project's root" .. (if own then ", or move it into a directory of its own" else "" end)
end

--- The module a file is, as its path relative to the root says: a
--- directory's `init.tl` is the directory's, as the build's `inputs`
--- view (internal/build/work.tl) names it.
local function module_of(root: string, file: string): string?, string
  local Fs = require("cosmic.fs")
  local String = require("cosmic.string")
  local resolved, trouble = Fs.absolute(file)
  if resolved == nil then
    return nil, tostring(trouble)
  end
  -- A tree of `/` would stage the whole file system, and every path under it starts `//` by `root .. "/"`: a file run
  -- refuses it first, by the rule that chose it ([`refused_root`]).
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
    return nil, file .. " is not a Teal source: cosmic runs files that end in .tl"
  end
  local name = relative:gsub("/init%.tl$", ""):gsub("%.tl$", "")
  return (name:gsub("/", ".")), ""
end

--- `trouble`, the reason a file run's build failed, with a line saying `--standalone` where the file it names is not the
--- file run and the file run requires no module of the project: `--standalone` finds only `cosmic.*` modules, so
--- it is the way to run such a file past a refused file beside it, and no way for one that requires a project module,
--- directly or through another. A file that does not parse gets no hint.
--- @param file the path named on the command line
--- @param name the module of that file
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

--- `trouble`, the reason a file run's build failed, with a line naming the tree the run built and the rule that chose
--- it where the checker found a `require` of a module the tree does not hold (`require_unknown`): a file run from
--- below its project's root, or from outside it, builds a smaller tree, which holds no module the file names from the
--- project's root. The line says only what the run knows; which project the file belongs to, it cannot tell.
local function with_tree_hint(trouble: string, root: Root): string
  if trouble:find("(require_unknown)", 1, true) == nil then
    return trouble
  end
  -- TODO: leave out the checker's "did you mean" of `trouble` where this hint is given, once lang/check/init.tl's
  -- `require_unknown` suggestion can be told the project's root: from a directory above the project it names the
  -- module from the run's tree (`proj.m`), a require that works only from there.
  return trouble .. "\n" .. "cosmic: this run built the tree " .. root.dir .. ", " .. root.chosen ..
    "; a module is named from the tree's root, so if the file belongs to a project elsewhere, run it from that " ..
    "project's root"
end

--- Runs the module `name`, the file `file` of the tree `tree_root`, from the projection `database` a build of the tree
--- wrote, with `argv` as the run's command line, the file at slot 1.
local function run_projected(file: string, argv: {string}, tree_root: Root, name: string, database: string): integer
  local Store = require("cosmic.store")
  -- TODO: attach this run's published projection before its writer releases
  -- the publication lock, once writer exposes a stable-consumption callback:
  -- another successful build can replace the path before this attach.
  --
  -- The projection is the tool's own output of this run, not a file it was handed.
  local attached, attach_trouble = Store.attach(database, { unchecked_bytecode = true })
  if not attached then
    log:complain(tostring(attach_trouble))
    return 1
  end

  local standalone = require("internal.build.standalone")
  -- `arg[0]` is the script, so the table is keyed by position and not a sequence.
  local arguments: mut {integer: string} = {}
  arguments[0] = file
  local slot = 2
  local given = argv[slot]
  while given ~= nil do
    arguments[slot - 1] = given
    slot = slot + 1
    given = argv[slot]
  end
  -- The file's top level, which `require` hands its own name and loader
  -- data as `...`, finds its words in `arg`, as `lua file a b` gives them.
  rawset(_G as {string:any}, "arg", arguments) -- checked: cast_refused, unchecked_binding
  -- What [`Proc.relaunch`] takes as `script`, so the program can start itself again.
  local source_run = require("internal.cosmic.source_run")
  source_run.script = tree_root.file
  -- What [`Assets.default`] reads to serve a program's own `cmd/<name>/static/` from disk, as a built one carries it.
  source_run.main = name
  source_run.projection = database
  local load_module = require("internal.build.load_module")
  local entry = standalone.entry(load_module.load(name))
  if entry ~= nil then
    return exit_status.of(file, entry(arguments))
  end
  return 0
end

--- Runs `file`, the module `name` of the tree `tree_root`, as `run` does where its last good run stands
--- ([`internal.build.run_stamp`]), but without the working database's write lock, which another run holds: the database read
--- without writing ([`work.settled_read`]) stands as the tree does, the tool is as new as cosmic's own tree
--- ([`reboot.settled`]), and the projection that run left is the one a build would write again. Nil where any of
--- that does not hold, or cannot be read: the run then waits for the lock, as ever. The projection is attached as
--- [`run_projected`] attaches it, so a build that publishes another meanwhile is one the locked run meets too.
--- @param standing what the tree is to the running tool ([`tree.standing`])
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
  local key = run_stamp.key(db, root, standing.own, run_stamp.own_tool(), name)
  local _, _ = db:close()
  local database = build_paths.under(dir).projection
  if key == nil or not run_stamp.holds(dir, key, name, database) then return nil end
  return run_projected(file, argv, tree_root, name, database)
end

-- TODO: hold a module of the tree that a run calls as an entry point ([`Declarations.Input.entry`]); the checker holds
-- only a program's cmd/<name>/main.tl and a file run alone so, since any module of a tree may be run.

--- Runs a file. The file is a module: it is required once its tree is
--- built, with its arguments (below) set in the global `arg` before its
--- top level runs, and if what it returns is a function, that function is
--- called with one argument: an array of the arguments after the
--- file's own path on the command line, indexed from 1 like any
--- ordinary Lua array, so `#argv` and `ipairs(argv)` see exactly
--- those and nothing before them. The file's own path is there too,
--- at `argv[0]`, the way C, Lua and every shell give a program its
--- own name -- but nothing ordinary reaches it, since no length or
--- loop starts before 1; a caller that wants its own name reads
--- `argv[0]` directly. A record whose `main` field is a function is
--- called the same way, through that field. What the function returns
--- is the exit code as a built program's is -- see internal/build/exit_status.tl: nil
--- is 0, and anything but a whole number from 0 to 255, or text naming
--- one, exits 2. No function at all is 0.
--- @param file the path named on the command line
--- @param argv the whole command line, `file` at slot 1; the file sees only
---   what follows it, as its own `argv`
local function run(file: string, argv: {string}): integer
  local Clock = require("cosmic.clock")
  local clock = require("internal.build.clock")
  local type importer = require("internal.build.importer")
  local Store = require("cosmic.store")
  local tree = require("internal.build.tree")
  local build_paths = require("internal.build.paths")
  local work = require("internal.build.work")
  local tree_root, trouble = root_of(file)
  if tree_root == nil then
    log:complain(trouble)
    return 1
  end
  local refused = refused_root(file, tree_root)
  if refused ~= nil then
    log:complain(refused)
    return 1
  end
  local root = tree_root.dir
  local name, why = module_of(root, file)
  if name == nil then
    log:complain(why)
    return 1
  end

  local started = Clock.monotonic_ns()
  local standing, standing_trouble = tree.standing(root)
  if standing == nil then
    log:complain(standing_trouble)
    return 1
  end
  -- In a project, a tool older than the checkout it was built from
  -- rebuilds from that checkout and re-enters this command line first
  -- ([`reboot.checkout_exit`]); cosmic's own tree is checked below. A release is built from none.
  if not standing.own and Store.meta("built_from") ~= nil then
    local code = require("internal.build.reboot").checkout_exit(argv, root)
    if code ~= nil then
      return code
    end
  end
  -- Where another run holds the write lock, a module whose last good run stands as the tree does runs without waiting
  -- for it ([`run_unlocked`]).
  local doing = "running " .. file
  local opening, try_trouble = work.try_open(root, doing)
  if opening == nil then
    log:complain(try_trouble)
    return 1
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
      return 1
    end
    held = waited
  end
  local handle = held
  local staged, stage_trouble = work.stage(handle, standing)
  if staged == nil then
    local _, _ = work.close(handle)
    log:complain(stage_trouble)
    return 1
  end

  -- A stale tool refuses, or rebuilds itself or has zig boot the core
  -- and re-enters this command line ([`reboot.guard`]).
  if standing.own then
    local code = require("internal.build.reboot").guard(handle, root, argv)
    if code ~= nil then
      return code
    end
  end

  -- The compiler this binary is, as the build that made it recorded ([`run_stamp.own_tool`]).
  local run_stamp = require("internal.build.run_stamp")
  local tool = run_stamp.own_tool()

  local database = build_paths.under(handle.dir).projection

  -- Nothing the build reads has moved since the last good run of this module: the projection that run left is the
  -- one a build would write again ([`internal.build.run_stamp`]).
  local stamp_key = run_stamp.key(handle.db, root, standing.own, tool, name)
  if stamp_key ~= nil and run_stamp.holds(handle.dir, stamp_key, name, database) then
    local _, _ = work.close(handle)
    return run_projected(file, argv, tree_root, name, database)
  end

  local outcome: importer.Outcome = { refused = false }
  local result, compile_trouble = require("internal.build.importer").compile_for(handle, tool, name,
    require("internal.build.shared_compiles").for_build(), outcome)
  if result == nil then
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, 0, 0, "FAIL")
    local hinted = with_tree_hint(with_standalone_hint(compile_trouble, file, name), tree_root)
    local _, _ = work.close(handle)
    log:complain(require("internal.build.error_render").annotated(hinted, function(named: string): string?
      local text, _ = require("cosmic.fs").read(root .. "/" .. named)
      return text
    end))
    return if outcome.refused then exit_status.uncompiled else 1 end
  end
  local writer = require("internal.build.writer")
  local written, write_trouble = writer.write_recorded(handle, database, result, started, staged)
  -- Keyed again over the plan this build made, the one the next run's stage finds, and the links the write signed
  -- ([`internal.build.run_stamp`]).
  local signed = writer.signed()
  local made_key = if written and signed.signature ~= "" and #result.refused == 0 and #result.left_out == 0 then
    run_stamp.key(handle.db, root, standing.own, tool, name, signed.links) else nil end
  local _, _ = work.close(handle)
  if not written then
    log:complain(write_trouble)
    return 1
  end
  if made_key ~= nil then
    run_stamp.mark(handle.dir, made_key, name, signed.signature)
  end

  -- A file [`importer.compile`] refused (one whose top-level `return`
  -- collides with the tail generated for its tests) is left out of the
  -- database. The file asked for compiled, so this only warns.
  for _, line in ipairs(result.refused) do
    log:complain("warning: " .. line)
  end
  -- A broken file the file run does not reach is left out of the database
  -- too, the run going on without it ([`importer.compile_for`]).
  -- TODO: keep a left-out module's last good rows in the projection, once
  -- the writer can carry a module's rows from the projection it replaces:
  -- until a whole build, `cosmic docs` and `uses` miss it and what requires it.
  for _, line in ipairs(result.left_out) do
    log:complain("warning: " .. line)
  end
  return run_projected(file, argv, tree_root, name, database)
end

--- Runs `file` as `--standalone` does where a tree run of it would build nothing the file needs
--- ([`standalone.runs_alone`]) and the tree is not cosmic's own, whose `cosmic.*` modules are its sources: so it
--- stages nothing and writes no build directory. nil where the file runs in its tree, which then reads, checks and
--- reports it as ever. The run is still a source run of the module the file is: [`Proc.relaunch`] names the file as
--- its `script`, and its top level finds its module's name as its `...`. A tool built from a checkout holds itself
--- to it first, as the tree run does ([`reboot.checkout_exit`]); a release is built from none.
--- @param argv the whole command line, the file at slot 1
local function run_alone(file: string, argv: {string}): integer?
  local Fs = require("cosmic.fs")
  local standalone = require("internal.build.standalone")
  local source, _ = Fs.read(file)
  if source == nil then
    return nil
  end
  local tree_root, _ = root_of(file)
  if tree_root == nil then
    return nil
  end
  local name, _ = module_of(tree_root.dir, file)
  -- Judged by its path from the tree's root, as the tree names its modules, not as it was typed.
  if name == nil or not standalone.runs_alone(tree_root.file:sub(#tree_root.dir + 2), source) then
    return nil
  end
  local standing, _ = require("internal.build.tree").standing(tree_root.dir)
  if standing == nil or standing.own then
    return nil
  end
  if require("cosmic.store").meta("built_from") ~= nil then
    local code = require("internal.build.reboot").checkout_exit(argv, tree_root.dir)
    if code ~= nil then
      return code
    end
  end
  local source_run = require("internal.cosmic.source_run")
  source_run.script = tree_root.file
  source_run.main = name
  local shifted: mut {string} = { "--standalone" }
  for _, given in ipairs(argv) do
    shifted[#shifted + 1] = given
  end
  return standalone.run(shifted, nil, name)
end

--- The spec of the verb a command line's first word names, loading the
--- module of that verb alone, or nil for a word that names none. A bare
--- verb ([`Spec.bare`]) prints no summary, its output being data:
--- cmd/cosmic/json.tl says why.
local function spec_of(word: string): verb_spec.Spec?
  if word == "help" then return require("cmd.cosmic.help").spec end
  local found = require("cmd.cosmic.verb_list").find(word)
  if found ~= nil and found.fresh == true then
    local inner = found.run
    local reads = found.reads == true
    -- A tool older than the tree rebuilds first ([`internal.build.reboot`]).
    found = {
      name = found.name,
      run = function(argv: {string}): integer
        local stale = require("cmd.cosmic.stale").exit(argv, reads)
        if stale ~= nil then
          return stale
        end
        return inner(argv)
      end,
      bare = found.bare,
      fresh = found.fresh,
      reads = found.reads,
      recheck_on_refusal = found.recheck_on_refusal,
      summarizes_failure = found.summarizes_failure,
      takes = found.takes,
      guide = found.guide,
      tests = found.tests,
    }
  end
  return found
end

local record Dispatch
end

help_source.provide(function(): {string: string} return require("cmd.cosmic.help").texts() end)

help_source.provide_verbs(function(): help_source.Verbs
  return require("cmd.cosmic.help").verbs()
end)

--- Loads [`cosmic.removed`], which [`internal.build.removed_fix`] reads from `package.loaded` and requires by no name: the catalog
--- decides only what an error says, so it is no part of the compiler's identity, and this module is outside it. Where the
--- module is not in the store the tool is given, the load fails and no fix is offered.
local function load_removed_catalog()
  local _, _ = pcall(require, "cosmic.removed")
end

--- The flags of earlier releases that were the command line's first word, each with what replaced it. Only the first
--- word is asked: `cosmic test --check-types` is a current flag of a verb.
local RETIRED_FLAGS <const>: {string: string} = {
  ["--make"] = "use `cosmic build` to build a program, or `cosmic test` to run a tree's tests",
  ["--docs"] = "use `cosmic docs`",
  ["--check-types"] = "use `cosmic test`, which checks the tree's types as it builds (`cosmic test --check-types` also " ..
    "checks the values at run time)",
  ["--check-format"] = "use `cosmic fix --check`",
}

--- `cosmic --profile <dir> <command...>`: runs the command with `COSMIC_PROFILE=<dir>`, so each cosmic process
--- of it writes `<dir>/<pid>.prof` (`cosmic help profile`). The core reads the variable as it starts, before any
--- Lua runs, so this process starts the tool again with it set, and exits as that child does (128 plus the signal
--- that ended it); one that has it set already runs the command. 2 for a line it refuses, 1 where it cannot start
--- the child.
--- @param argv the command line, `--profile` at slot 1
--- @param main what runs the command where the variable is set already
local function profiled(argv: {string}, main: function({string}): integer): integer
  local dir = argv[2]
  if dir == nil or dir == "" or dir:sub(1, 1) == "-" or argv[3] == nil then
    log:complain("--profile takes a directory and the command to profile, `cosmic --profile <dir> <file.tl> " ..
        "[args]` or `cosmic --profile <dir> <verb> ...`, not " .. (if dir == nil then "nothing" else dir end) ..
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
  -- Made with its parents, as `cosmic test --profile` makes it: the core makes the last name alone.
  local made, made_trouble = require("cosmic.fs").mkdirs(dir)
  if not made then
    log:complain("--profile: " .. tostring(made_trouble))
    return 1
  end
  local Proc = require("cosmic.proc")
  local relaunch, trouble = Proc.relaunch()
  if relaunch == nil then
    log:complain("--profile: cannot start the tool again: " .. tostring(trouble))
    return 1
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
    return 1
  end
  local code = result.code
  if code ~= nil then return code end
  return 128 + (result.signal or 0)
end

--- Runs the command line and returns its exit code.
--- @param argv the command line, the verb at slot 1
function Dispatch.main(argv: {string}): integer
  local word = argv[1]
  if word == "--profile" then
    return profiled(argv, Dispatch.main)
  end
  -- A lean tool (internal.build.writer's `lean_key`) builds itself again before anything else runs on it.
  if require("cosmic.store").meta("lean") ~= nil then
    local lean = require("internal.build.reboot").lean_exit(argv)
    if lean ~= nil then return lean end
  end
  -- `run`, `eval` and `version` name the pages `cosmic help run`, `help eval` and `help version`, so each word is
  -- taken as its page's short form: `eval` as `-e`, `version` as `--version` and `run <file>` as `<file>`.
  local second_word = argv[2]
  if (word == "run" or word == "eval" or word == "-e") and (second_word == "--help" or second_word == "-h") then
    return Dispatch.main({ "help", if word == "run" then "run" else "eval" end })
  end
  if word == "eval" or word == "version" then
    local spelled: mut {string} = { if word == "eval" then "-e" else "--version" end }
    for slot = 2, #argv do
      spelled[#spelled + 1] = argv[slot]
    end
    argv, word = spelled, spelled[1]
  elseif word == "run" then
    -- Any other word goes on as a file run, whose own messages name a missing file, a Lua file or a directory.
    local file = argv[2]
    if file == nil or file == "help" or (file:sub(1, 1) == "-" and file ~= "--standalone" and file ~= "-") or
        (file ~= "--standalone" and file:sub(-3) ~= ".tl" and spec_of(file) ~= nil) then
      log:complain("run takes a file to run, `cosmic run <file.tl> [args]`, `cosmic run -` for standard input, or `cosmic run --standalone " ..
          "<file.tl>`, not " .. (if file ~= nil then file else "nothing" end) .. "; see `cosmic help run`")
      return 2
    end
    local shifted: mut {string} = {}
    for slot = 2, #argv do
      shifted[#shifted + 1] = argv[slot]
    end
    argv, word = shifted, file
  end
  -- Before `-e` and `-` too, which check their chunk as a file is checked: a withheld global's refusal there says what
  -- to use instead, as a file's does.
  load_removed_catalog()
  if word == "-e" then
    -- The one-liner: a checked chunk of Teal, like --standalone with no tree and no staleness.
    return require("cmd.cosmic.eval").run(argv)
  end
  if word == "-" then
    -- A chunk read from standard input, run as `-e` runs one: `echo 'print(1)' | cosmic -`. Read here, not
    -- through cosmic.flags, which `-e` never loads.
    local Fs = require("cosmic.fs")
    if require("cosmic.proc").is_tty(Fs.stdin) then
      log:complain("- runs standard input as a chunk, and standard input is a terminal: pipe the code in, " ..
          "or give a file; see `cosmic help -e`")
      return 5
    end
    local Stream = require("cosmic.stream")
    local chunk, why = Stream.read_all(Stream.from_fd(Fs.stdin))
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
    -- Which build this is, with no tree and no staleness: the digest
    -- the release that published it records.
    return require("cmd.cosmic.version").run(argv)
  end
  if word == "--standalone" then
    -- One file against this binary's own standard library: no tree is
    -- staged or built and no staleness is checked -- see
    -- internal.build.standalone. What bin/zig and bin/vendor run, so a stale
    -- core never stops the tool that rebuilds it.
    local standalone = require("internal.build.standalone")
    return standalone.run(argv)
  end
  -- COSMIC_STANDALONE=1 runs a file (a first word ending .tl, which no
  -- verb does) as `--standalone` does, writing no build directory: what a
  -- policy's run of this program is given (cosmic.child), whose user may
  -- have no build directory to write.
  if word ~= nil and word:sub(-3) == ".tl" and require("cosmic.env").get("COSMIC_STANDALONE") == "1" then
    local shifted: mut {string} = { "--standalone" }
    for _, given in ipairs(argv) do
      shifted[#shifted + 1] = given
    end
    return require("internal.build.standalone").run(shifted, "this file ran as --standalone, which " ..
        "finds only cosmic.* modules, because COSMIC_STANDALONE=1 (as under `cosmic " ..
        "sandbox`); COSMIC_STANDALONE=0 builds the tree around it, which finds its own")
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
  -- TODO: give every verb the line Flags.dispatch read, as codec, compile, pack and profile take it
  -- (their spec's `parsed`), and delete each verb's own parse of it. Flags.dispatch reads the line of a verb typed
  -- by its name already ([`line_refusal`]), so their refusals are one rule's; until the verbs take what it read, a
  -- line is parsed twice, to the same result. A verb with subcommands needs `parsed` to say which subcommand
  -- the line chose; json reads its raw line for where `--` fell; a tree verb's line is rewritten by its move
  -- after it is read. The verbs keep `run(argv, io?)` for their tests, a parse and their `parsed`. `sql`, which
  -- says more of its usage than one line (a line a subcommand), needs its subcommands in cmd/cosmic/help/sql.tl
  -- first, as `time` has them. A `fresh` verb and `todos` keep reading their own lines whatever is done: they
  -- rebuild a stale tool first.
  -- `-e`, `--standalone` and `--version` stay outside Flags.dispatch on purpose: they load neither cosmic.flags
  -- nor cmd.cosmic.cli (internal/build/dispatch_tool_test.tl holds `-e` to it), being what runs when the tree cannot build.

  -- The verb's own module of cmd.cosmic.cli alone: [`cmd.cosmic.cli`] loads every verb's.
  local entry = require("cmd.cosmic.verb_list").verbs[verb]
  local command = if chosen ~= nil and entry ~= nil then entry.command() else nil end
  local options = if chosen ~= nil and command ~= nil then command.spec or {} else {} end -- checked: literal_needs_type
  -- A subcommand typed by no word (`fetch`'s `get`) runs for a line that names none, so its options are the verb's.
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
  local own = argv
  if chosen ~= nil and chosen.program_slot ~= nil then
    local at = chosen.program_slot(argv)
    if at ~= nil then
      own = {}
      for slot, given in ipairs(argv) do
        if slot < at then own[#own + 1] = given end -- checked: view_written
      end
    end
  end
  -- Whether the verb is typed by its name, and so is a command Flags.dispatch reads the line of: `help`, a file
  -- run and the verbs spelled as options read their own.
  local typed_by_name = chosen ~= nil and verb ~= "help" and verb:sub(1, 1) ~= "-"
  local verb_subcommands = if command ~= nil then command.subcommands else nil end
  local asks_sub_help = verb_subcommands ~= nil and own[2] == "help"
  if chosen ~= nil and verb ~= "help" and (asks_sub_help or Flags.asks_help(own, 2, options)) then
    -- `cosmic <verb> --help` is `cosmic help <verb>`, and `cosmic <verb> <sub> --help` and
    -- `cosmic <verb> help <sub>` are `cosmic help <verb> <sub>`.
    local asked = verb
    -- The words that name subcommands, down from the verb, and the first one that names none. A word no
    -- subcommand is named by is a default subcommand's, where a level has one (`cosmic fetch <url> --help`).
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
      takes = own_spec.takes,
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
      local _, _ = Fs.put(Fs.stderr, "cosmic: " .. verb .. ": " .. note .. "\n")
    end
    if moved ~= nil then
      local entered, enter_trouble = sys.chdir(moved.root)
      if not entered then
        log:complain(verb .. ": " .. moved.root .. ": " .. enter_trouble)
        return 1
      end
      local _, _ = Fs.put(Fs.stderr, "cosmic: " .. verb .. " runs in " .. moved.root ..
          ", the tree this directory is in;\n  paths below are relative to " .. moved.root .. "\n")
      argv = moved.argv
    end
  end
  if chosen ~= nil then
    -- A verb that writes and checks the tool as it goes holds it to
    -- cosmic's own tree alone; in a project it is held to its checkout
    -- here ([`reboot.checkout_exit`]). A fresh verb and one that only
    -- reads make that check in [`reboot.stale_exit`].
    if not chosen.bare and chosen.fresh ~= true and chosen.reads ~= true then
      local here, here_trouble = Fs.absolute(".")
      if here == nil then
        log:complain(verb .. ": " .. tostring(here_trouble))
        return 1
      end
      local stale = require("cmd.cosmic.stale").checkout_exit(argv, here)
      if stale ~= nil then
        return stale
      end
    end
    -- The verb's line is read by Flags.dispatch first, as a program's command is, so every verb refuses a
    -- mistyped option alike, naming the one meant and its usage; the verb then runs the line it read (its spec's `parsed`), or reads the line it was given.
    local code = 2
    local vetted = command ~= nil and typed_by_name and chosen.fresh ~= true and chosen.own_line ~= true
    local refusal = ""
    local read: Read? = nil
    if command ~= nil and vetted then refusal, read = line_refusal(verb, command, own) end
    local parsed = chosen.parsed
    if refusal ~= "" then
      log:complain(refusal)
    elseif parsed ~= nil and read ~= nil and read.top and own == argv then
      -- The verb runs the line Flags.dispatch read, not a parse of its own. A line a tree verb's move rewrote,
      -- or one a program's words were cut from, is a new table, and the verb reads that itself.
      code = parsed(read.line)
    else
      code = chosen.run(argv)
    end
    if code == 2 and not chosen.bare and chosen.fresh ~= true and chosen.recheck_on_refusal ~= false then
      -- A verb may read its command line before it checks the tool is
      -- as new as the tree, and an option the tree added is one a stale
      -- tool refuses: it rebuilds and runs the line again here instead.
      -- TODO: hold the stale tool's usage complaint until this check has
      -- run: a line the rebuilt tool refuses too is complained about
      -- twice, once by each tool, and one it takes still shows the stale
      -- tool's refusal above the rebuild. Each verb would check
      -- staleness before reading its command line, or complain through
      -- a logger that holds usage lines back until main flushes them.
      local stale = require("internal.build.reboot").stale_exit(argv, chosen.reads == true)
      if stale ~= nil then
        code = stale
      end
    end
    return code
  end
  if verb:sub(1, 1) == "-" then
    local retired = RETIRED_FLAGS[verb]
    if retired ~= nil then
      log:complain("cosmic " .. verb .. " was removed: " .. retired)
      return 2
    end
    local spelled: mut {string} = { "--help" }
    for option in pairs(require("cmd.cosmic.help").as_option) do
      spelled[#spelled + 1] = option
    end
    log:complain("no such option: " .. verb .. require("cmd.cosmic.help").meant(verb, spelled))
    log:complain("`cosmic help` is the whole discovery surface")
    return 2
  end
  -- A word that could not be a file to run is a mistyped verb, told as
  -- one rather than as a file that is not there.
  if not verb:find("/", 1, true) and not String.ends_with(verb, ".tl") then
    local exists_status, _ = Fs.status(verb)
    local exists = exists_status ~= nil and exists_status.exists
    if exists ~= true then
      -- The verbs typed by their names: all but `standalone`, which is typed `--standalone` (or
      -- `run --standalone`).
      local untyped: {string:boolean} = { standalone = true }
      local typed: mut {string} = {}
      for _, known in ipairs(require("cmd.cosmic.cli").order) do
        if untyped[known] == nil then typed[#typed + 1] = known end
      end
      log:complain("no such verb or file: " .. verb .. require("cmd.cosmic.help").meant(verb, typed) ..
          "; see `cosmic help`")
      return 2
    end
  end
  return run(verb, argv)
end

return Dispatch
