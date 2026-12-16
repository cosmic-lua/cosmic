--- The build a read-only verb makes so it shows the tree as it
--- stands: `docs` and `uses` read the projection, `cosmic.db`, which only a build
--- writes, so without this an edit is invisible to them until a
--- `cosmic test` or `cosmic fix` builds. It is the build `cosmic test`
--- makes (stage, compile, write the projection), and no more.

local build_paths = require("internal.build.paths")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local clock = require("internal.build.clock")
local importer = require("internal.build.importer")
local refusals = require("internal.build.refusals")
local GrammarMode = require("internal.build.grammar_mode")
local shared_compiles = require("internal.build.shared_compiles")
local tree = require("internal.build.tree")
local work = require("internal.build.work")
local writer = require("internal.build.writer")
local run_stamp = require("internal.build.run_stamp")
local log = require("internal.build.logger").log

local record rebuild
  --- What [`rebuild.stage`] finds of a directory ([`where`]).
  record Where
    --- Whether it is one to build ([`where`]).
    project: boolean
    --- What it is to the running tool ([`tree.standing`]).
    standing: tree.Standing
    --- Its build directory, or nil where it can have none.
    directory: string?
    --- Whether [`rebuild.stage`] staged nothing, another run holding
    --- the working database.
    busy: boolean
    --- The schema [`rebuild.stage`] found the working database of, where
    --- it staged nothing, the file being of another schema than this
    --- tool's ([`work.try_open`]).
    other_schema: string?
    --- Whether [`rebuild.stage`] staged nothing, the check before the verb
    --- not having held the tool to the tree ([`reboot.unchecked`]): what
    --- its code derived could be older code's than the tree's.
    unchecked: boolean
    --- The derive's refusal of the tree, where [`rebuild.stage`] staged nothing for what the sources hold ([`importer.derive`]),
    --- "" otherwise. Not a trouble of the host: that is the stage's second result.
    refused: string
  end
end

--- Whether a build was started with the build directory `directory`,
--- failed or not: it holds the working database, which every build opens
--- before it does anything else ([`work.open`]), or a projection. It
--- looks at nothing but those two files, and nothing outside the build
--- directory. Nil and why where it cannot tell.
function rebuild.started(directory: string): boolean?, string
  local layout = build_paths.under(directory)
  for _, path in ipairs({ layout.working, layout.projection }) do
    local there_status, trouble = Fs.status(path)
    if there_status == nil then return nil, tostring(trouble) end
    local there = there_status.exists
    if there == true then return true, "" end
  end
  return false, ""
end

--- What the directory `root` is to a build: whether it is one to build,
--- whether it is cosmic's own tree, and its build directory. A project
--- is what `cosmic test` builds: cosmic's own tree, or a directory a build
--- has been started in, wherever it was run, failed or not. Every build
--- opens the working database before it does anything else
--- ([`work.open`]), so a build directory holding it, or a projection, is
--- one a build was started in. Anything else is left alone, whatever it
--- holds: a lookup never starts a tree of its own in a directory that has
--- a stray `.tl`, nor below the home directory.
local function where(root: string, carried?: string): rebuild.Where?, string
  local standing, own_trouble = tree.standing(root, carried)
  if standing == nil then return nil, own_trouble end
  local own_tree = standing.own
  local directory, directory_trouble = build_paths.optional(root)
  if directory == nil then
    if directory_trouble ~= "" and not own_tree then return nil, directory_trouble end
    return { project = own_tree, standing = standing, directory = nil, busy = false,
      other_schema = nil, unchecked = false, refused = "" }, ""
  end
  local started, trouble = rebuild.started(directory)
  if started == nil then return nil, trouble end
  return { project = own_tree or started == true, standing = standing, directory = directory, busy = false,
    other_schema = nil, unchecked = false, refused = "" }, ""
end

--- Whether the check before the verb went on in the tree at `root`
--- without holding the tool to it ([`reboot.unchecked`]), so that what
--- this tool's code derives there could be older code's than the tree's.
--- Loaded only here: a stage or a lookup that reaches this is one the
--- check came before.
local function unchecked(root: string): boolean
  return require("internal.build.reboot").unchecked(root)
end

--- The compiler identity a build in this process compiles under: the
--- one the build that made this binary recorded, or "" for one that
--- carries none. A project's rows are keyed by it, and a projection
--- records it as [`compiled_by`] ([`writer.other_code`]).
local function own_compiler(): string
  return Store.meta("compiler") or ""
end

--- The compiler identity that a build records as the projection's [`compiled_by`]
--- ([`writer.other_code`]): the compiler's and the code that reads ([`code_identity.coded`]), so that a
--- projection an older checker wrote is told apart from one this process would write.
function rebuild.compiled_by(): string
  return require("internal.build.code_identity").coded(GrammarMode.tool(own_compiler()))
end

--- Whether `root` looks like a project that has not been built: Teal at
--- its top, or a `cmd/`.
local function looks_unbuilt(root: string): boolean
  local top, _ = Fs.list(root)
  if top == nil then return false end
  for _, name in ipairs(top) do
    if name == "cmd" or String.ends_with(name, ".tl") then return true end
  end
  return false
end

--- `root`'s working database, opened as a build opens it, waiting for
--- another run that holds it, where `wait`; otherwise opened only where
--- no run holds it ([`work.try_open_older`]), with no handle where one does
--- or where it is of a newer schema than this tool's. A wait names `verb` ([`work.waiting_line`]).
local function opened_for(root: string, wait: boolean, verb: string): work.Opening?, string
  if not wait then return work.try_open_older(root) end
  local handle, trouble = work.open(root, nil, verb)
  if handle == nil then return nil, trouble end
  return { handle = handle, other_schema = nil }, ""
end

local last_refused: mut {string} = {}
local last_held = ""
local last_apart = ""

--- The files the last build this process made with [`rebuild.here`] refused, for what they hold or for requiring one
--- that was, by their paths from the project's root: none where it built (but files apart from the tool,
--- [`rebuild.apart`]), or before it ran.
function rebuild.refused(): {string}
  return last_refused
end

--- The refusals of the last build this process made with [`rebuild.here`] and `start` (a build on purpose, `cosmic fix`)
--- in cosmic's own tree, where it refused only files apart from the
--- tool ([`refusals.apart_only`]: a scratch script at the root, another app under `cmd/`), as [`refusals.text`] words
--- them: that build wrote the projection all the same and returned true, its refused files in [`rebuild.refused`]. A
--- caller that named none of them goes on, saying so; "" where the build refused nothing, or other files too.
function rebuild.apart(): string
  return last_apart
end

--- Why the last build this process made with [`rebuild.here`] left the
--- projection as it was though it returned true, so a lookup reads from
--- the last build: another run holding the working database or the rebuild
--- lock, a working database of another schema, or a check of the tool that
--- went on without holding it to the tree ([`reboot.unchecked`]); "" where
--- it wrote one, or where the directory is none to build.
function rebuild.held(): string
  return last_held
end

--- Builds the project at `root` as `cosmic test` does, leaving
--- its projection as the tree stands. It does nothing, returning true,
--- where `root` is not one to build ([`where`]) and `start` is not
--- set, saying so on stderr when it looks like a project no build has
--- been made of. Returns false and why when the build fails, which the
--- caller may say and go on from the last build; where the tree refused it,
--- [`rebuild.refused`] names the files after, and a lookup's why is a phrase
--- naming the first. Only a build with
--- `start` waits for another run that holds the working database: a
--- lookup's does nothing where one does, which builds the same tree, but
--- say so once ([`work.tell_busy`]), and returns true, the caller reading
--- what that run last committed. Nor does a lookup's wait for a run that
--- holds the rebuild lock, a `cosmic test` run above all: it writes no
--- projection under it, says so once ([`rebuild_lock.try_hold`]), and
--- the caller reads the projection that is there. Where the check before
--- the verb went on without holding the tool to the tree
--- ([`reboot.unchecked`]), a lookup's builds nothing, and the caller reads
--- what is there.
local function project(root: string, verb: string, start: boolean, carried?: string): boolean, string
  last_refused = {}
  last_held = ""
  last_apart = ""
  local found, found_trouble = where(root, carried)
  if found == nil then return false, found_trouble end
  if unchecked(root) then
    -- Compiled by code that may be older than the tree's, the rows and
    -- the projection would be keyed and signed as no build of the tree
    -- would make them.
    last_held = "this tool could not be checked against the tree"
    return true, ""
  end
  if not found.project and not start then
    if looks_unbuilt(root) then
      log:complain(verb .. ": note: answering without this directory's modules, which no build has made yet; `cosmic build`, " ..
          "`cosmic test` or `cosmic fix` builds them")
    end
    return true, ""
  end
  local started = Clock.monotonic_ns()
  local opening, open_trouble = opened_for(root, start, verb)
  if opening == nil then return false, open_trouble end
  local handle = opening.handle
  if handle == nil then
    local working = build_paths.resolve(root).working
    local other = opening.other_schema
    if other ~= nil then
      work.tell_other_schema(verb, working, other, root)
      last_held = "the working database is of another schema"
    else
      work.tell_busy(verb, working)
      last_held = "another run holds the working database"
    end
    return true, ""
  end
  local staged, stage_trouble = work.stage(handle, found.standing)
  if staged == nil then
    local _, _ = work.close(handle)
    return false, stage_trouble
  end
  local tool = GrammarMode.tool(own_compiler())
  local projection = build_paths.resolve(root).projection
  -- Nothing a build reads has moved since the last build here that refused nothing: the projection it left is the one
  -- a build would write again ([`internal.build.run_stamp`]), so none is derived, compiled or written.
  local stamp_key = run_stamp.key(handle.db, root, found.standing.own, tool, run_stamp.whole)
  if stamp_key ~= nil and run_stamp.holds(handle.dir, stamp_key, run_stamp.whole, projection) then
    -- Still a build in the tree's history ([`work.record`]): the last passing build's modules, all cached.
    -- Not the plan table: a failed build since may have left it part filled.
    local last, _ = handle.db:one(
      "SELECT compiled + cached FROM builds WHERE verdict = 'PASS' ORDER BY run DESC LIMIT 1")
    local cached = if last ~= nil then last:integer(1) else 0 end
    local recorded, record_why = work.record(handle, clock.elapsed_ms(started), staged, 0, cached, "PASS")
    local closed, close_why = work.close(handle)
    if not recorded then return false, record_why end
    if not closed then return false, close_why end
    return true, ""
  end
  local result, compile_trouble = importer.compile(handle,
    tool, false, shared_compiles.for_build(), nil, start,
    if start then importer.telling() else nil end)
  if result == nil then
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, 0, 0, "FAIL")
    local _, _ = work.close(handle)
    return false, compile_trouble
  end
  -- The new checker goes on past a module it refuses, to name them all; the result is the last build's, with the words of
  -- the refusal, rather than a projection without the modules that were refused.
  local unexpected = result.refused
  for _, line in ipairs(unexpected) do
    local file = line:match("^([^:\n]+)") or line
    last_refused[#last_refused + 1] = file
  end
  -- In cosmic's own tree, files apart from the tool refuse nothing the rest of the tree is made of: the projection is written without them, and
  -- the caller says why they were left out.
  -- Only cosmic's own tree has files apart from its program: a fixture's flat modules at its root are its program. Only a
  -- build on purpose (`cosmic fix`) goes on: a lookup that answered from a projection without them would leave out their
  -- uses unsaid.
  local apart = start and found.standing.own and refusals.apart_only(unexpected, result.refusal_roots)
  if apart then last_apart = refusals.text(unexpected, result.refusal_roots or {}) end
  if #unexpected > 0 and not apart then
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, result.compiled, result.cached, "FAIL")
    local _, _ = work.close(handle)
    if start then return false, refusals.text(unexpected, result.refusal_roots or {}) end
    -- A lookup says it in a line a call, naming the first module with a
    -- refusal of its own: the refusals are for the verbs that build on
    -- purpose, which is where they are shown. Its last build may be none,
    -- where it made the working database again ([`work.try_open_older`]).
    local own = result.own_refused or {}
    local named = assert(unexpected[1])
    if #own > 0 then
      named = own[1] .. (if #own > 1 then " and " .. tostring(#own - 1) .. " more" else "" end)
    end
    -- Short, for a lookup puts it in its summary ([`cmd/cosmic/docs.tl`]'s `stale_note`).
    return false, "the tree does not build: " .. named .. " refused; `cosmic test` shows why"
  end
  -- A lookup's build leaves the projection as it is where another run
  -- holds the rebuild lock, rather than wait for it ([`writer.write_result`]).
  local reader: string? = nil
  if not start then reader = verb end
  local written, write_trouble = writer.write_recorded(handle, projection, result, started, staged, reader)
  -- Keyed again over the plan this build made, the one the next stage finds, and the links the write signed.
  local signed = writer.signed()
  local made_key = if written and not writer.held() and signed.signature ~= "" and #result.left_out == 0 and
      #unexpected == 0 then
    run_stamp.key(handle.db, root, found.standing.own, tool, run_stamp.whole, signed.links) else nil end
  local _, _ = work.close(handle)
  if not written then return false, write_trouble end
  if writer.held() then last_held = "another run holds the rebuild lock" end
  if made_key ~= nil then
    run_stamp.mark(handle.dir, made_key, run_stamp.whole, signed.signature)
  end
  return true, ""
end

--- Stages the project at `root` and derives what a parse finds of each
--- source, as a build does before it compiles ([`work.stage`],
--- [`importer.derive`]), so the working database's `inputs` rows and the
--- `stubs` of their sources are the tree as it stands: no compile, no
--- projection. A directory that is no
--- project ([`where`]) is left alone: nothing is staged, and no
--- build directory is made. A derive that fails leaves the database as
--- it was, stage and all. Where the check before the verb went on
--- without holding the tool to the tree ([`reboot.unchecked`]), nothing
--- is staged, for the life of the process, and what it returns is
--- `unchecked`. Otherwise it waits for no other run: where one holds the
--- database ([`work.try_open`]), nothing is staged, and what it returns
--- is `busy`; where the database is of another schema, nothing is staged
--- and none of it read, and what it returns names that schema. The
--- sources are read by the new checker's syntax tree, in this process.
--- Returns what the directory is, or nil and why it could not be staged. A tree the derive refused is what it is, with
--- `refused` saying why: the database is as it was.
function rebuild.stage(root: string, carried?: string): rebuild.Where?, string
  local found, found_trouble = where(root, carried)
  if found == nil then return nil, found_trouble end
  if not found.project then return found, "" end
  if unchecked(root) then
    return { project = true, standing = found.standing, directory = found.directory,
      busy = false, other_schema = nil, unchecked = true, refused = "" }, ""
  end
  local opening, open_trouble = work.try_open(root)
  if opening == nil then return nil, open_trouble end
  local handle = opening.handle
  if handle == nil then
    local other = opening.other_schema
    return { project = true, standing = found.standing, directory = found.directory,
      busy = other == nil, other_schema = other, unchecked = false, refused = "" }, ""
  end
  local staged, stage_trouble = work.stage(handle, found.standing)
  if staged == nil then
    local _, _ = work.abort(handle)
    return nil, stage_trouble
  end
  local shared = shared_compiles.for_build()
  local outcome: importer.Outcome = { refused = false }
  local parses, derive_trouble = importer.derive(handle, shared, nil, outcome)
  if shared ~= nil then shared.finish() end
  if parses == nil then
    local _, _ = work.abort(handle)
    -- A failure of the host (a database that errors, a directory that cannot be read) is no refusal of the tree.
    if not outcome.refused then return nil, derive_trouble end
    return { project = true, standing = found.standing, directory = found.directory,
      busy = false, other_schema = nil, unchecked = false, refused = derive_trouble }, ""
  end
  local closed, close_trouble = work.close(handle)
  if not closed then return nil, close_trouble end
  return found, ""
end

--- As [`here`] for a lookup of the project's own code, `cosmic uses`, whose answer names nothing until a build has
--- been made: in a directory that looks like a project no build has been made of ([`looks_unbuilt`]), it makes the
--- first, as `cosmic fix` would; anywhere else it does as a lookup's does.
function rebuild.here_built(verb: string): boolean, string
  local at, trouble = Fs.absolute(".")
  if at == nil then return false, tostring(trouble) end
  local found, _ = where(at)
  return project(at, verb, found ~= nil and not found.project and looks_unbuilt(at))
end

--- Builds the project at `root`, the working directory by default, as
--- `project` does, for the verb `verb`, which names itself in what it
--- says: a lookup's, which waits for no other run. With `start`, it
--- builds one no build has been made of yet too, and waits for another
--- run as a build does: `cosmic fix`, which stages and compiles the
--- directory to check it whatever it holds (`internal.build.fix.spill`), so
--- that what its links name is the tree as it stands rather than
--- whatever an earlier `cosmic test` left.
--- @param carried the `built_from` the tool carries, as [`tree.standing`] takes it
function rebuild.here(verb: string, start?: boolean, root?: string, carried?: string): boolean, string
  local at = root
  if at == nil then
    local found, trouble = Fs.absolute(".")
    if found == nil then return false, tostring(trouble) end
    at = found
  end
  return project(at, verb, start == true, carried)
end

return rebuild
