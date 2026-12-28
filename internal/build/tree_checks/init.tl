--- Checks over cosmic's whole tree, which no single module's test can run. Each check queries the tree's projection,
--- `cosmic.db`, which holds every module's docs, uses, imports, examples and source.
---
--- The checks verify that:
---
--- - every type an API names is a member of its module
--- - no two doc anchors share a name
--- - every reader of the compiler's identity is named
--- - every reader of a meta row that a key leaves out is named in internal/build/meta_keys.tl
--- - every familiar command finds what stands in for it
--- - every shared cache is listed by `cosmic cache`
--- - every docs query a compile advertises resolves
--- - no module that words a failure is absent from the error catalog
--- - every exported function is used somewhere or names its caller (`@entry`)
--- - every quieted method is declared by a module
--- - every member restricted to a few files is used by those files alone
--- - every declaration's requires are declared
--- - every public failure is a [`cosmic.failure`]
--- - every requirement a test module declares is promised by a CI leg
--- - every verb's spec is listed and readable
--- - no public doc cites the build or carries a TODO
--- - no test returns early (a skip uses [`Test.skip`])
--- - no function takes a positional flag
--- - no duration omits its unit
--- - every file under internal/ci/testdata type-checks standalone
--- - every marker holds no more than its line has
---
--- A test reads only its own module's closure (enforced by the suite's `store` declaration), so these checks are not
--- tests. `cosmic fix` runs them when it covers all of cosmic's own tree (`cosmic check .`, which CI runs), after
--- rebuilding the projection (`projection`). Each line a check returns fails the run. Running `cosmic fix` on
--- specific paths skips these checks, and a tree that does not build fails them all.
---
--- Each check takes the projection and, optionally, the expectations or exemptions to check against (such as expected
--- anchors or exemptions). Those default to the tree's own values, so a test can pass a fixture database and its own
--- list.

local type tree_standing = require("internal.build.tree")
local build_paths = require("internal.build.paths")
local work_schema = require("internal.build.work_schema")
local c_functions = require("internal.build.c_functions")
local Ceilings = require("lang.ceilings")
local check_memo = require("internal.build.check_memo")
local Clock = require("cosmic.clock")
local docs_checks = require("internal.build.docs_checks")
local example_checks = require("internal.build.example_checks")
local fanout = require("internal.build.compile_fanout")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local help_source = require("internal.build.help_source")
local Proc = require("cosmic.proc")
local progress = require("internal.build.progress")
local voice = require("internal.build.fix_voice")
local Sqlite = require("cosmic.sqlite")
local tree_build = require("internal.build.tree_checks.build")
local tree_checked = require("internal.build.tree_checks.checked")
local MarkedFiles = require("internal.build.marked_files")
local tree_ci = require("internal.build.tree_checks.ci")
local tree_declares = require("internal.build.tree_checks.declares")
local tree_docs = require("internal.build.tree_checks.docs")
local tree_durations = require("internal.build.tree_checks.durations")
local tree_failures = require("internal.build.tree_checks.failures")
local tree_flags = require("internal.build.tree_checks.flags")
local tree_readers = require("internal.build.tree_checks.readers")
local tree_scans = require("internal.build.tree_checks.scans")
local build_schema = require("internal.build.schema")
local type Build = build_schema.Build

local record tree_checks
  --- Inputs for running all tree checks ([`tree_checks.whole`]).
  record Whole
    --- The root of cosmic's own tree.
    root: string
    standing: tree_standing.Standing
    --- If true, leaves stale markers for the caller to remove instead of reporting them as findings.
    mends: boolean
    --- When the caller's run began ([`Clock.monotonic_ns`]), used as the start time for elapsed-time log lines.
    --- Defaults to the start of the tree checks.
    started?: integer
  end

  --- Cached results for projection checks ([`tree_checks.run`]). Checks with known results are skipped, and the
  --- callback receives the lines of each check that runs.
  record Held
    --- Known finding lines for each check, keyed by check name.
    lines: {string: {string}}
    --- Called with the name and finding lines of each check that runs.
    found: function(name: string, lines: {string})
  end

  --- Why the build of the tree failed.
  record Unbuilt
    why: string
    --- Files refused by the build because of their contents or because they require a refused file. Empty if the
    --- build failed for another reason.
    refused: {string}
  end

  --- Results from running all tree checks.
  record Found
    --- Each finding, prefixed with the check's name.
    lines: {string}
    --- Stale markers that no finding needs. `cosmic fix` removes them when `mends` is true.
    sink: Ceilings.Sink
    --- Details of the build failure, if the tree did not build. When set, the projection is from an earlier build.
    unbuilt?: Unbuilt
  end
end

--- One projection check: the name that prefixes each finding line, and the function that checks the projection (`on`)
--- and the database of what `cosmic docs` shows (`shown`).
local record Check
  name: string
  run: function(on: Build, shown: Build, given: Given): {string}
end

--- What [`tree_checks.run`] passes each check besides the databases.
local record Given
  help: {string: string}?
end

--- Projection checks, ordered slowest first so worker processes get balanced shares. Finding lines are printed in
--- this order regardless of which process ran each check.
local checks: {Check} = {
  { name = "rendered docs", run = function(_on: Build, shown: Build, _g: Given): {string}
    return docs_checks.rendered(shown)
  end },
  { name = "doc references", run = function(_on: Build, shown: Build, g: Given): {string}
    return docs_checks.references(shown, g.help)
  end },
  { name = "docs searches", run = function(_on: Build, shown: Build, _g: Given): {string}
    return docs_checks.searches(shown)
  end },
  { name = "public docs", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_docs.public_docs(on)
  end },
  { name = "compiler readers", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_readers.meta_readers(on, "compiler")
  end },
  { name = "doc anchors", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_docs.anchors(on)
  end },
  { name = "image_hash readers", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_readers.meta_readers(on, "image_hash")
  end },
  { name = "left-out meta readers", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_readers.left_out_readers(on)
  end },
  { name = "error catalog", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_docs.uncataloged(on)
  end },
  { name = "stand-ins", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_readers.stand_ins(on)
  end },
  { name = "build directory", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_readers.build_directory(on)
  end },
  { name = "unnamed types", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_docs.unnamed_types(on)
  end },
  { name = "docs queries", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_docs.queries(on)
  end },
  { name = "unused exports", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_docs.unused_exports(on)
  end },
  { name = "declarations", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_declares.declarations(on)
  end },
  { name = "worded failures", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_failures.worded(on)
  end },
  { name = "positional flags", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_flags.flags(on)
  end },
  { name = "duration names", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_durations.durations(on)
  end },
  { name = "restricted", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_declares.restricted(on)
  end },
  { name = "library requires", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_declares.library(on)
  end },
  { name = "quieted", run = function(on: Build, _s: Build, _g: Given): {string}
    return tree_declares.quieted(on)
  end },
}

--- Estimated extra memory held by each worker process forked by [`run`], as counted by [`fanout.copies`]: its own
--- connections to the projection and the data its checks read.
local run_copy_bytes <const> = 256 * 1024 * 1024

--- Runs every check over the projection `db` and returns one line per failure, prefixed with the check's name.
--- Returns an empty list when all checks pass.
---
--- `carried` is the database a release binary carries of `db` ([`internal.build.docs_checks`]' `carried`), read by
--- the checks of what `cosmic docs` shows. Defaults to `db`.
---
--- `help` is what `cosmic help` prints ([`internal.build.help_source`]' `texts`), whose references are checked with
--- the docs. Ignored when not given.
---
--- If `reopen` is given, it reopens `db` and `carried` for each forked worker process
--- ([`internal.build.compile_fanout`]), which cannot use the parent's connections. Checks then run across workers,
--- and a worker that fails leaves its checks to the parent process. The returned lines are the same either way.
---
--- If `held` is given, checks already in its cached lines are skipped, and its callback receives the lines of each
--- check that runs.
function tree_checks.run(db: Build, carried?: Build, help?: {string: string},
                         reopen?: function(): Build?, Build?, held?: tree_checks.Held): {string}
  local given: Given = { help = help }
  local found: mut {string: {string}} = {}
  local none: {string: {string}} = {}
  local known = if held ~= nil then held.lines else none end
  -- Checks without cached lines; only these run.
  local due: mut {Check} = {}
  for _, check in ipairs(checks) do
    if known[check.name] == nil then due[#due + 1] = check end
  end
  local copies = if reopen ~= nil and #due > 0 then
    fanout.copies(#due, Proc.cpu_count(), run_copy_bytes, nil, 2) else 0 end
  local dir: string? = nil
  if copies > 0 then
    local made, _ = Fs.mkdtemp("cosmic-tree-checks-")
    dir = made
  end
  if dir ~= nil and reopen ~= nil then
    local ran = fanout.run(copies, function(copy: integer)
      local own, own_docs = reopen()
      local on = assert(own, "the projection does not open again")
      local shown = own_docs or on
      local out: mut {{string}} = {}
      for at = copy, #due, copies do
        local check = assert(due[at], "an index within the list is a check")
        out[#out + 1] = { "C", check.name }
        for _, line in ipairs(check.run(on, shown, given)) do
          out[#out + 1] = { "L", check.name, line }
        end
      end
      assert(Fs.write(dir .. "/" .. tostring(copy), check_memo.encode(out)))
    end)
    for copy = 1, copies do
      if ran.ended[copy] == true then
        local text, _ = Fs.read(dir .. "/" .. tostring(copy))
        local got: mut {string: mut {string}} = {}
        for _, fields in ipairs(check_memo.decode(text or "")) do
          local kind, name, line = fields[1], fields[2], fields[3]
          if kind == "C" and name ~= nil then
            got[name] = {}
          elseif kind == "L" and name ~= nil and line ~= nil then
            local list = got[name]
            if list ~= nil then list[#list + 1] = line end
          end
        end
        for name, lines in pairs(got) do
          found[name] = lines
        end
      end
    end
    local _, _ = Fs.remove_tree(dir)
  end
  local out: mut {string} = {}
  for _, check in ipairs(checks) do
    local name = check.name
    local lines = known[name]
    if lines == nil then
      lines = found[name] or check.run(db, carried or db, given)
      if held ~= nil then held.found(name, lines) end
    end
    for _, line in ipairs(lines) do
      out[#out + 1] = name .. ": " .. line
    end
  end
  return out
end

--- Returns true if `path` (a file path under the root) is a standard library module, which the tree checks hold to
--- what a program carries.
function tree_checks.standard(path: string): boolean
  return tree_build.standard(path)
end

--- Shares this process's memoed check rows with the host's other checkouts ([`internal.build.check_memo`]). Returns
--- true if they are shared, or false and why not if sharing fails.
function tree_checks.share_checks(): boolean, string
  return tree_checked.share_checks()
end

--- Returns a digest of the running tool's core for use in memo salts when a memo's result depends on the core
--- ([`internal.build.tree_checks.checked`]'s [`core_digest`]: its bytes on CI, its declarations elsewhere). Returns
--- nil and an error message if the tool cannot be read.
function tree_checks.core_digest(): string?, string
  return tree_checked.core_digest()
end

--- When the run began, in nanoseconds of the monotonic clock, and the part of it running now.
local record TreeTiming
  run_began: integer
  --- The profile phase ([`Clock.phase`]) for the currently running check.
  step: Clock.Phase
end

--- Logs to stderr which part of the tree checks is starting and the elapsed time, so a part that takes minutes is not
--- silent.
local function tree_begin(timing: TreeTiming, name: string)
  timing.step:next(name)
  voice.summary("tree checks: " .. name .. ", " .. progress.elapsed(Clock.monotonic_ns() - timing.run_began) .. " in")
end

--- Returns findings comparing CI leg promises against requirements declared by test modules ([`tree_build.promises`])
--- and CI driver fixtures ([`tree_build.fixture_promises`]), plus modules granted the zig cache without `pinned_zig`
--- ([`tree_build.unguarded_zig`]). Reads declarations from `build`, the working database the projection was built
--- from.
local function promise_findings(root: string, build: work_schema.Database): {string}
  local modules, declared_trouble = tree_build.requirements(build)
  local fixtures, fixtures_trouble = tree_build.fixture_requirements(build)
  local unguarded, unguarded_trouble = tree_build.unguarded_zig(build)
  if modules == nil then return { "tree checks: " .. declared_trouble } end
  if fixtures == nil then return { "tree checks: " .. fixtures_trouble } end
  if unguarded == nil then return { "tree checks: " .. unguarded_trouble } end
  local declared: mut {string: {string}} = {}
  for module, names in pairs(modules) do
    declared[module] = names
  end
  for key, name in pairs(c_functions.prerequisites()) do
    -- No leg can promise a feature of the processor: the hosts a leg runs
    -- on differ, so a host that has it is held to it, and one that lacks it
    -- is not.
    if name:sub(1, 4) ~= "cpu:" then
      declared["C function " .. key] = { name }
    end
  end
  local legs, legs_trouble = tree_build.legs(root)
  if legs == nil then return { "tree checks: " .. legs_trouble } end
  local out: mut {string} = {}
  for _, line in ipairs(tree_build.promises(declared, legs)) do
    out[#out + 1] = "promises: " .. line
  end
  local driver, driver_trouble = Fs.read(root .. "/internal/ci/orchestration.tl")
  if driver == nil then
    return { "tree checks: internal/ci/orchestration.tl: " .. tostring(driver_trouble) }
  end
  for _, line in ipairs(tree_build.fixture_promises(fixtures, legs, driver)) do
    out[#out + 1] = "promises: " .. line
  end
  for _, line in ipairs(unguarded) do
    out[#out + 1] = "requirements: " .. line
  end
  return out
end

--- Returns findings for sealed test modules in the projection `db` that name the portable launcher's contract
--- ([`tree_build.sealed_launch`]), excluding the modules in `unsealed`.
local function sealed_launch_findings(db: Build, unsealed: {string: boolean}): {string}
  local out: mut {string} = {}
  for _, line in ipairs(tree_build.sealed_launch(db, unsealed)) do
    out[#out + 1] = "sealed launch: " .. line
  end
  return out
end

--- Returns findings for markers in the tree at `root` that hold more than their lines have, and for files not read by
--- any compile that hold more than their markers ([`internal.build.tree_checks.checked`]), using `working` (the
--- database the projection was built from). If `only` is given (file paths under `root`), checks only those files.
local function marker_findings(root: string, working: work_schema.Database, marking?: Ceilings.Marking,
                               only?: {string: boolean}): {string}
  local out: mut {string} = {}
  for _, line in ipairs(tree_checked.compiled(working, marking, only)) do
    out[#out + 1] = "markers: " .. line
  end
  for _, line in ipairs(tree_checked.declarations(root, working, marking, only)) do
    out[#out + 1] = "declaration files: " .. line
  end
  for _, line in ipairs(tree_checked.fixtures(root, working, marking, only)) do
    out[#out + 1] = "testdata: " .. line
  end
  return out
end

--- Returns findings for the shown examples ([`internal.build.example_checks`]) in the projection `db` of the tree at
--- `root`. Results whose key is in the build directory's memo are reused; without the memo or its salt, each example
--- is compiled. The salt includes the running core ([`tree_checks.core_digest`]), whose carried declarations examples
--- compile against, and `library` ([`example_checks.library`]), which is nil if it could not be read.
local function shown_examples(root: string, db: Build, library: string?): {string}
  local paths = build_paths.resolve(root)
  local memo, _ = Sqlite.open(paths.translate_check, { writable = true, synchronous = "normal" })
  local kept: example_checks.Kept? = nil
  local held: Sqlite.Handle? = nil
  if memo ~= nil and library ~= nil then
    local salt, _ = example_checks.salt(db, library)
    local core, _ = tree_checked.core_digest()
    local prepared, _ = check_memo.prepare(memo, "example")
    if salt ~= nil and core ~= nil and prepared then
      held = memo
      kept = example_checks.kept_in(memo, Hash.hex_sha256(salt .. "\0" .. core))
    end
  end
  if kept ~= nil then
    local _ = example_checks.fan(function(): Build?
      local projection, _ = Sqlite.open(paths.projection, { schema = build_schema.Build })
      return projection
    end, root, nil, kept)
  end
  local lines = example_checks.run(db, root, nil, kept)
  if held ~= nil then check_memo.finish(held, "example") end
  if memo ~= nil then
    local _, _ = memo:close()
  end
  return lines
end

--- The kind of [`internal.build.check_memo`] row that holds the lines of one check of the projection ([`tree_checks.run`]).
local RUN <const> = "tree-run"

--- The started memo in the build directory of the tree at `root` that holds the lines of each check of the projection
--- `db`, and the salt of its keys. If the memo is unavailable, [`run_memo`] returns nil and each check runs. A check
--- reads only the projection, the database a release binary carries of it, and `help`, so its lines are a function of
--- the projection's signature (`meta`'s `projected`, which the writer writes again under no other), `help`, and the
--- code that checks. That code is the running tool's bytecode for this module's import closure and its core
--- ([`check_memo.salt`]), which may differ from the tree's.
local record RunMemo
  db: Sqlite.Handle
  salt: string
end
local function run_memo(root: string, db: Build, help?: {string: string}): RunMemo?
  if help == nil then return nil end
  local signed, _ = db:one("SELECT value FROM meta WHERE key = 'projected'")
  local projected = if signed ~= nil then signed:as_text(1) or "" else "" end
  if projected == "" then return nil end
  local code = check_memo.salt(root, { "internal/build/tree_checks/init.tl" }, "tree run 1")
  local verbs: mut {string} = {}
  for verb in pairs(help) do
    verbs[#verbs + 1] = verb
  end
  table.sort(verbs)
  local parts: mut {string} = { code, projected }
  for _, verb in ipairs(verbs) do
    parts[#parts + 1] = verb .. "\0" .. (help[verb] or "")
  end
  local memo, _ = Sqlite.open(build_paths.resolve(root).translate_check, { writable = true })
  if memo == nil then return nil end
  local prepared, _ = check_memo.prepare(memo, RUN)
  if not prepared then
    local _, _ = memo:close()
    return nil
  end
  return { db = memo, salt = Hash.hex_sha256(table.concat(parts, "\0")) }
end

--- Runs all whole-tree checks over cosmic's own tree at `given.root` and a freshly built projection, covering what
--- only the whole tree can answer. Each finding belongs to the tree, not to a file. Reports on stderr which part is
--- running, and logs the parts that took a long time in the run's log.
function tree_checks.whole(given: tree_checks.Whole): tree_checks.Found
  local root = given.root
  local findings: mut {string} = {}
  -- The markers hold the findings. A run that mends removes the stale ones.
  local sink: Ceilings.Sink = { unmarked = {}, stale = {}, mend = given.mends }
  local _whole <close> = Clock.phase("tree checks")
  local step <close> = Clock.phase("tree checks")
  local timing: TreeTiming = { run_began = given.started or Clock.monotonic_ns(),
    step = step }
  tree_begin(timing, "making the projection")
  local marking: Ceilings.Marking = { sink = sink }
  local held_markers: {string} = {}
  local promises: {string} = {}
  local unsealed: {string: boolean} = {}
  local unsealed_trouble = ""
  local library: string? = nil
  -- Everything read from the working database is read here while this run holds it. If opened again later, a
  -- concurrent run of another tool may have replaced the file.
  local refused: mut {string} = {}
  local db, projection_trouble = tree_build.projection(root, given.standing, function(working: work_schema.Database)
    tree_begin(timing, "markers")
    held_markers = marker_findings(root, working, marking)
    promises = promise_findings(root, working)
    local read, trouble = tree_build.unsealed(working)
    if read ~= nil then unsealed = read end
    unsealed_trouble = trouble
    local declared, _ = example_checks.library(working)
    library = declared
  end, refused)
  if db == nil then
    findings[#findings + 1] = "tree checks: " .. projection_trouble
    return { lines = findings, sink = sink, unbuilt = { why = projection_trouble, refused = refused } }
  end
  for _, line in ipairs(held_markers) do
    findings[#findings + 1] = line
  end
  local paths = build_paths.resolve(root)
  local help, help_trouble = help_source.texts()
  if help == nil then
    findings[#findings + 1] = "tree checks: " .. help_trouble
  end
  local kept = run_memo(root, db, help)
  local run_held: tree_checks.Held? = nil
  local all_held = false
  -- Whether the checks have the docs they read.
  local whole = true
  if kept ~= nil then
    local memo = kept.db
    local lines: mut {string: {string}} = {}
    local count = 0
    for _, check in ipairs(checks) do
      local text = check_memo.get(memo, RUN, check_memo.key(kept.salt, RUN, check.name))
      if text ~= nil then
        local said: mut {string} = {}
        -- Each line is kept behind a mark, so that a blank one is a row of its own.
        for _, fields in ipairs(check_memo.decode(text)) do
          said[#said + 1] = (fields[1] or ""):sub(2)
        end
        lines[check.name] = said
        count = count + 1
      end
    end
    all_held = count == #checks
    run_held = { lines = lines, found = function(name: string, found: {string})
      -- What a check says without the docs it reads holds for no other run.
      if not whole then return end
      local rows: mut {{string}} = {}
      for _, line in ipairs(found) do
        rows[#rows + 1] = { "L" .. line }
      end
      check_memo.put(memo, RUN, check_memo.key(kept.salt, RUN, name), check_memo.encode(rows))
    end }
  end
  -- Kept on disk while the checks run so the copies that run them can open it too. Skipped if no check runs.
  local carried: Build? = nil
  if not all_held then
    local made, carried_trouble = docs_checks.carried(paths.projection, paths.docs_check, true)
    if made == nil then
      whole = false
      findings[#findings + 1] = "tree checks: " .. carried_trouble
    end
    carried = made
  end
  tree_begin(timing, "the checks of the projection, docs and examples")
  local function reopen(): Build?, Build?
    local projection, _ = Sqlite.open(paths.projection, { schema = build_schema.Build })
    local shown: Build? = nil
    if carried ~= nil then
      -- A copy that cannot read the carried docs leaves its checks to the process, which can.
      shown = assert(Sqlite.open(paths.docs_check, { schema = build_schema.Build }))
    end
    return projection, shown
  end
  local ran, found = pcall(function(): {string}
    return tree_checks.run(db, carried, help, reopen, run_held)
  end)
  if carried ~= nil then
    local _, _ = carried:close()
  end
  local _, _ = Fs.remove(paths.docs_check)
  if kept ~= nil then
    -- A run that failed keeps only what it found.
    check_memo.finish(kept.db, RUN, not ran)
    local _, _ = kept.db:close()
  end
  if not ran then error(found, 0) end
  for _, line in ipairs(found) do
    findings[#findings + 1] = line
  end
  for _, line in ipairs(shown_examples(root, db, library)) do
    findings[#findings + 1] = "examples as shown: " .. line
  end
  -- What each check of a file's text found is kept in the build directory.
  local memo, _ = Sqlite.open(build_paths.resolve(root).translate_check, { writable = true })
  local core, _ = tree_checked.core_digest()
  local declares = library
  local declared = if declares ~= nil and core ~= nil then declares .. "\0" .. core else nil end
  for _, line in ipairs(tree_scans.run(root, memo, declared)) do
    findings[#findings + 1] = line
  end
  for _, line in ipairs(MarkedFiles.absent(root)) do
    findings[#findings + 1] = "markers: " .. line
  end
  for _, line in ipairs(tree_ci.ci_requires(root)) do
    findings[#findings + 1] = "ci requires: " .. line
  end
  if memo ~= nil then
    local _, _ = memo:close()
  end
  for _, line in ipairs(promises) do
    findings[#findings + 1] = line
  end
  if unsealed_trouble ~= "" then
    findings[#findings + 1] = "tree checks: " .. unsealed_trouble
  else
    for _, line in ipairs(sealed_launch_findings(db, unsealed)) do
      findings[#findings + 1] = line
    end
  end
  local closed, close_trouble = db:close()
  if not closed then
    local said = "tree checks: " .. tostring(close_trouble)
    findings[#findings + 1] = said
  end
  return { lines = findings, sink = sink }
end

--- Seconds a scratch copy must remain unmodified before another run may remove it when its owner's pid is gone. A run
--- in another pid namespace that shares the build directory looks gone, but it writes its copy in seconds and updates
--- the modification time as it writes.
local ORPHAN_SECONDS <const> = 60

--- Returns true if `name`, a scratch copy (`<docs check>.named-<hash>.part.<pid>`, nothing after) in `directory`
--- created by [`carried_named`], belongs to a gone run that was killed before renaming it into place and has gone
--- unmodified for more than [`ORPHAN_SECONDS`]. Each scratch copy is a full copy of the carried docs database. A live
--- run renames or removes its own scratch copy.
local function orphaned(directory: string, name: string, pid_text: string): boolean
  local pid = math.tointeger(tonumber(pid_text))
  if pid == nil or pid == Proc.pid() then return false end
  local gone, _ = Proc.gone(pid)
  if gone ~= true then return false end
  local st, _ = Fs.stat(directory .. "/" .. name)
  return st ~= nil and Clock.now_ns() // 1000000000 - st.mtime > ORPHAN_SECONDS
end

--- Removes copies beside `docs_check` that no run will read: every scratch copy that [`orphaned`] flags and, when
--- `replaced` is true, every whole copy (`.named-<hash>`, nothing after) except `keep`, which the run that made
--- `keep` has just replaced. A run that only opens `keep` removes no whole copy, because a concurrent run with
--- another signature may still read its own. A database's `-wal` or `-journal` file beside it matches neither pattern
--- and is left alone.
local function sweep_named(docs_check: string, keep: string, replaced: boolean)
  local directory, base = Fs.dirname(docs_check), Fs.basename(docs_check)
  local listed, _ = Fs.list(directory)
  for _, entry in ipairs(listed or {}) do
    if entry:sub(1, #base) == base and entry ~= Fs.basename(keep) then
      local rest = entry:sub(#base + 1)
      local pid_text = rest:match("^%.named%-%x+%.part%.(%d+)$")
      local whole = rest:match("^%.named%-%x+$") ~= nil
      if (replaced and whole) or (pid_text ~= nil and orphaned(directory, entry, pid_text)) then
        local _, _ = Fs.remove(directory .. "/" .. entry)
      end
    end
  end
end

--- Returns the database a release binary carries of the projection `db` at `projection` ([`docs_checks.carried`]),
--- for a run over specific paths. The copy is stored beside `docs_check` under a name derived from the projection's
--- `projected` signature, so a later run on the same projection opens the existing copy instead of carrying it again.
--- It uses its own name because a whole-tree run in the same checkout keeps `docs_check` open for its copies. Each
--- new copy is written under a per-process scratch name and renamed into place so a concurrent run never opens a
--- half-written copy, and the replaced copy is removed.
function tree_checks.carried_named(db: Build, projection: string, docs_check: string): Build?, string
  local row, _ = db:one("SELECT value FROM meta WHERE key = 'projected'")
  local signature = if row ~= nil then row:as_text(1) or "" else "" end
  if signature == "" then
    return docs_checks.carried(projection, docs_check .. ".named")
  end
  local name = docs_check .. ".named-" .. Hash.hex_sha256(signature):sub(1, 16)
  local status, _ = Fs.status(name)
  if status ~= nil and status.exists then
    local kept, _ = Sqlite.open(name, { schema = build_schema.Build })
    if kept ~= nil then
      sweep_named(docs_check, name, false)
      return kept, ""
    end
  end
  local scratch = name .. ".part." .. tostring(Proc.pid())
  local made, trouble = docs_checks.carried(projection, scratch, true)
  if made == nil then return nil, trouble end
  -- If another run updated the projection after `db` was opened, the carried copy holds what that run wrote. Keeping
  -- it under this signature's name would hand it to a later run of this signature, so use it for this run alone.
  local now, _ = Sqlite.open(projection)
  local now_row = if now ~= nil then now:one("SELECT value FROM meta WHERE key = 'projected'") else nil end
  if now ~= nil then local _, _ = now:close() end
  if now_row == nil or now_row:as_text(1) ~= signature then
    local _, _ = Fs.remove(scratch)
    return made, ""
  end
  local moved, _ = Fs.rename(scratch, name)
  if not moved then
    local _, _ = Fs.remove(scratch)
    return made, ""
  end
  sweep_named(docs_check, name, true)
  return made, ""
end

--- Runs the tree checks that take a few seconds over the files in `named` (mapped to their paths under `root`) in
--- cosmic's own tree at `root`:
---
--- - the types named in those files' API
--- - their public docs, rendered docs, doc references, and docs search results (all four skipped when `named` has
---   only tests)
--- - what their markers hold ([`marker_findings`])
---
--- Other files, the help, and checks that require every file wait for a whole-tree run. When `fresh` is true, the
--- caller has just built the projection from the current tree, so it is opened as is. Given a `sink` that mends
--- ([`Ceilings.Sink`]), stale markers are listed in `sink` and not reported.
function tree_checks.named(root: string, standing: tree_standing.Standing, named: {string: string},
                           fresh?: boolean, sink?: Ceilings.Sink): {string}
  local findings: mut {string} = {}
  local db: Build? = nil
  local projection_trouble = ""
  local paths: mut {string: boolean} = {}
  for _, path in pairs(named) do
    paths[path] = true
  end
  local held_markers: {string} = {}
  local function read(working: work_schema.Database)
    held_markers = marker_findings(root, working, { sink = sink }, paths)
  end
  -- A concurrent run of another tool may have replaced the file the caller built. In that case, the tree is built
  -- again and the markers are read while that build holds the file.
  local working: work_schema.Database? = nil
  if fresh == true then
    local there, _ = Sqlite.open(build_paths.resolve(root).working, { schema = work_schema.Database })
    working = there
  end
  if working ~= nil then
    read(working)
    local _, _ = working:close()
    local opened, open_trouble = Sqlite.open(build_paths.resolve(root).projection, { schema = build_schema.Build })
    db = opened
    if open_trouble ~= nil then projection_trouble = tostring(open_trouble) end
  else
    db, projection_trouble = tree_build.projection(root, standing, read)
  end
  if db == nil then
    findings[#findings + 1] = "tree checks: " .. projection_trouble
    return findings
  end
  for _, line in ipairs(tree_docs.public_docs(db, nil, paths)) do
    findings[#findings + 1] = "public docs: " .. line
  end
  for _, line in ipairs(tree_docs.unnamed_types(db, paths)) do
    findings[#findings + 1] = "unnamed types: " .. line
  end
  -- A tool carries no tests and no docs of tests ([`internal.build.writer`]'s `carried`), so editing only tests
  -- changes nothing these checks read.
  local tests_alone = true
  for path in pairs(paths) do
    if path:match("_test%.tl$") == nil then tests_alone = false end
  end
  if not tests_alone then
    local built = build_paths.resolve(root)
    local carried, carried_trouble = tree_checks.carried_named(db, built.projection, built.docs_check)
    if carried == nil then
      findings[#findings + 1] = "tree checks: " .. carried_trouble
    else
      -- Checks only references from these files' own docs. References from help text or from another file's docs wait
      -- for a whole-tree run.
      for _, line in ipairs(docs_checks.references(carried, nil, nil, nil, paths)) do
        findings[#findings + 1] = "doc references: " .. line
      end
      for _, line in ipairs(docs_checks.rendered(carried, nil, paths)) do
        findings[#findings + 1] = "rendered docs: " .. line
      end
      -- Each search result is ranked among all public docs, so an edit to any public doc can change it.
      for _, line in ipairs(docs_checks.searches(carried)) do
        findings[#findings + 1] = "docs searches: " .. line
      end
    end
    if carried ~= nil then
      local _, _ = carried:close()
    end
  end
  local _, _ = db:close()
  for _, line in ipairs(held_markers) do
    findings[#findings + 1] = line
  end
  return findings
end

--- Returns the errors in the declaration files `named` (keyed by path under `root`) for a non-cosmic project at
--- `root`, reading the working database its build has just written ([`tree_checked.project_declarations`]). Each file
--- with errors is returned as a list of lines.
function tree_checks.project_declarations(root: string, named: {string: boolean}): {{string}}
  local working, trouble = Sqlite.open(build_paths.resolve(root).working, { schema = work_schema.Database })
  if working == nil then return { { "reading the declaration files: " .. tostring(trouble) } } end
  local lines = tree_checked.project_declarations(root, working, named)
  local _, _ = working:close()
  return lines
end

return tree_checks
