--- Builds the tree for read-only verbs so they show the tree as it stands. `docs` and `uses` read the projection,
--- `cosmic.db`, which only a build writes; without this, an edit is invisible to them until `cosmic test` or
--- `cosmic fix` builds. Runs the same build as `cosmic test` (stage, compile, write the projection), and no more.

local build_paths = require("internal.build.paths")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local clock = require("internal.build.clock")
local importer = require("internal.build.importer")
local refusals = require("internal.build.refusals")
local shared_compiles = require("internal.build.shared_compiles")
local tree = require("internal.build.tree")
local work = require("internal.build.work")
local writer = require("internal.build.writer")
local run_stamp = require("internal.build.run_stamp")
local log = require("internal.build.logger").log

local record rebuild
  --- What [`rebuild.stage`] finds about a directory ([`where`]).
  record Where
    --- True if the directory is a project to build ([`where`]).
    project: boolean
    --- The directory's standing relative to the running tool ([`tree.standing`]).
    standing: tree.Standing
    --- The build directory, or nil if the directory cannot have one.
    directory: string?
    --- True if [`rebuild.stage`] staged nothing because another run holds the working database.
    busy: boolean
    --- The schema of the working database if [`rebuild.stage`] staged nothing because the file has a different schema
    --- than this tool's ([`work.try_open`]).
    other_schema: string?
    --- True if [`rebuild.stage`] staged nothing because the check before the verb did not hold the tool to the tree
    --- ([`reboot.unchecked`]). What this tool's code derives could come from older code than the tree's.
    unchecked: boolean
    --- The refusal message if [`rebuild.stage`] staged nothing because [`importer.derive`] refused the sources, or ""
    --- otherwise. Host errors are returned as the second result of [`rebuild.stage`] instead.
    refused: string
  end
end

--- Returns true if a build was started in `directory`, whether it failed or not: `directory` holds either the working
--- database, which every build opens first ([`work.open`]), or a projection. Checks only those two files and nothing
--- outside `directory`. Returns nil and an error message if it cannot check.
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

--- Returns what `root` is to a build: whether it is a project to build, whether it is cosmic's own tree, and its
--- build directory. A project is what `cosmic test` builds: cosmic's own tree, or a directory where a build has been
--- started, wherever it was run, failed or not. Every build opens the working database before anything else
--- ([`work.open`]), so a build directory holding the working database or a projection has a started build. Anything
--- else is left alone, whatever it holds: a lookup never starts a tree of its own in a directory with a stray `.tl`
--- or below the home directory.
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

--- Returns true if the check before the verb continued in `root` without holding the tool to the tree
--- ([`reboot.unchecked`]), so what this tool's code derives there could come from older code than the tree's. Loaded
--- only here: a stage or lookup that reaches this ran after the check.
local function unchecked(root: string): boolean
  return require("internal.build.reboot").unchecked(root)
end

--- Returns the identity a build in this process uses to key a project's rows and record the projection's
--- [`compiled_by`] ([`writer.other_code`]). This is the identity of the compiling code ([`code_identity.coded`]), so
--- a projection written by an older checker can be told apart from one this process would write.
function rebuild.compiled_by(): string
  return require("internal.build.code_identity").coded()
end

--- Returns true if `root` looks like an unbuilt project: Teal files at its top level or a `cmd/` directory.
local function looks_unbuilt(root: string): boolean
  local top, _ = Fs.list(root)
  if top == nil then return false end
  for _, name in ipairs(top) do
    if name == "cmd" or String.ends_with(name, ".tl") then return true end
  end
  return false
end

--- Opens `root`'s working database as a build does. If `wait` is true, waits for another run that holds it, naming
--- `verb` in the wait message ([`work.waiting_line`]). Otherwise opens it only if no run holds it
--- ([`work.try_open_older`]), returning no handle if another run holds it or if the database has a newer schema than
--- this tool's.
local function opened_for(root: string, wait: boolean, verb: string): work.Opening?, string
  if not wait then return work.try_open_older(root) end
  local handle, trouble = work.open(root, nil, verb)
  if handle == nil then return nil, trouble end
  return { handle = handle, other_schema = nil }, ""
end

local last_refused: mut {string} = {}
local last_held = ""
local last_apart = ""

--- Returns the paths, from the project root, of the files refused by the last [`rebuild.here`] build in this process,
--- either for their own contents or for requiring a refused file. Returns an empty list if the build succeeded
--- (except for files apart from the tool, [`rebuild.apart`]) or before [`rebuild.here`] has run.
function rebuild.refused(): {string}
  return last_refused
end

--- Returns the refusals, formatted by [`refusals.text`], from the last build this process made with [`rebuild.here`]
--- and `start` (a build on purpose, `cosmic fix`) in cosmic's own tree when it refused only files apart from the tool
--- ([`refusals.apart_only`]: a scratch script at the root or another app under `cmd/`). That build still wrote the
--- projection and returned true, with its refused files in [`rebuild.refused`]. A caller that named none of those
--- files goes on and says so. Returns "" if the build refused nothing or also refused other files.
function rebuild.apart(): string
  return last_apart
end

--- Returns why the last [`rebuild.here`] build in this process left the projection unchanged even though it returned
--- true, so a lookup reads from the last build: another run holds the working database or the rebuild lock, the
--- working database has another schema, or the tool check continued without holding the tool to the tree
--- ([`reboot.unchecked`]). Returns "" if the build wrote a projection or if the directory is not a project to build.
function rebuild.held(): string
  return last_held
end

--- Builds the project at `root` as `cosmic test` does, leaving its projection matching the tree. If `root` is not a
--- project to build ([`where`]) and `start` is false, does nothing and returns true, noting this on stderr if `root`
--- looks like an unbuilt project. Returns false and an error message when the build fails, which the caller may
--- report and continue from the last build. If the tree refused the build, [`rebuild.refused`] lists the refused
--- files afterward, and a lookup's error message is a phrase naming the first. Only a build with `start` waits for
--- another run that holds the working database: if another run holds it (building the same tree), a lookup build does
--- nothing except say so once ([`work.tell_busy`]) and returns true; the caller reads what that run last committed. A
--- lookup build also does not wait for a run that holds the rebuild lock (such as `cosmic test`): it writes no
--- projection under the lock, says so once ([`rebuild_lock.try_hold`]), and the caller reads the existing projection.
--- If the check before the verb continued without holding the tool to the tree ([`reboot.unchecked`]), a lookup build
--- builds nothing, and the caller reads the existing projection.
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
      log:complain(verb .. ": note: continuing without this directory's modules, which are not built yet; run `cosmic build`, " ..
          "`cosmic test` or `cosmic fix` to build them")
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
      last_held = "the working database uses another schema"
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
  local tool = rebuild.compiled_by()
  local projection = build_paths.resolve(root).projection
  -- Nothing a build reads has changed since the last build here that refused nothing: the projection it left is what
  -- a build would write again ([`internal.build.run_stamp`]), so nothing is derived, compiled or written.
  local stamp_key = run_stamp.key(handle.db, found.standing.own, tool, run_stamp.whole)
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
  -- The checker continues past a refused module to list them all. The result is the last build's projection with the
  -- refusal text, rather than a projection without the refused modules.
  local unexpected = result.refused
  for _, line in ipairs(unexpected) do
    local file = line:match("^([^:\n]+)") or line
    last_refused[#last_refused + 1] = file
  end
  -- In cosmic's own tree, files apart from the tool cause no refusals in the rest of the tree: the projection is
  -- written without them, and the caller says why they were left out. Only cosmic's own tree has files apart from its
  -- program; a fixture's flat modules at its root are its program. Only a build on purpose (`cosmic fix`) continues:
  -- a lookup reading from a projection without those files would silently omit their uses.
  local apart = start and found.standing.own and refusals.apart_only(unexpected, result.refusal_roots)
  if apart then last_apart = refusals.text(unexpected, result.refusal_roots or {}) end
  if #unexpected > 0 and not apart then
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, result.compiled, result.cached, "FAIL")
    local _, _ = work.close(handle)
    if start then return false, refusals.text(unexpected, result.refusal_roots or {}) end
    -- A lookup reports this in one line per call, naming the first module with a refusal of its own; full refusals
    -- are shown by verbs that build on purpose. There may be no previous build if the working database was recreated
    -- ([`work.try_open_older`]).
    local own = result.own_refused or {}
    local named = assert(unexpected[1])
    if #own > 0 then
      named = own[1] .. (if #own > 1 then " and " .. tostring(#own - 1) .. " more" else "" end)
    end
    -- Keep this short, because a lookup puts it in its summary ([`cmd/cosmic/docs.tl`]'s `stale_note`).
    return false, "the tree does not build: " .. named .. " refused; `cosmic test` shows why"
  end
  -- A lookup's build leaves the projection as it is if another run holds the rebuild lock, rather than waiting for it
  -- ([`writer.write_result`]).
  local reader: string? = nil
  if not start then reader = verb end
  local written, write_trouble = writer.write_recorded(handle, projection, result, started, staged, reader)
  -- Keyed again over the plan this build made, the one the next stage finds, and the links the write signed.
  local signed = writer.signed()
  local made_key = if written and not writer.held() and signed.signature ~= "" and #result.left_out == 0 and
      #unexpected == 0 then
    run_stamp.key_of(tool, run_stamp.whole, signed.rows, signed.links) else nil end
  local _, _ = work.close(handle)
  if not written then return false, write_trouble end
  if writer.held() then last_held = "another run holds the rebuild lock" end
  if made_key ~= nil then
    run_stamp.mark(handle.dir, made_key, run_stamp.whole, signed.signature)
  end
  return true, ""
end

--- Stages the project at `root` and derives what a parse finds in each source, as a build does before compiling
--- ([`work.stage`], [`importer.derive`]), so the working database's `inputs` rows and the `stubs` of their sources
--- match the tree: no compile, no projection. A directory that is not a project ([`where`]) is left alone: nothing is
--- staged and no build directory is created. A failed derive leaves the database as it was, stage and all. If the
--- check before the verb continued without holding the tool to the tree ([`reboot.unchecked`]), nothing is staged for
--- the life of the process, and the returned record has `unchecked` set. Otherwise it does not wait for another run.
--- If another run holds the database ([`work.try_open`]), nothing is staged and `busy` is set. If the database has
--- another schema, nothing is staged or read and the returned record names that schema. The sources are read by the
--- checker's syntax tree in this process. Returns the directory's state, or nil and an error message if it could not
--- be staged. If the derive refuses the tree, returns the record with `refused` set to the reason and leaves the
--- database as it was.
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
    -- A host failure (a database that errors, or a directory that cannot be read) is not a refusal of the tree.
    if not outcome.refused then return nil, derive_trouble end
    return { project = true, standing = found.standing, directory = found.directory,
      busy = false, other_schema = nil, unchecked = false, refused = derive_trouble }, ""
  end
  local closed, close_trouble = work.close(handle)
  if not closed then return nil, close_trouble end
  return found, ""
end

--- Builds the project in the working directory like [`here`], for a lookup of the project's own code (`cosmic uses`)
--- that finds nothing until a build has been made. In a directory that looks like an unbuilt project
--- ([`looks_unbuilt`]), it makes the first build as `cosmic fix` does. Anywhere else, it behaves like a lookup.
function rebuild.here_built(verb: string): boolean, string
  local at, trouble = Fs.absolute(".")
  if at == nil then return false, tostring(trouble) end
  local found, _ = where(at)
  local built, why = project(at, verb, found ~= nil and not found.project and looks_unbuilt(at))
  local directory, _ = build_paths.optional(at)
  if built then return true, "" end
  if directory == nil then return false, why end
  return false, refusals.bounded(why, build_paths.under(directory).findings)
end

--- Builds the project at `root` (defaults to the working directory) via `project`, using `verb` in its messages. By
--- default, it behaves like a lookup and does not wait for another run. When `start` is true, it also builds a
--- project that has not been built yet and waits for another run as a build does. `cosmic fix` uses this mode to
--- stage and compile the directory to check it whatever it holds (`internal.build.fix.spill`), so its links refer to
--- the current tree rather than whatever an earlier `cosmic test` left. `carried` is the `built_from` value the tool
--- carries, as [`tree.standing`] takes it.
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
