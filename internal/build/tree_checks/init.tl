--- The checks over cosmic's whole tree, which no one module's test can
--- make: every type an API names a member of its
--- module, no two doc anchors sharing a name, every
--- reader of the compiler's identity named, every reader of a meta row
--- a key leaves out named in internal/build/meta_keys.tl, every familiar command
--- finding what stands in for it, every shared cache one that `cosmic cache` lists, every docs query a compile advertises
--- resolved, no module that words a failure absent from the error
--- catalog, every exported function used somewhere or naming its
--- caller (`@entry`), every quieted method one a module declares, every member
--- kept to a few files used by those alone, every
--- declaration's requires declared, every public failure a [`cosmic.failure`], every requirement a test module
--- declares promised by a CI leg, every verb's spec listed and
--- readable, no public doc citing the build or carrying a TODO, no
--- test returning early (a skip is [`Test.skip`]), no flag taken by its place, no duration without its unit, every file under ci/testdata
--- type-checking standalone, and every marker holding no more than its line has. Each asks the tree's projection,
--- `cosmic.db`, which holds every module's docs, uses, imports,
--- examples and source.
---
--- A test reads its own module's closure and no more (the rule the
--- suite's `store` declaration is kept to), so these are not tests.
--- `cosmic fix` runs them when it covers all of cosmic's own tree
--- (`cosmic check .`, which CI runs), after building the
--- projection afresh (`projection`), and each line a check returns
--- fails the run. A `cosmic fix` of some paths does not run them, and a
--- tree that does not build fails them all.
---
--- Each check takes the projection and, optionally, what it holds the
--- tree to (the anchors expected, the exemptions, ...), which defaults to the
--- tree's own, so its test can hand it a fixture database and a list of
--- its own.

local type tree_standing = require("internal.build.tree")
local build_paths = require("internal.build.paths")
local work_schema = require("internal.build.work_schema")
local c_functions = require("internal.build.c_functions")
local Ceilings = require("internal.build.ceilings")
local CeilingsBase = require("internal.build.ceilings_base")
local check_memo = require("internal.build.check_memo")
local Clock = require("cosmic.clock")
local docs_checks = require("internal.build.docs_checks")
local Env = require("cosmic.env")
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
  --- What a run of every check of the tree is given ([`tree_checks.whole`]).
  record Whole
    --- The root of cosmic's own tree.
    root: string
    standing: tree_standing.Standing
    --- Whether the run leaves the stale markers for the caller to remove, rather than naming them as findings.
    mends: boolean
    --- When the caller's run began ([`Clock.monotonic_ns`]), which the lines that say how long it has run count from:
    --- the start of the tree checks where not given.
    started?: integer
  end

  --- The lines of checks of the projection already known ([`tree_checks.run`]): those run skips, and what it tells of
  --- each it runs.
  record Held
    --- The lines of each check known, by its name.
    lines: {string: {string}}
    --- Told the lines of each check that ran.
    found: function(name: string, lines: {string})
  end

  --- Why the build of the tree failed.
  record Unbuilt
    why: string
    --- The files it refused, for what they hold or for requiring one that was refused; none where it failed otherwise.
    refused: {string}
  end

  --- What a run of every check of the tree found.
  record Found
    --- Each finding, prefixed with the check's name.
    lines: {string}
    --- The markers no finding needs any more, which `cosmic fix` removes where `mends` was set.
    sink: Ceilings.Sink
    --- Why the tree did not build, where it did not: the projection is then an earlier build's.
    unbuilt?: Unbuilt
  end
end

--- One check of the projection: the name that prefixes each line it finds, and the check over the projection (`on`) and
--- the database of what `cosmic docs` shows (`shown`).
local record Check
  name: string
  run: function(on: Build, shown: Build, given: Given): {string}
end

--- What [`tree_checks.run`] passes each check besides the databases.
local record Given
  help: {string: string}?
end

--- The checks of the projection, slowest first, so the copies' shares are near alike; their lines are printed in this
--- order, whichever process ran each.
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

--- What one copy of [`run`]'s fan holds beyond the process it was forked from, as [`fanout.copies`] counts it: its own
--- connections to the projection and what its checks read of it.
local run_copy_bytes <const> = 256 * 1024 * 1024

--- Every check over the projection `db`, each line one failure,
--- prefixed with the check's name; none when the tree passes them all. `carried` is the database a release binary
--- carries of `db` ([`internal.build.docs_checks`]' `carried`), which the checks of what `cosmic docs` shows read;
--- `db` itself when not given. `help` is what `cosmic help` prints ([`internal.build.help_source`]' `texts`), whose
--- references are checked with the docs'; none when not given. `reopen`, where given, opens `db` and `carried` again
--- for a copy of the process ([`internal.build.compile_fanout`]), which cannot use the process's own connections: the
--- checks then run in copies, each its share, and a copy that does not end well leaves its checks to the process. The
--- lines are the same either way. `held`, where given, is the lines of checks already known, which do not run, and
--- what is told the lines of each check that does.
function tree_checks.run(db: Build, carried?: Build, help?: {string: string},
                         reopen?: function(): Build?, Build?, held?: tree_checks.Held): {string}
  local given: Given = { help = help }
  local found: mut {string: {string}} = {}
  local none: {string: {string}} = {}
  local known = if held ~= nil then held.lines else none end
  -- The checks whose lines are not held, which alone run.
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

--- Whether `path`, a file's path under the root, is a module of the standard library, which the tree's checks hold to
--- what a program carries.
function tree_checks.standard(path: string): boolean
  return tree_build.standard(path)
end

--- Shares the rows of this process's memoed checks with the host's other checkouts ([`internal.build.check_memo`]); returns
--- whether they are shared, and why not where they could not be.
function tree_checks.share_checks(): boolean, string
  return tree_checked.share_checks()
end

--- The running tool's core as a memo whose result turns on what the core does names it in its salt
--- ([`internal.build.tree_checks.checked`]'s [`core_digest`]: its bytes on CI, its declarations elsewhere); nil and why where
--- the tool cannot be read.
function tree_checks.core_digest(): string?, string
  return tree_checked.core_digest()
end

--- Says what the tree checks are doing, as a line of the run's log.
local function tree_say(line: string)
  voice.say("tree checks: " .. line)
end

--- When the run began, in nanoseconds of the monotonic clock, and the part of it running now.
local record TreeTiming
  run_began: integer
  --- The phase of the profile ([`Clock.phase`]) the check running now is.
  step: Clock.Phase
end

--- Says on stderr which part of the tree checks begins and how long they
--- have run, so that a part that takes minutes is not silent.
local function tree_begin(timing: TreeTiming, name: string)
  timing.step:next(name)
  voice.summary("tree checks: " .. name .. ", " .. progress.elapsed(Clock.monotonic_ns() - timing.run_began) .. " in")
end

--- What the CI legs' promises say against the requirements the tree's
--- test modules declare ([`tree_build.promises`], [`tree_build.unrun_as_root`]) and the CI driver's fixtures declare
--- ([`tree_build.fixture_promises`]), and the modules granted
--- the zig cache with no `pinned_zig` ([`tree_build.unguarded_zig`]), the
--- declarations read from `build`, the working database the projection was built from.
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
  local script, script_trouble = Fs.read(root .. "/.github/scripts/root-tests.sh")
  if script == nil then
    return { "tree checks: .github/scripts/root-tests.sh: " .. tostring(script_trouble) }
  end
  for _, line in ipairs(tree_build.unrun_as_root(declared, script)) do
    out[#out + 1] = "promises: " .. line
  end
  local driver, driver_trouble = Fs.read(root .. "/ci/orchestration.tl")
  if driver == nil then
    return { "tree checks: ci/orchestration.tl: " .. tostring(driver_trouble) }
  end
  for _, line in ipairs(tree_build.fixture_promises(fixtures, legs, driver)) do
    out[#out + 1] = "promises: " .. line
  end
  for _, line in ipairs(unguarded) do
    out[#out + 1] = "requirements: " .. line
  end
  return out
end

--- The sealed test modules that name the portable launcher's contract
--- ([`tree_build.sealed_launch`]), over the projection `db`, with the modules `unsealed` names left out.
local function sealed_launch_findings(db: Build, unsealed: {string: boolean}): {string}
  local out: mut {string} = {}
  for _, line in ipairs(tree_build.sealed_launch(db, unsealed)) do
    out[#out + 1] = "sealed launch: " .. line
  end
  return out
end

--- What the markers of the tree at `root` hold that their lines no longer have, and what the files no compile reads hold
--- past their markers ([`internal.build.tree_checks.checked`]), over `working`, the database the projection was built from.
--- Given `only` (files by their path under `root`), of those files alone.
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

--- The examples as shown ([`internal.build.example_checks`]) of the projection `db` of the tree at `root`, each one whose key the
--- build directory's memo holds taken from there; without the memo, or its salt, each is compiled. The salt holds the
--- running core ([`tree_checks.core_digest`]) too, whose carried declarations an example is compiled against, and
--- `library` ([`example_checks.library`]), nil where it could not be read.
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

--- The memo of the build directory of the tree at `root` that holds the lines of each check of the projection `db`,
--- begun, and the salt of its keys; nil where it cannot be had, and each check then runs. A check reads the projection,
--- the database a release binary carries of it, and `help` alone, so its lines are a function of the projection's
--- signature (`meta`'s `projected`, which the writer writes again under no other), `help`, and the code that checks:
--- the running tool's bytecode of this module's import closure and its core ([`check_memo.salt`]), which may be
--- other than the tree's.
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

--- Each check of the tree, over cosmic's own tree at `given.root` and its projection built afresh: what only the whole
--- tree can answer. A finding is the tree's, not a file's. Says on stderr which part runs, and in the run's log the parts
--- that took long.
function tree_checks.whole(given: tree_checks.Whole): tree_checks.Found
  local root = given.root
  local findings: mut {string} = {}
  -- The markers hold the findings. They only fall, and a run that mends removes the stale ones.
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
  -- All that is read of the working database is read here, while the run holds it: opened again later, it may be a file
  -- that another run beside this one, of another tool, has put in its place.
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
  -- Kept on disk while the checks run, for the copies that run them to open too; not made where no check runs.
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
  for _, line in ipairs(tree_ci.ci_requires(root)) do
    findings[#findings + 1] = "ci requires: " .. line
  end
  local marks_began = Clock.monotonic_ns()
  local marks = tree_checked.markers(root, memo)
  for _, line in ipairs(marks.lines) do
    findings[#findings + 1] = "markers: " .. line
  end
  -- The markers only fall: each file's are held to its merge base with main.
  local held = CeilingsBase.check(root, Env.all(), CeilingsBase.live(root), marks.counts)
  for _, line in ipairs(held.lines) do
    findings[#findings + 1] = "ceilings: " .. line
  end
  if held.note ~= "" then
    tree_say("ceilings: " .. held.note .. ", read in " ..
        tostring((Clock.monotonic_ns() - marks_began) // 1000000) .. " ms")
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

--- How long a scratch copy stays unwritten before a run whose pid is gone may remove it: a run in another pid namespace
--- that shares the build directory looks gone, and writes its copy in seconds, moving its time all the while.
local ORPHAN_SECONDS <const> = 60

--- Whether `name`, a scratch copy (`<docs check>.named-<hash>.part.<pid>`, nothing after) in `directory` that
--- [`carried_named`] gave, is a gone run's, killed before it renamed its copy into place, and unwritten for
--- [`ORPHAN_SECONDS`]. Each is a whole copy of the carried docs database. A live run's scratch copy is its own to rename
--- or remove.
local function orphaned(directory: string, name: string, pid_text: string): boolean
  local pid = math.tointeger(tonumber(pid_text))
  if pid == nil or pid == Proc.pid() then return false end
  local gone, _ = Proc.gone(pid)
  if gone ~= true then return false end
  local st, _ = Fs.stat(directory .. "/" .. name)
  return st ~= nil and Clock.now_ns() // 1000000000 - st.mtime > ORPHAN_SECONDS
end

--- Removes the copies beside `docs_check` that no run is to read: each scratch copy [`orphaned`] names and, with
--- `replaced`, each whole copy (`.named-<hash>`, nothing after) but `keep`, which the run that made `keep` has just
--- replaced. A run that only opens `keep` removes no whole copy: a run of another signature beside it may read its own.
--- A database's `-wal` or `-journal` beside it matches neither, and is left.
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

--- The database a release binary carries of the projection `db` at `projection` ([`docs_checks.carried`]), for a run
--- of some paths: kept beside `docs_check` under a name of the projection's signature (its `projected`), so a run of
--- the same projection opens the one an earlier run made rather than carrying it again. A scratch name of its own: a
--- whole run in the same checkout keeps `docs_check` open for its copies. Each is made under a name of this process
--- and renamed into place, so a run beside it never opens one half made, and the one it replaces is removed.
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
  -- A run that wrote the projection after `db` was opened carried what it wrote: kept under this name, a later run of
  -- this signature would open it, so it is used for this run alone.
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

--- The checks of the tree that cost a run of some paths in cosmic's own tree at `root` a few seconds, over the files
--- `named` (each to its path under `root`): the types their API names, the public docs, rendered docs and doc references of those files,
--- what the docs searches find (none of the last four over tests alone),
--- and what their markers hold ([`marker_findings`]).
--- A file outside them, the help, and what only every file can tell wait for a run of the whole tree. With `fresh`, the
--- caller has just built the projection from the tree as it stands (`fresh`), and it is opened as it is. Given a `sink`
--- that mends ([`Ceilings.Sink`]), the stale markers are listed there and not told.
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
  -- Another run beside this one, of another tool, may have put its own file in the place of the one the caller built in:
  -- the tree is then built again, and the markers read while that build holds the file.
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
  -- A tool carries no test and no docs of one ([`internal.build.writer`]'s `carried`), so an edit of tests alone moves none of what these read.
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
      -- The references the files' own docs make; the help's, and a name another file's docs make, wait for the run of
      -- the whole tree.
      for _, line in ipairs(docs_checks.references(carried, nil, nil, nil, paths)) do
        findings[#findings + 1] = "doc references: " .. line
      end
      for _, line in ipairs(docs_checks.rendered(carried, nil, paths)) do
        findings[#findings + 1] = "rendered docs: " .. line
      end
      -- An answer is ranked among every public doc, so an edit of any may move it.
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

--- The errors of the declaration files `named` (each by its path under `root`) of a project at `root` that is not
--- cosmic's own tree, a list of lines for each file that has one ([`tree_checked.project_declarations`]), over the working
--- database its build has just written.
function tree_checks.project_declarations(root: string, named: {string: boolean}): {{string}}
  local working, trouble = Sqlite.open(build_paths.resolve(root).working, { schema = work_schema.Database })
  if working == nil then return { { "reading the declaration files: " .. tostring(trouble) } } end
  local lines = tree_checked.project_declarations(root, working, named)
  local _, _ = working:close()
  return lines
end

return tree_checks
