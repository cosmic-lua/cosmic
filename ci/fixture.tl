local Archive = require("cosmic.archive")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Descriptor = require("ci.descriptor")
local Hash = require("cosmic.hash")
local Project = require("cosmic.project")
local ArtifactRow = require("ci.artifact_row")
local Sqlite = require("cosmic.sqlite")
local Runner = require("ci.runner")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

-- Candidate scripts, applications, and decoder executions normally finish in
-- well under a second. Native decoder compilation opts into its larger bound.
local default_child_timeout_ns <const> = Clock.seconds(120)

--- Where this fixture's children build, once [`Fixture.builds_beneath`]
--- names it; nil until then, for them to build where the environment says.
local record Builds
  mut home?: string
end

local builds: Builds = {}

local record Fixture
  --- The variables of the fixture's own environment that a child it starts has.
  inherited: function(): {string}
  mut figures_variable: string
  figure: function(name: string, line: string): boolean
  figure_lines: function(directory: string): {string}

  record Target
    id: integer
    configuration: integer
    kind: string
    name: string
  end

  record Capture
    out: string
    err: string
  end

  record Outcome
    result: Child.Result
    out: string
    err: string
  end

  --- A manifest entry as the decoder reports it: where its stored bytes lie
  --- and what they hash to, and the core they decode to (the same for a
  --- raw one). `kind` is 1 for a core, 2 for a decoder stub; `codec` 0 raw, 1 zstd.
  record Entry
    target: integer
    configuration: integer
    kind: integer
    codec: integer
    offset: integer
    stored_length: integer
    stored_digest: string
    length: integer
    digest: string
  end

  record Inspection
    prefix_length: integer
    manifest_offset: integer
    manifest_length: integer
    database_offset: integer
    database_length: integer
    entries: {string:Entry}
    entry_count: integer
  end
end

-- Each module of fixtures/ requires `env:` of each variable it reads
-- here, so a plain `cosmic test` in ci/ finds it n/a. One that reads no
-- variable, only what its run placed, requires COSMIC_FIXTURE_PLACED,
-- which the driver sets where it placed a setup's output (`prepare_fixture`).
function Fixture.required(name: string): string
  return (assert(Env.get(name), "fixture environment is missing " .. name))
end

--- The build directory of the project at `root` under COSMIC_BUILD_HOME
--- `home`, which an absolute `home` outside the project always has.
local function beneath(root: string, home: string): string
  local location, trouble = Project.directory(root, { COSMIC_BUILD_HOME = home })
  assert(location, "build directory: " .. trouble)
  assert(location.none == "", location.none)
  return location.directory
end

--- Where the driver placed what a setup made for this fixture to read:
--- the absolute path of `fixtures/<kind>` in the build directory of the
--- project the fixture runs in (ci/orchestration.tl's `place`),
--- which its declaration names as the grant of `o/fixtures/<kind>`, so
--- its key holds what is there. A child of the fixture, in a directory
--- of its own, is given this path. The driver sets COSMIC_BUILD_HOME in
--- its workers, and has the project's build directory beneath it.
function Fixture.placed(kind: string): string
  return beneath(".", Fixture.required("COSMIC_BUILD_HOME")) .. "/fixtures/" .. kind
end

--- Has every child this fixture starts build under `directory`
--- (COSMIC_BUILD_HOME, [`environment_of`]), made 0700 where it is not
--- there yet. A sandboxed fixture whose children build -- a project, a
--- file run -- calls it first: its worker may write its own directory
--- alone, and a driver whose harness hands its workers no
--- COSMIC_BUILD_HOME leaves them the user's cache, which a sandbox does
--- not give.
function Fixture.builds_beneath(directory: string)
  local made, trouble, errno = sys.mkdir(directory, 0x1c0)
  assert(made or errno == sys.EEXIST, directory .. ": " .. tostring(trouble))
  builds.home = (assert(sys.realpath(directory)))
end

--- The build directory of the project at `project` that this fixture's
--- children build in ([`builds_beneath`]).
function Fixture.built(project: string): string
  return beneath(project, (assert(builds.home, "Fixture.built: call Fixture.builds_beneath first")))
end

--- A figure is a number a fixture measures for the job's log to show, not
--- for the test to judge. The orchestration makes a directory for a
--- fixture's figures beside its other diagnostics, names it in the variable
--- [`Fixture.figures_variable`] (COSMIC_FIXTURE_FIGURES), and after the
--- fixture ends, passed or failed, says every line of every
--- `<name>.figure` file in it, each prefixed with the fixture's name
--- (orchestration.tl's `say_figures`). That directory survives a passing
--- run, as the test's own temporary directory does not.
---
--- A worker that a sandbox holds cannot write there: a policy grants private
--- scratch writes, not a write to a host path such as this directory. A
--- fixture that measures does so on a leg that holds no worker in one, as
--- the macOS leg's.
Fixture.figures_variable = "COSMIC_FIXTURE_FIGURES"

--- Writes `line` as the figure `name` (letters, digits and `-`), replacing
--- an earlier one of that name. False, writing nothing, where the fixture
--- was not run by the orchestration, which has no directory to name.
function Fixture.figure(name: string, line: string): boolean
  assert(name:match("^[%w-]+$"), "invalid figure name")
  assert(not line:find("\n", 1, true), "a figure is one line")
  local directory = Env.get(Fixture.figures_variable)
  if directory == nil then return false end
  assert(Fs.write(directory .. "/" .. name .. ".figure", line .. "\n"))
  return true
end

--- The lines of the `.figure` files in `directory`, by file name, in
--- order; none where it is absent. See [`Fixture.figures_variable`].
function Fixture.figure_lines(directory: string): {string}
  local lines: mut {string} = {}
  local listed, _ = Fs.list(directory)
  if listed == nil then return lines end
  local names: mut {string} = {}
  for _, name in ipairs(listed) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    if name:match("%.figure$") then
      for line in assert(Fs.read(directory .. "/" .. name)):gmatch("[^\n]+") do
        lines[#lines + 1] = line
      end
    end
  end
  return lines
end

function Fixture.mkdir(path: string)
  assert(Fs.mkdirs(path))
end

--- Waits until the file at `path` holds something, for `within` nanoseconds at most, and says whether it does. A
--- child writes such a file to say it has started; the wait is one short poll with a bound, in place of a guess at
--- how long the child takes.
function Fixture.appears(path: string, within: integer): boolean
  local deadline = Clock.monotonic_ns() + within
  while true do
    local text, _ = Fs.read(path)
    if text ~= nil and text ~= "" then break end
    if Clock.monotonic_ns() >= deadline then return false end
    assert(Clock.sleep(Clock.ms(2)))
  end
  return true
end

function Fixture.read(path: string): string
  return (assert(Fs.read(path)))
end

function Fixture.small(path: string, limit: integer): string
  local size = assert(Fs.stat(path)).size
  assert(size <= limit, path .. ": expected at most " .. String.counted(limit, "byte") ..
      ", found " .. tostring(size))
  return Fixture.read(path)
end

function Fixture.write(path: string, data: string, mode?: integer)
  assert(Fs.write(path, data, mode))
end

function Fixture.copy(from: string, to: string, mode?: integer)
  Fixture.write(to, Fixture.read(from), mode)
end

--- Copies a whole directory tree to `to`, which must not exist yet, or
--- raises naming `label`.
function Fixture.copy_tree(label: string, from: string, to: string)
  local copied, trouble = Fs.copy_tree(from, to)
  assert(copied, label .. ": " .. tostring(trouble))
end

--- Copies the driver's namespace, `source` or else the `ci/` of the
--- working directory, into `project`, made where it is missing, as a
--- project of its own for a test to run the driver in; returns the
--- path of the copy's driver.tl. A test never runs the driver with the
--- tree's own `ci/` as its project: the tree's run holds its build
--- database while tests run. The copy leaves out the namespace's own
--- tests (its `*_test.tl` files), which the driver never requires: a
--- run of the script builds every module of its project, cold in each
--- test, and those tests are about half of that build. The fixtures
--- and testdata beneath are copied whole: the driver copies and runs
--- them.
function Fixture.driver_project(project: string, source?: string): string
  source = source or (assert(Fs.absolute("ci")))
  local namespace = project .. "/ci"
  assert(Fs.mkdirs(namespace))
  for _, name in ipairs((assert(Fs.list(source)))) do
    local path = source .. "/" .. name
    if name:match("_test%.tl$") == nil or assert(Fs.stat(path)).kind ~= "file" then
      Fixture.copy_tree("driver project", path, namespace .. "/" .. name)
    end
  end
  return namespace .. "/driver.tl"
end

--- The prefix length the runtime fixture in `fixture_dir` recorded. It
--- rejects the whole value if it is anything but digits (and trailing
--- newlines): a loose `%d+` search would silently accept and truncate a
--- malformed value, such as one with extra trailing text.
function Fixture.read_prefix_length(fixture_dir: string): integer
  local text = Fixture.read(fixture_dir .. "/runtime.old.prefix-length")
  local digits = text:match("^(%d+)\n*$")
  return (assert(digits and math.tointeger(tonumber(digits)),
    "invalid prefix length: " .. text))
end

--- How many times `needle` occurs in `text`, without overlapping.
function Fixture.count_occurrences(text: string, needle: string): integer
  local count = 0
  local at = 1
  while true do
    local from = text:find(needle, at, true)
    if from == nil then break end
    count = count + 1
    at = from + #needle
  end
  return count
end

--- Unpacks the tar at `tar` into `destination`, which must not exist
--- yet, and returns it: a copy the fixture may write in, of files the
--- runtime setup packed (ci/runtime_setup.tl's `pack`).
function Fixture.unpack(tar: string, destination: string): string
  assert(not assert(Fs.status(destination)).exists, "unpack destination already exists: " .. destination)
  Fixture.mkdir(destination)
  local written, trouble = Archive.extract(tar, destination)
  assert(written, tar .. ": " .. tostring(trouble))
  return destination
end

--- The runtime setup's copy of test/portable/probe.tl and the modules of
--- the tree it requires (its `tool.tar`), unpacked beneath `work` once:
--- the directory a probe.tl run starts in, where it resolves its
--- `require`s and writes what it builds (its o/).
function Fixture.tool_tree(fixture_dir: string, work: string): string
  local tree = work .. "/tool-tree"
  if assert(Fs.status(tree)).exists then return tree end
  return Fixture.unpack(fixture_dir .. "/tool.tar", tree)
end

--- A fresh tree at `tree`, which must not exist yet: a copy of the
--- candidate's tracked source, which the driver unpacks from its
--- `git archive` (COSMIC_FIXTURE_SOURCE, ci/orchestration.tl's
--- `phase_fixtures`), the tree the product was booted from.
function Fixture.source_tree(tree: string)
  local copied, trouble = Fs.copy_tree(Fixture.required("COSMIC_FIXTURE_SOURCE"), tree)
  assert(copied, "source tree: " .. tostring(trouble))
end

--- Removes the test modules (`*_test.tl`) of the tree at `tree`, a copy ([`source_tree`]), but for those `kept` names
--- by their paths from its root. The tool carries no test, yet a rebuild compiles every module of its tree, and over
--- half of them are tests: a case that checks the tool a rebuild writes needs none of them. What the tool holds is the
--- same without them, which ci/fixtures/fixed_point_test.tl's comparison with the booted tool shows.
function Fixture.leave_out_tests(tree: string, kept?: {string})
  local keep: mut {string:boolean} = {}
  for _, path in ipairs(kept or {}) do
    assert(assert(Fs.status(tree .. "/" .. path)).exists, "no such test in the source tree: " .. path)
    keep[path] = true
  end
  local removed = 0
  for _, path in ipairs((assert(Fs.walk(tree)))) do
    if path:match("_test%.tl$") ~= nil and keep[path] ~= true then
      assert(Fs.remove(tree .. "/" .. path))
      removed = removed + 1
    end
  end
  assert(removed > 0, "the source tree holds no test to leave out")
end

--- The `meta` rows of the database `path` carries, by key.
function Fixture.meta(path: string, scratch: string): {string:string}
  return ArtifactRow.meta(Fixture.read(path), scratch)
end

--- `source`'s bytes with the database's `built_from` row removed
--- ([`ArtifactRow.with`]): what a tool is but for the tree it was built from.
function Fixture.stripped(source: string, scratch: string): string
  return ArtifactRow.with(Fixture.read(source), scratch, nil)
end

--- An artifact of the shape [`ArtifactRow`] reads, for a test that has no tool to hand: a head, a database with a
--- `meta` table holding `boot_hash` (`boot`, "kept" by default) and, where given, `built_from`, and the trailer that
--- locates them. `scratch` is a path to write the database at first.
function Fixture.synthetic(scratch: string, built_from: string?, boot?: string): string
  local db = assert(Sqlite.open(scratch, { writable = true }))
  assert(db:run("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID"))
  assert(db:run("INSERT INTO meta (key, value) VALUES ('boot_hash', ?1)", { { text = boot or "kept" } }))
  if built_from ~= nil then
    assert(db:run("INSERT INTO meta (key, value) VALUES ('built_from', ?1)", { { text = built_from } }))
  end
  assert(db:close())
  local head = "the launcher and the manifest"
  local database = Fixture.read(scratch)
  assert(Fs.remove(scratch))
  local trailer = "CosmicT1" .. string.pack(">I4I4I8I8I8I8", 2, 48, 3, 4, #head, #database)
  return head .. database .. trailer
end

--- Writes `source`, an artifact, to `destination` as a tool built from the tree at `built_from`, or from none where
--- that is nil ([`ArtifactRow.with`]). A fixture that puts a tool in a copy of the tree it was booted from says by
--- this which tree the tool is built from, as a boot or a rebuild does.
function Fixture.retargeted(source: string, destination: string, built_from: string?, mode?: integer)
  Fixture.write(destination, ArtifactRow.with(Fixture.read(source), destination .. ".retarget.db", built_from), mode)
end

function Fixture.hash(path: string): string
  return Hash.hex_sha256(Fixture.read(path))
end

--- The variables a fixture's child inherits from the fixture's own
--- environment, and no others: every one that a child the fixtures start
--- reads, on every leg. A module that declares `env` for an unsandboxed
--- fixture (ci/fixtures/*_test.tl) names each of these beside the
--- COSMIC_FIXTURE_* it requires, and ci/orchestration_test.tl
--- holds it to that, so the declaration is the truth.
---
--- - PATH, HOME, XDG_CACHE_HOME and TMPDIR: the shell scripts bin/zig,
---   bin/cosmic-bootstrap and the portable launcher, which find their
---   tools and the cores', bootstrap and zig caches by them, and the
---   core's own temporary directory.
--- - COSMIC_PORTABLE_CACHE, COSMIC_VERDICT_CACHE, COSMIC_AUTO_BOOT,
---   COSMIC_TEST_SANDBOX and COSMIC_TEST_HELD: what a
---   process of the program running the tests reads to run at all
---   (cosmic/test.tl's `runtime_environment`).
--- - COSMIC_BUILD_HOME: the generated-directory base, shared by a child
---   and the driver resolving its products.
--- - COSMIC_BOOTSTRAP: the cosmic bin/zig runs internal/build/zig.tl on, where a
---   run names one (AGENTS.md's Bootstrap).
--- - COSMIC_ZIG, COSMIC_ZIG_CACHE and COSMIC_ZIG_GLOBAL_CACHE: the zig
---   internal/build/zig.tl runs and where it keeps its caches, which CI restores
---   (the driver sets the project cache, cosmic-driver.sh the global).
--- - ZIG_LIB_DIR, ZIG_GLOBAL_CACHE_DIR and ZIG_LOCAL_CACHE_DIR: zig's own,
---   which internal/build/zig.tl leaves as the caller names them.
--- - SDKROOT, DEVELOPER_DIR, TOOLCHAINS and MACOSX_DEPLOYMENT_TARGET: where
---   zig and the system's toolchain shims (xcrun) find macOS's SDK, the
---   toolchain xcrun takes a tool from, and the target zig builds for there.
---   Unset on the Linux legs. HOMEBREW_PREFIX, which zig reads too, is left
---   out: no build here takes a library of Homebrew's.
--- - COSMIC_TEST_TIMEOUT: the deadline the driver gives a fixture's
---   tests (orchestration.tl's `fixture_test`), which the nested
---   `cosmic test` runs in self_rebuild_test inherit, since a rebuild
---   there exceeds the runner's 10 s default.
--- - FUZZ_ITERS: 0 on every operation (orchestration.tl's `environment`),
---   so a nested run draws no fuzz inputs.
--- - COSMIC_BOOTSTRAP_ATTEMPTS, COSMIC_BOOTSTRAP_VERIFY, SSL_CERT_FILE,
---   SSL_CERT_DIR, CURL_CA_BUNDLE and the proxy variables (HTTPS_PROXY,
---   HTTP_PROXY, NO_PROXY, ALL_PROXY, and their lower-case forms): how
---   a cold cache fetches. bin/cosmic-bootstrap's curl or wget read
---   them, core/trust.c reads SSL_CERT_FILE, and internal/build/c/init.tl's
---   `passed` names the same set for the C compiles.
local INHERITED <const>: {string} = {
  "PATH", "HOME", "XDG_CACHE_HOME", "TMPDIR",
  "COSMIC_PORTABLE_CACHE", "COSMIC_VERDICT_CACHE", "COSMIC_AUTO_BOOT",
  "COSMIC_TEST_SANDBOX", "COSMIC_TEST_HELD",
  "COSMIC_BOOTSTRAP", "COSMIC_BUILD_HOME",
  "COSMIC_ZIG", "COSMIC_ZIG_CACHE", "COSMIC_ZIG_GLOBAL_CACHE",
  "ZIG_LIB_DIR", "ZIG_GLOBAL_CACHE_DIR", "ZIG_LOCAL_CACHE_DIR",
  "SDKROOT", "DEVELOPER_DIR", "TOOLCHAINS", "MACOSX_DEPLOYMENT_TARGET",
  "COSMIC_TEST_TIMEOUT", "FUZZ_ITERS",
  "COSMIC_BOOTSTRAP_ATTEMPTS", "COSMIC_BOOTSTRAP_VERIFY",
  "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE",
  "ALL_PROXY", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY",
  "all_proxy", "https_proxy", "http_proxy", "no_proxy",
}

function Fixture.inherited(): {string}
  return INHERITED
end

--- The environment for a child a fixture starts, with `extra` set over
--- it: of `base`, the fixture's own (`environment` makes it of that),
--- the variables of [`inherited`] it has, and nothing else. A copy,
--- which `base` keeps nothing of. The child
--- shares no compiles or parses (COSMIC_BUILD_CACHE=0) unless `extra`
--- says otherwise. The
--- fixture's own run shares one file with the leg's other fixtures ([`ci.orchestration.fixture`]), but a tree a child builds (a
--- fresh checkout's boot, the product rebuilding itself) is what a
--- fixture checks compiles, and work another child or fixture left in
--- that file would stand in for it (fixed_point_test's compiler cases'
--- settles, self_rebuild_test's docs verb). A case that checks a rebuild's
--- way and not its compile names a file of its own (self_rebuild_test's
--- and fixed_point_test's `seeded_compiles`).
---
--- Nor does a `cosmic test` the child runs sandbox its workers
--- (COSMIC_TEST_SANDBOX=0): what a fixture asserts of such a run is its
--- tally, not its sandbox, and a fixture's own worker is sandboxed
--- ([`ci.orchestration.fixture`]), which a sandbox of the child's would nest
--- in only as deep as the host allows. So it means the same on every
--- host, as doc/testing.md asks of a test's own `cosmic test`.
function Fixture.environment_of(base: {string:string},
                                extra?: {string:string}): {string:string}
  local environment: mut {string:string} = {}
  for _, name in ipairs(INHERITED) do
    local inherited = base[name]
    if inherited ~= nil then environment[name] = inherited end
  end
  local home = builds.home
  if home ~= nil then environment["COSMIC_BUILD_HOME"] = home end
  environment["COSMIC_BUILD_CACHE"] = "0"
  environment["COSMIC_TEST_SANDBOX"] = "0"
  if extra then
    for name, value in pairs(extra) do
      environment[name] = value
    end
  end
  return environment
end

--- [`environment_of`] the fixture's own environment.
function Fixture.environment(extra?: {string:string}): {string:string}
  return Fixture.environment_of(Env.all(), extra)
end

--- What a read run under `pcall` took.
local record Taken
  mut text?: string
  mut trouble?: string
end

local function preview(path: string): string
  local fd = assert(Descriptor.open_read(path))
  local taken: Taken = {}
  local called, raised = pcall(function()
    local text, trouble = Fs.take(fd, 8192)
    taken.text = text
    if text == nil then taken.trouble = tostring(trouble) end
  end)
  local closed, close_trouble = Fs.close(fd)
  if not called then error(raised) end
  assert(closed, tostring(close_trouble))
  return (assert(taken.text, taken.trouble))
end

function Fixture.call_with_environment(label: string, argv: {string},
                                       directory: string, diagnostics: string, environment: {string:string},
                                       timeout_ns?: integer, input?: string,
                                       fds?: {integer:integer}): Fixture.Outcome
  Fixture.mkdir(diagnostics)
  local out = diagnostics .. "/" .. label .. ".out"
  local err = diagnostics .. "/" .. label .. ".err"
  local outcome = Runner.execute({ argv = argv, cwd = directory,
    env = environment, timeout_ns = timeout_ns or default_child_timeout_ns,
    input = input, output = out, error = err, fds = fds, sample = diagnostics .. "/" .. label .. ".sample" })
  local finished = outcome.result
  if not finished then
    error(label .. ": could not start: " .. tostring(outcome.trouble) ..
        "; stdout=" .. out .. "; stderr=" .. err)
  end
  local remains = finished.remains
  assert(Fs.put(Fs.stderr, "fixture: " .. label .. ": DONE (" ..
      tostring(outcome.elapsed_ns // 1000000) .. " ms; code=" ..
      tostring(finished.code) .. "; signal=" .. tostring(finished.signal) ..
      "; timed_out=" .. tostring(finished.timed_out) ..
      (if remains ~= nil then "; remains=" .. remains else "" end) .. ")\n"))
  return { result = finished, out = out, err = err }
end

--- [`call_with_environment`] with each file of `paths` open for reading on
--- the descriptor it is keyed by, in the child only.
--- The outcome of a call run under `pcall`.
local record Done
  mut outcome?: Fixture.Outcome
end

function Fixture.call_with_descriptors(label: string, argv: {string},
                                       directory: string, diagnostics: string, environment: {string:string},
                                       paths: {integer:string}): Fixture.Outcome
  local fds: mut {integer:integer} = {}
  local done: Done = {}
  local called, raised = pcall(function()
    for number, path in pairs(paths) do
      fds[number] = assert(Descriptor.open_read(path))
    end
    done.outcome = Fixture.call_with_environment(label, argv, directory, diagnostics,
      environment, nil, nil, fds)
  end)
  for _, fd in pairs(fds) do
    local _, _ = Fs.close(fd)
  end
  if not called then error(raised) end
  return (assert(done.outcome, label .. ": no outcome"))
end

function Fixture.call(label: string, argv: {string}, directory: string,
                      diagnostics: string, extra?: {string:string}, timeout_ns?: integer,
                      input?: string): Fixture.Outcome
  return Fixture.call_with_environment(label, argv, directory, diagnostics,
    Fixture.environment(extra), timeout_ns, input)
end

--- The streams of a call that succeeded; one that did not raises, naming
--- how it ended and showing the start of what it wrote. A call whose
--- settle left `remains` did not succeed, as [`Runner.execute`] judges it.
function Fixture.succeeded(label: string, outcome: Fixture.Outcome): Fixture.Capture
  local finished = outcome.result
  local remains = finished.remains
  if not finished.ok or remains ~= nil then
    error(label .. ": failed code=" .. tostring(finished.code) ..
        " signal=" .. tostring(finished.signal) ..
        " timed_out=" .. tostring(finished.timed_out) ..
        (if remains ~= nil then " remains=" .. remains else "" end) ..
        "; stdout=" .. outcome.out .. "; stderr=" .. outcome.err ..
        "; output preview:\n" .. preview(outcome.out) .. preview(outcome.err))
  end
  return { out = outcome.out, err = outcome.err }
end

function Fixture.run(label: string, argv: {string}, directory: string,
                     diagnostics: string, extra?: {string:string}, timeout_ns?: integer,
                     input?: string): Fixture.Capture
  return Fixture.succeeded(label, Fixture.call(label, argv, directory,
    diagnostics, extra, timeout_ns, input))
end

function Fixture.contains(path: string, expected: string)
  local text = preview(path)
  assert(text:find(expected, 1, true),
    path .. ": missing expected text: " .. expected)
end

function Fixture.targets(path: string): {Fixture.Target}
  local targets: mut {Fixture.Target} = {}
  local pairs_seen: mut {string:boolean} = {}
  local names_seen: mut {string:boolean} = {}
  local contents = Fixture.read(path)
  assert(contents:sub(1, 1) ~= "\n" and contents:sub(-1) == "\n" and
      not contents:find("\n\n", 1, true),
    "generated targets have empty or unterminated records")
  for line in contents:gmatch("[^\n]+") do
    local id_text, configuration_text, kind, name, uname_os, uname_arch =
      line:match("^(%d+)\t(%d+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]+)$")
    local id = id_text and math.tointeger(tonumber(id_text)) or nil
    local configuration = configuration_text and
      math.tointeger(tonumber(configuration_text)) or nil
    assert(id and configuration and kind and name and uname_os and uname_arch,
      "invalid generated target record: " .. line)
    local pair = tostring(id) .. ":" .. tostring(configuration)
    assert(pairs_seen[pair] ~= true, "duplicate target/configuration: " .. pair)
    assert(names_seen[name] ~= true, "duplicate target name: " .. name)
    pairs_seen[pair], names_seen[name] = true, true
    targets[#targets + 1] = {
      id = id,
      configuration = configuration,
      kind = kind,
      name = name,
    }
  end
  assert(#targets > 0, "generated targets are empty")
  return targets
end

function Fixture.inspection(path: string): Fixture.Inspection
  local prefix_length: integer? = nil
  local manifest_offset: integer? = nil
  local manifest_length: integer? = nil
  local database_offset: integer? = nil
  local database_length: integer? = nil
  local declared_count: integer? = nil
  local entries: mut {string:Fixture.Entry} = {}
  local count = 0
  local contents = Fixture.small(path, 8192)
  assert(contents:sub(1, 1) ~= "\n" and contents:sub(-1) == "\n" and
      not contents:find("\n\n", 1, true),
    "decoder inspection has empty or unterminated records")
  for line in contents:gmatch("[^\n]+") do
    if line:sub(1, 7) == "prefix " then
      assert(prefix_length == nil, "duplicate decoder prefix record")
      local p, mo, ml, db, dl, ec = line:match(
        "^prefix (%d+) manifest (%d+) (%d+) database (%d+) (%d+) entries (%d+)$")
      prefix_length = math.tointeger(assert(tonumber(p)))
      manifest_offset = math.tointeger(assert(tonumber(mo)))
      manifest_length = math.tointeger(assert(tonumber(ml)))
      database_offset = math.tointeger(assert(tonumber(db)))
      database_length = math.tointeger(assert(tonumber(dl)))
      declared_count = math.tointeger(assert(tonumber(ec)))
    elseif line:sub(1, 6) == "entry " then
      local target_text, configuration_text, kind_text, codec_text, offset_text,
        stored_text, stored_digest, length_text, digest = line:match(
          "^entry (%d+) (%d+) (%d+) (%d+) (%d+) (%d+) ([0-9a-f]+) (%d+) ([0-9a-f]+)$")
      local target = math.tointeger(assert(tonumber(target_text)))
      local configuration =
        math.tointeger(assert(tonumber(configuration_text)))
      local kind = math.tointeger(assert(tonumber(kind_text)))
      local codec = math.tointeger(assert(tonumber(codec_text)))
      local offset = math.tointeger(assert(tonumber(offset_text)))
      local stored_length = math.tointeger(assert(tonumber(stored_text)))
      local length = math.tointeger(assert(tonumber(length_text)))
      assert(target ~= nil and configuration ~= nil and kind ~= nil and codec ~= nil and
          offset ~= nil and stored_length ~= nil and length ~= nil and stored_digest ~= nil and
          digest ~= nil and #stored_digest == 64 and #digest == 64,
        "invalid decoder entry record: " .. line)
      local key = tostring(target) .. ":" .. tostring(configuration) .. ":" .. tostring(kind)
      assert(entries[key] == nil, "duplicate decoder entry record: " .. key)
      entries[key] = { target = target, configuration = configuration, kind = kind,
        codec = codec, offset = offset, stored_length = stored_length,
        stored_digest = stored_digest, length = length, digest = digest }
      count = count + 1
    else
      error("unexpected decoder inspection record: " .. line)
    end
  end
  assert(prefix_length and manifest_offset and manifest_length and
      database_offset and database_length and declared_count,
    "decoder prefix record is missing")
  assert(count == declared_count, "decoder entry count differs")
  return { prefix_length = prefix_length, manifest_offset = manifest_offset,
    manifest_length = manifest_length, database_offset = database_offset,
    database_length = database_length, entries = entries, entry_count = count }
end

--- The entry of `kind` (default a core, 1; a decoder stub is 2) of a target
--- and configuration.
function Fixture.entry(inspection: Fixture.Inspection, target: integer,
                       configuration: integer, kind?: integer): Fixture.Entry?
  return inspection.entries[tostring(target) .. ":" .. tostring(configuration) .. ":" ..
    tostring(kind or 1)]
end

function Fixture.assert_executable(path: string)
  local st = assert(Fs.stat(path))
  assert(st.kind == "file" and st.mode & 0x49 == 0x49,
    "executable mode is missing: " .. path)
end

return Fixture
