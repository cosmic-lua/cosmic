local Archive = require("cosmic.archive")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Descriptor = require("internal.ci.descriptor")
local Hash = require("cosmic.hash")
local Project = require("cosmic.project")
local ArtifactRow = require("internal.ci.artifact_row")
local Sqlite = require("cosmic.sqlite")
local Runner = require("internal.ci.runner")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

-- Candidate scripts, applications, and decoder executions normally finish in
-- well under a second. Native decoder compilation opts into its larger bound.
local default_child_timeout_ns <const> = Clock.seconds(120)

--- Where this fixture's children build once [`Fixture.builds_beneath`] names it. Nil until then; children build where
--- the environment says.
local record Builds
  mut home?: string
end

local builds: Builds = {}

local record Fixture
  --- Returns the environment variables that a child started by the fixture inherits from the fixture's environment.
  inherited: function(): {string}
  mut figures_variable: string
  figure: function(name: string, line: string): boolean
  figure_lines: function(directory: string): {string}

  record Target
    id: integer
    configuration: integer
    kind: string
    name: string
    --- Whether a launcher starts its core: every core except wasm.
    launched: boolean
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

  --- A manifest entry as the decoder reports it: where its stored bytes lie, their hash, and the core they decode to
  --- (the same for a raw entry). `kind` is 1 for a core or 2 for a decoder stub. `codec` is 0 for raw or 1 for zstd.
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

-- Returns the environment variable `name`, or raises if it is unset. Each module in fixtures/ requires `env:` for
-- each variable it reads here, so a plain `cosmic test` in internal/ci/ finds it n/a. A module that reads no
-- variable, only what its run placed, requires COSMIC_FIXTURE_PLACED, which the driver sets when it places a setup's
-- output (`prepare_fixture`).
function Fixture.required(name: string): string
  return (assert(Env.get(name), "fixture environment is missing " .. name))
end

--- Returns the build directory of the project at `root` under COSMIC_BUILD_HOME `home`, which an absolute `home`
--- outside the project always has.
local function beneath(root: string, home: string): string
  local location, trouble = Project.directory(root, { COSMIC_BUILD_HOME = home })
  assert(location, "build directory: " .. tostring(trouble))
  assert(location.none == "", location.none)
  return location.directory
end

--- Returns the absolute path of `fixtures/<kind>` in the build directory of the project the fixture runs in, where
--- the driver placed setup output for this fixture to read (internal/ci/orchestration.tl's `place`). The fixture's
--- declaration grants `o/fixtures/<kind>`, so its key holds those files. A child of the fixture in its own directory
--- receives this path. The driver sets COSMIC_BUILD_HOME in its workers and keeps the project's build directory
--- beneath it.
function Fixture.placed(kind: string): string
  return beneath(".", Fixture.required("COSMIC_BUILD_HOME")) .. "/fixtures/" .. kind
end

--- Sets `directory` as the build home (COSMIC_BUILD_HOME, [`environment_of`]) for every child this fixture starts,
--- creating `directory` with mode 0700 if it does not exist. A sandboxed fixture whose children build (a project or a
--- file run) calls this first. Its worker can write only to its own directory, and a driver whose harness passes no
--- COSMIC_BUILD_HOME leaves workers with the user's cache, which a sandbox does not allow.
function Fixture.builds_beneath(directory: string)
  local made, trouble, errno = sys.mkdir(directory, 0x1c0)
  assert(made or errno == sys.EEXIST, directory .. ": " .. tostring(trouble))
  builds.home = (assert(sys.realpath(directory)))
end

--- Returns the build directory of the project at `project` where this fixture's children build ([`builds_beneath`]).
function Fixture.built(project: string): string
  return beneath(project, (assert(builds.home, "Fixture.built: call Fixture.builds_beneath first")))
end

--- A figure is a number a fixture measures for the job's log to show, not for the test to judge. The orchestration
--- creates a directory for a fixture's figures beside its other diagnostics and names it in
--- [`Fixture.figures_variable`] (COSMIC_FIXTURE_FIGURES). After the fixture ends, passed or failed, the orchestration
--- prints every line of every `<name>.figure` file in that directory, each prefixed with the fixture's name
--- (orchestration.tl's `say_figures`). Unlike the test's own temporary directory, this directory survives a passing
--- run.
---
--- A sandboxed worker cannot write there: a policy grants private scratch writes, not writes to a host path such as
--- this directory. A fixture that measures figures runs on a leg that does not sandbox workers, such as the macOS
--- leg.
Fixture.figures_variable = "COSMIC_FIXTURE_FIGURES"

--- Writes `line` as the figure `name` (letters, digits and `-`), replacing any earlier figure of that name, and
--- returns true. Returns false without writing if the fixture was not run by the orchestration and has no figures
--- directory.
function Fixture.figure(name: string, line: string): boolean
  assert(name:match("^[%w-]+$"), "invalid figure name")
  assert(not line:find("\n", 1, true), "a figure is one line")
  local directory = Env.get(Fixture.figures_variable)
  if directory == nil then return false end
  assert(Fs.write(directory .. "/" .. name .. ".figure", line .. "\n"))
  return true
end

--- Returns the lines of the `.figure` files in `directory`, ordered by file name, or an empty list if `directory` is
--- absent. See [`Fixture.figures_variable`].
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

--- Copies the driver (`cmd/ci/` and `internal/ci/`) from `source` (or the working directory if `source` is nil) into
--- `project`, creating `project` if it does not exist. Returns the path to the copy's cmd/ci/main.tl. A test never
--- runs the driver with the tree as its project, because the tree's run holds its build database while tests run. The
--- copy omits the namespace's own tests (`*_test.tl`), which the driver never requires: running the script builds
--- every module in its project cold in each test, and those tests are about half of that build. The fixtures and
--- testdata beneath are copied whole: the driver copies and runs them.
function Fixture.driver_project(project: string, source?: string): string
  source = source or (assert(Fs.absolute(".")))
  assert(Fs.mkdirs(project .. "/cmd"))
  Fixture.copy_tree("driver project", source .. "/cmd/ci", project .. "/cmd/ci")
  local namespace = project .. "/internal/ci"
  assert(Fs.mkdirs(namespace))
  for _, name in ipairs((assert(Fs.list(source .. "/internal/ci")))) do
    local path = source .. "/internal/ci/" .. name
    if name:match("_test%.tl$") == nil or assert(Fs.stat(path)).kind ~= "file" then
      Fixture.copy_tree("driver project", path, namespace .. "/" .. name)
    end
  end
  return project .. "/cmd/ci/main.tl"
end

--- Returns the prefix length recorded by the runtime fixture in `fixture_dir`. Raises if the value contains anything
--- other than digits and trailing newlines: a loose `%d+` search would silently accept and truncate a malformed
--- value, such as one with extra trailing text.
function Fixture.read_prefix_length(fixture_dir: string): integer
  local text = Fixture.read(fixture_dir .. "/runtime.old.prefix-length")
  local digits = text:match("^(%d+)\n*$")
  return (assert(digits and math.tointeger(tonumber(digits)),
    "invalid prefix length: " .. text))
end

--- Returns the number of non-overlapping occurrences of `needle` in `text`.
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

--- Unpacks the tar archive at `tar` into `destination`, which must not exist yet, and returns `destination`. This
--- gives the fixture a writable copy of files packed by the runtime setup (internal/ci/runtime_setup.tl's `pack`).
function Fixture.unpack(tar: string, destination: string): string
  assert(not assert(Fs.status(destination)).exists, "unpack destination already exists: " .. destination)
  Fixture.mkdir(destination)
  local written, trouble = Archive.extract(tar, destination)
  assert(written, tar .. ": " .. tostring(trouble))
  return destination
end

--- Unpacks the runtime setup's `tool.tar` from `fixture_dir` beneath `work` once and returns the unpacked directory.
--- It holds test/portable/probe.tl and the tree modules it requires, and serves as the working directory where a
--- probe.tl run resolves its `require`s and writes its build output (o/).
function Fixture.tool_tree(fixture_dir: string, work: string): string
  local tree = work .. "/tool-tree"
  if assert(Fs.status(tree)).exists then return tree end
  return Fixture.unpack(fixture_dir .. "/tool.tar", tree)
end

--- Copies the candidate's tracked source to `tree`, which must not exist yet. The source is the tree the product was
--- booted from, unpacked by the driver from its `git archive` (COSMIC_FIXTURE_SOURCE, internal/ci/orchestration.tl's
--- `phase_fixtures`).
function Fixture.source_tree(tree: string)
  local copied, trouble = Fs.copy_tree(Fixture.required("COSMIC_FIXTURE_SOURCE"), tree)
  assert(copied, "source tree: " .. tostring(trouble))
end

--- Removes the test modules (`*_test.tl`) from the copied tree at `tree` ([`source_tree`]). The tool carries no
--- tests, yet a rebuild compiles every module in its tree, and over half of them are tests. A test case that checks
--- the rebuilt tool needs none of them. The tool holds the same contents without them, as
--- internal/ci/fixtures/fixed_point_test.tl's comparison with the booted tool shows.
function Fixture.leave_out_tests(tree: string)
  local removed = 0
  for _, path in ipairs((assert(Fs.walk(tree)))) do
    if path:match("_test%.tl$") ~= nil then
      assert(Fs.remove(tree .. "/" .. path))
      removed = removed + 1
    end
  end
  assert(removed > 0, "the source tree holds no test to leave out")
end

--- Returns the `meta` rows of the database that `path` carries, by key.
function Fixture.meta(path: string, scratch: string): {string:string}
  return ArtifactRow.meta(Fixture.read(path), scratch)
end

--- Returns `source`'s bytes with the database's `built_from` row removed ([`ArtifactRow.with`]): the tool except for
--- the tree it was built from.
function Fixture.stripped(source: string, scratch: string): string
  return ArtifactRow.with(Fixture.read(source), scratch, nil)
end

--- Returns a synthetic artifact in the shape [`ArtifactRow`] reads, for a test that has no tool on hand. It consists
--- of a head, a database with a `meta` table holding `boot_hash` (`boot`, "kept" by default) and `built_from` if
--- given, and the trailer that locates them. `scratch` is a path used to write the database first.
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
  local trailer = "CosmicT1" .. string.pack(">I4I4I8I8I8I8", 3, 48, 3, 4, #head, #database)
  return head .. database .. Hash.sha256(head .. database) .. trailer
end

--- Writes the artifact `source` to `destination` as a tool built from the tree at `built_from`, or from no tree if
--- `built_from` is nil ([`ArtifactRow.with`]). A fixture that places a tool in a copy of the tree it was booted from
--- uses this to record which tree the tool is built from, as a boot or a rebuild does.
function Fixture.retargeted(source: string, destination: string, built_from: string?, mode?: integer)
  Fixture.write(destination, ArtifactRow.with(Fixture.read(source), destination .. ".retarget.db", built_from), mode)
end

function Fixture.hash(path: string): string
  return Hash.hex_sha256(Fixture.read(path))
end

--- The variables a fixture's child inherits from the fixture's own environment, and no others: every variable that
--- any child started by the fixtures reads, on every leg. A module that declares `env` for an unsandboxed fixture
--- (internal/ci/fixtures/*_test.tl) lists each of these beside the COSMIC_FIXTURE_* it requires, and
--- internal/ci/orchestration_test.tl enforces that, so the declaration is the truth.
---
--- - PATH, HOME, XDG_CACHE_HOME and TMPDIR: used by the shell scripts bin/zig, bin/cosmic-bootstrap and the portable
---   launcher to find their tools, the cores', bootstrap and zig caches, and the core's own temporary directory.
--- - COSMIC_PORTABLE_CACHE, COSMIC_VERDICT_CACHE, COSMIC_AUTO_BOOT, COSMIC_TEST_SANDBOX and COSMIC_TEST_HELD: read by
---   a process of the program running the tests to run at all (cosmic/test.tl's `runtime_environment`).
--- - COSMIC_BUILD_HOME: the generated-directory base, shared by a child and the driver resolving its products.
--- - COSMIC_BOOTSTRAP: the cosmic binary bin/zig runs internal/build/zig.tl on, if a run sets one (AGENTS.md's
---   Bootstrap).
--- - COSMIC_ZIG, COSMIC_ZIG_CACHE and COSMIC_ZIG_GLOBAL_CACHE: the zig binary internal/build/zig.tl runs and its
---   caches, which CI restores (the driver sets the project cache; internal/ci/stage.tl sets the global cache).
--- - ZIG_LIB_DIR, ZIG_GLOBAL_CACHE_DIR and ZIG_LOCAL_CACHE_DIR: zig's own variables, which internal/build/zig.tl
---   leaves as the caller sets them.
--- - SDKROOT, DEVELOPER_DIR, TOOLCHAINS and MACOSX_DEPLOYMENT_TARGET: where zig and the system's toolchain shims
---   (xcrun) find macOS's SDK, the toolchain xcrun takes a tool from, and the macOS target zig builds for. Unset on
---   the Linux legs. HOMEBREW_PREFIX, which zig also reads, is omitted because no build here uses a Homebrew library.
--- - COSMIC_TEST_TIMEOUT: the deadline the driver gives a fixture's tests (orchestration.tl's `fixture_test`),
---   inherited by the nested `cosmic test` runs in self_rebuild_test because a rebuild there exceeds the runner's 10
---   s default.
--- - FUZZ_ITERS: 0 on every operation except the suites (orchestration.tl's `environment`), so a nested run draws no
---   fuzz inputs.
--- - COSMIC_BOOTSTRAP_ATTEMPTS, COSMIC_BOOTSTRAP_VERIFY, SSL_CERT_FILE, SSL_CERT_DIR, CURL_CA_BUNDLE and the proxy
---   variables (HTTPS_PROXY, HTTP_PROXY, NO_PROXY, ALL_PROXY, and their lower-case forms): used when fetching into a
---   cold cache. bin/cosmic-bootstrap's curl or wget reads them, core/trust.c reads SSL_CERT_FILE, and
---   internal/build/c/init.tl's `passed` lists the same set for C compiles.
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

--- Returns a new environment table for a child process started by a fixture, without modifying `base`. It copies only
--- the variables in [`inherited`] that `base` has (`environment` passes the fixture's own environment) and overlays
--- `extra`. Unless `extra` overrides it, it sets COSMIC_BUILD_CACHE=0 so the child shares no compiles or parses. The
--- fixture's own run shares one file with the leg's other fixtures ([`internal.ci.orchestration.fixture`]), but a
--- fixture checks that the tree a child builds (a fresh checkout's boot, or the product rebuilding itself) compiles.
--- Work that another child or fixture left in that file would stand in for it (fixed_point_test's cold settles). A
--- case that checks how a rebuild works rather than its compile names a file of its own (self_rebuild_test's and
--- fixed_point_test's `seeded_compiles`).
---
--- It also sets COSMIC_TEST_SANDBOX=0 so a `cosmic test` the child runs does not sandbox its workers. What a fixture
--- asserts of such a run is its tally, not its sandbox. The fixture's own worker is already sandboxed
--- ([`internal.ci.orchestration.fixture`]), so a child's sandbox would nest only as deep as the host allows.
--- Disabling it makes the run mean the same on every host, as doc/testing.md asks of a test's own `cosmic test`.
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

--- Returns [`environment_of`] for the fixture's own environment.
function Fixture.environment(extra?: {string:string}): {string:string}
  return Fixture.environment_of(Env.all(), extra)
end

--- The result of a read run under `pcall`.
local record Taken
  mut text?: string
  mut trouble?: string
end

local function preview(path: string): string
  local fd = assert(Descriptor.open_read(path))
  local taken: Taken = {}
  local called, raised = pcall(function()
    local text, trouble = Descriptor.take(fd, 8192)
    taken.text = text
    if text == nil then taken.trouble = tostring(trouble) end
  end)
  local closed, close_trouble = Descriptor.close(fd)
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
  assert(Descriptor.put(Descriptor.stderr, "fixture: " .. label .. ": DONE (" ..
      tostring(outcome.elapsed_ns // 1000000) .. " ms; code=" ..
      tostring(finished.code) .. "; signal=" .. tostring(finished.signal) ..
      "; timed_out=" .. tostring(finished.timed_out) ..
      (if remains ~= nil then "; remains=" .. remains else "" end) .. ")\n"))
  return { result = finished, out = out, err = err }
end

--- The outcome of a call run under `pcall`.
local record Done
  mut outcome?: Fixture.Outcome
end

--- Calls [`call_with_environment`] with each file in `paths` open for reading, in the child only, on the descriptor
--- that keys it.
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
    local _, _ = Descriptor.close(fd)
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

--- Returns the captured streams of a call that succeeded. Raises if the call failed, naming how it ended and showing
--- the start of its output. A call whose settle left `remains` counts as failed, as [`Runner.execute`] judges it.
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
    local id = (id_text and math.tointeger(tonumber(id_text))) or nil
    local configuration = (configuration_text and
      math.tointeger(tonumber(configuration_text))) or nil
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
      launched = uname_os ~= "wasi",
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

--- Returns the entry for `target`, `configuration` and `kind` (defaults to 1 for a core; 2 is a decoder stub).
function Fixture.entry(inspection: Fixture.Inspection, target: integer,
                       configuration: integer, kind?: integer): Fixture.Entry?
  return inspection.entries[tostring(target) .. ":" .. tostring(configuration) .. ":" ..
    tostring(kind or 1)]
end

function Fixture.assert_executable(path: string)
  local st = assert(Fs.stat(path))
  assert(st.kind == "file" and (st.mode & 0x49) == 0x49,
    "executable mode is missing: " .. path)
end

return Fixture
