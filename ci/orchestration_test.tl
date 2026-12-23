local BuildPaths = require("ci.build_paths")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Descriptor = require("ci.descriptor")
local Hash = require("cosmic.hash")
local CiWorkflow = require("ci.ci_workflow")
local Proc = require("cosmic.proc")
local Shape = require("cosmic.shape")
local Capabilities = require("ci.capabilities")
local DriverFixture = require("ci.driver_fixture")
local Fixture = require("ci.fixture")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Jobs = require("ci.jobs")
local State = require("ci.state")
local Test = require("cosmic.test")

-- The driver's namespace, which `command` copies into a project of its
-- own with the system's `cp` (and `git` and `sh` run the fixtures); the
-- fixture modules, whose sources [`code_of`] reads; the one testdata
-- file a fixture checkout takes a copy of; and the workflow the tests
-- read of the checkout around ci/.
Test.policy{
  profiles = { "cosmic", "system" },
  env = { "PATH" },
  grants = {
    { path = "ci/", letters = "r" },
    { path = "o/bin", letters = "rx" },
    { path = "ci/testdata/portable/work_db_integrity.tl", letters = "r" },
    { path = ".github/workflows/ci.yml", letters = "r" },
  },
  timeout = 180,
}

--- One case of a test that runs the driver over a fixture: a named
--- scenario and its expected outcome, one record for each test that
--- tables them.
local record SandboxCase
  name: string
  said: string
  require: string
  ok: boolean
end
local record StandsCase
  event: string
  stands: boolean
end
local record FormatCase
  name: string
  switch: string
  ok: boolean
  ran: boolean
end
local record BoundaryCase
  name: string
  immediate: boolean
  boundary: boolean
  ran: boolean
end
local record NativeCase
  name: string
  broken: boolean
end
local record PortableCase
  event: string
  words: string
  shared: boolean
end
local record DarwinCase
  name: string
  target: string
  event: string
  sandbox: string
  ran: string
  suites: string
  ok: boolean
  stood: integer
end
local record ChecksCase
  name: string
  target: string
  report: boolean
  status: integer
  ok: boolean
  ran?: string
  --- The compile wrote no check (the summary says 0 fact wraps), though the run is checked.
  empty?: boolean
  --- Added to the run's environment: what a job that restores verdicts sets.
  env?: {string:string}
end

--- [`ci.orchestration.suite_run`], what it returns as two values.
local function suite_run(extra?: {string:string}): {string}, {string:string}
  local Orchestration = require("ci.orchestration")
  local run = Orchestration.suite_run(extra)
  return run.words, run.env
end

--- [`ci.orchestration.fixture_lanes`], the two lanes as two values.
local function fixture_lanes(env: {string:string}, cpus: integer): integer?, integer?
  local Orchestration = require("ci.orchestration")
  local lanes = Orchestration.fixture_lanes(env, cpus)
  return lanes.high, lanes.low
end

--- Fails where the file at `path` holds `text`.
local function lacks(path: string, text: string)
  local said = Fixture.read(path)
  assert(said:find(text, 1, true) == nil, path .. ": holds " .. text .. ":\n" .. said)
end

--- The driver runs on a copy of `ci/` in a project of its own, as CI stages it, never in the tree: the tree's own
--- run holds its build database while tests run. It runs as the program [`DriverFixture.placed`] builds of the
--- modules this test compiled, not compiled again from the copy.

local function command(tmp: string): {string}, string
  local project = tmp .. "/driver-project"
  return { DriverFixture.placed(project) }, project
end

--- Synthetic candidates keep their selected physical output layout. The resolver is a script the pinned release runs
--- in the new grammar, as it is in the tree.
local function build_resolver(root: string)
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/paths.tl", "local Fs = require(\"cosmic.fs\")\nlocal record Paths\n  main: function(argv: {string}): integer\nend\nfunction Paths.main(argv: {string}): integer\n  assert(Fs.put(Fs.stdout, assert(argv[1]) .. \"/o\\n\"))\n  return 0\nend\nreturn Paths\n"))
end

--- The driver reads its context (GITHUB_WORKSPACE, GITHUB_RUN_ID,
--- GITHUB_RUN_ATTEMPT, RUNNER_TEMP, COSMIC_WORKER, TARGET) from the
--- environment. In CI the self-check runs inside a job where all of these
--- are already set to the real job's values, so a spawned driver.tl that
--- inherited them would write into that job's own $RUNNER_TEMP/cosmic-ci
--- or append to its real step summary; every test builds this context
--- explicitly and passes it as Fixture.call's extra env instead.
local function context(candidate: string, runner_temp: string,
                       extra?: {string:string}): {string:string}
  if assert(Fs.status(candidate .. "/AGENTS.md")).exists == true then build_resolver(candidate) end
  local env: mut {string:string} = {
    GITHUB_WORKSPACE = candidate,
    GITHUB_RUN_ID = "run",
    GITHUB_RUN_ATTEMPT = "1",
    RUNNER_TEMP = runner_temp,
    COSMIC_WORKER = "worker",
    -- A developer's own caches are none of a test's: the driver would
    -- build in the one these name, not the test's own.
    COSMIC_ZIG_CACHE = "",
    COSMIC_ZIG_CACHE_SEED = "",
    COSMIC_ZIG_CACHE_FROM = "",
  }
  if extra then
    for name, value in pairs(extra) do
      env[name] = value
    end
  end
  return env
end

local function append(base: {string}, values: {string}): {string}
  local out: mut {string} = {}
  for _, value in ipairs(base) do
    out[#out + 1] = value
  end
  for _, value in ipairs(values) do
    out[#out + 1] = value
  end
  return out
end

local function test_provenance_failures_are_durable(tmp: string)
  local base, project = command(tmp)
  local candidate = tmp .. "/candidate"
  assert(Fs.mkdirs(candidate))
  assert(Fs.write(candidate .. "/AGENTS.md", "fixture\n"))
  local template = tmp .. "/products-template"
  assert(Fs.mkdirs(template))
  -- The lanes' tools differ in the checkout each was built in, and agree on the rest.
  for _, name in ipairs({ "a", "b" }) do
    local product = template .. "/portable-product-" .. name
    assert(Fs.mkdirs(product))
    assert(Fs.write(product .. "/cosmic", Fixture.synthetic(tmp .. "/lane.db", "/runner-" .. name .. "/cosmic")))
    local digest = Hash.hex_sha256(Fixture.stripped(product .. "/cosmic", tmp .. "/lane.db"))
    assert(Fs.write(product .. "/executed-cosmic.sha256", digest .. "  cosmic\n"))
    -- Both legs wrote the host program of one system.
    assert(Fs.write(product .. "/cosmic-linux-x86_64", "host program"))
    assert(Fs.write(product .. "/executed-host.sha256", Hash.hex_sha256("host program") .. "  cosmic-linux-x86_64\n"))
  end

  -- Each scenario gets its own RUNNER_TEMP: the operations database and
  -- the products directory both live under it.
  local function seeded_runner_temp(name: string): string
    local runner_temp = tmp .. "/" .. name .. "-runner-temp"
    assert(Fs.mkdirs(runner_temp .. "/cosmic-ci"))
    assert(assert(Child.run({ "/bin/cp", "-R", template,
      runner_temp .. "/cosmic-ci/products" }, { timeout_ns = Child.FOREVER })).ok)
    return runner_temp
  end

  -- The run's two legs (COSMIC_CI_PRODUCTS, as ci.yml's join names them).
  local two: {string:string} = { COSMIC_CI_PRODUCTS = "2" }
  local good_runner_temp = seeded_runner_temp("good")
  assert(Fixture.call("good-provenance", append(base, { "provenance" }), project,
    tmp .. "/logs", context(candidate, good_runner_temp, two)).result.ok)

  local bad_runner_temp = seeded_runner_temp("bad")
  assert(Fs.write(bad_runner_temp .. "/cosmic-ci/products/portable-product-b/cosmic",
    Fixture.synthetic(tmp .. "/lane.db", "/runner-b/cosmic", "changed")))
  assert(not Fixture.call("bad-provenance", append(base, { "provenance" }), project,
    tmp .. "/logs", context(candidate, bad_runner_temp, two)).result.ok)

  local summary = tmp .. "/bad-summary.md"
  assert(Fixture.call("summarize", append(base, { "summarize" }), project,
    tmp .. "/logs", context(candidate, bad_runner_temp,
      { GITHUB_STEP_SUMMARY = summary })).result.ok)
  assert(assert(Fs.read(summary)):find(
    "| worker | run | 1 | provenance | error |", 1, true))

  local corrupt_runner_temp = seeded_runner_temp("corrupt")
  assert(Fs.write(
    corrupt_runner_temp .. "/cosmic-ci/products/portable-product-b/executed-cosmic.sha256",
    "corrupt\n"))
  assert(not Fixture.call("corrupt-attestation", append(base, { "provenance" }), project,
    tmp .. "/logs", context(candidate, corrupt_runner_temp, two)).result.ok)

  -- No product to compare is told so, rather than counted in a message
  -- built before the check.
  local empty_runner_temp = tmp .. "/empty-runner-temp"
  assert(Fs.mkdirs(empty_runner_temp .. "/cosmic-ci/products"))
  local empty = Fixture.call("empty-provenance", append(base, { "provenance" }), project,
    tmp .. "/logs", context(candidate, empty_runner_temp, two))
  assert(not empty.result.ok)
  assert(assert(Fs.read(empty.err)):find("no product to compare", 1, true) ~= nil)

  -- A run that names more legs than uploaded a product, or fewer, fails:
  -- a train's one and main's four.
  for _, count in ipairs({ "1", "3" }) do
    local counted_runner_temp = seeded_runner_temp("counted-" .. count)
    local counted = Fixture.call("counted-provenance-" .. count, append(base, { "provenance" }), project,
      tmp .. "/logs", context(candidate, counted_runner_temp, { COSMIC_CI_PRODUCTS = count }))
    assert(not counted.result.ok, count .. " products expected of two")
    assert(assert(Fs.read(counted.err)):find("found 2", 1, true) ~= nil, Fixture.read(counted.err))
  end
  local unnamed = Fixture.call("unnamed-provenance", append(base, { "provenance" }), project,
    tmp .. "/logs", context(candidate, seeded_runner_temp("unnamed")))
  assert(not unnamed.result.ok and assert(Fs.read(unnamed.err)):find("COSMIC_CI_PRODUCTS", 1, true) ~= nil,
    "a join told no count of products answered " .. Fixture.read(unnamed.err))

  -- Legs of one system that wrote other host programs fail; so does one whose host program is not what it ran.
  local hosts_runner_temp = seeded_runner_temp("hosts")
  local host_b = hosts_runner_temp .. "/cosmic-ci/products/portable-product-b"
  assert(Fs.write(host_b .. "/cosmic-linux-x86_64", "other host program"))
  assert(Fs.write(host_b .. "/executed-host.sha256", Hash.hex_sha256("other host program") .. "  cosmic-linux-x86_64\n"))
  local hosts = Fixture.call("host-provenance", append(base, { "provenance" }), project,
    tmp .. "/logs", context(candidate, hosts_runner_temp, two))
  assert(not hosts.result.ok and assert(Fs.read(hosts.err)):find("worker host programs differ", 1, true) ~= nil,
    Fixture.read(hosts.err))
  local changed_runner_temp = seeded_runner_temp("changed-host")
  assert(Fs.write(changed_runner_temp .. "/cosmic-ci/products/portable-product-b/cosmic-linux-x86_64", "changed"))
  local changed = Fixture.call("changed-host-provenance", append(base, { "provenance" }), project,
    tmp .. "/logs", context(candidate, changed_runner_temp, two))
  assert(not changed.result.ok and assert(Fs.read(changed.err)):find("changed host program", 1, true) ~= nil,
    Fixture.read(changed.err))

  local missing_runner_temp = seeded_runner_temp("missing")
  assert(Fs.remove(
    missing_runner_temp .. "/cosmic-ci/products/portable-product-b/executed-cosmic.sha256"))
  assert(not Fixture.call("missing-attestation", append(base, { "provenance" }), project,
    tmp .. "/logs", context(candidate, missing_runner_temp, two)).result.ok)
end

--- The legs' `attest` writes the digest of the bytes it ran, and only
--- that: how many products a run has is the join's to know
--- (COSMIC_CI_PRODUCTS), not a leg's.
local function test_attest_records_the_digest_it_ran(tmp: string)
  local base, project = command(tmp)
  local fake = tmp .. "/attest"
  local runner_temp = fake .. "-runner-temp"
  local work = runner_temp .. "/cosmic-ci/platform"
  local product = work .. "/product"
  local diagnostics = work .. "/portable-diagnostics"
  assert(Fs.mkdirs(fake))
  assert(Fs.mkdirs(product))
  assert(Fs.mkdirs(diagnostics))
  assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
  local built = Fixture.synthetic(tmp .. "/attest.db", "/runner/cosmic")
  local portable = Fixture.synthetic(tmp .. "/attest.db", "/fresh/cosmic")
  local digest = Hash.hex_sha256(built) .. "\n"
  local executed = Hash.hex_sha256(portable) .. "\n"
  assert(Fs.write(product .. "/cosmic", built))
  assert(Fs.write(work .. "/cosmic.before.sha256", digest))
  assert(Fs.write(diagnostics .. "/cosmic-portable", portable))
  assert(Fs.write(diagnostics .. "/portable-artifact.before.sha256", executed))
  assert(Fs.write(diagnostics .. "/portable-artifact.after.sha256", executed))
  local outcome = Fixture.call("attest", append(base, { "platform", "attest" }),
    project, tmp .. "/logs", context(fake, runner_temp, { TARGET = "x86_64-linux-musl" }))
  assert(outcome.result.ok, "attest answered " .. tostring(outcome.result.ok) .. ": " .. Fixture.read(outcome.err))
  local manifest = assert(assert(Fs.read(product .. "/executed-cosmic.sha256")), "no digest attested")
  assert(manifest:match("^%x+  cosmic\n$") ~= nil, manifest)
  assert(assert(Fs.status(product .. "/expected-platforms")).exists ~= true and assert(Fs.status(product .. "/portable-share")).exists ~= true,
    "attest wrote more than the digest")
end

local function test_platform_requires_cosmic_worker(tmp: string)
  local base, project = command(tmp)
  local candidate = tmp .. "/candidate"
  local runner_temp = tmp .. "/runner-temp"
  assert(Fs.mkdirs(candidate))
  assert(Fs.write(candidate .. "/AGENTS.md", "fixture\n"))
  assert(Fs.mkdirs(runner_temp))
  local env = context(candidate, runner_temp,
    { TARGET = "x86_64-linux-musl", COSMIC_WORKER = "" })
  local outcome = Fixture.call("missing-worker",
    append(base, { "platform", "build" }), project, tmp .. "/logs", env)
  assert(not outcome.result.ok, "platform accepted a missing COSMIC_WORKER")
  Fixture.contains(outcome.err, "COSMIC_WORKER")
end

local function test_platform_protects_paths_and_retains_primary_failure(tmp: string)
  local base, project = command(tmp)
  local fake, seed = tmp .. "/fake", tmp .. "/seed"
  assert(Fs.mkdirs(fake .. "/bin"))
  assert(Fs.mkdirs(fake .. "/ci/testdata/portable"))
  assert(Fs.mkdirs(seed .. "/zig-cache"))
  assert(Fs.mkdirs(seed .. "/zig-global"))
  assert(Fs.mkdirs(tmp .. "/temporary"))
  assert(Fs.write(seed .. "/build.db", "poison"))
  assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
  Fixture.copy("ci/testdata/portable/work_db_integrity.tl",
    fake .. "/ci/testdata/portable/work_db_integrity.tl")
  local build_runner_temp = tmp .. "/build-runner-temp"
  -- The suite says what names it as running, as it runs (Failures.begin).
  local running = build_runner_temp .. "/cosmic-ci/running"
  Fixture.write(fake .. "/bin/zig", [[#!/bin/sh
set -eu
test ! -e o/build.db
mkdir -p o/bin
printf '%s' "$COSMIC_ZIG_CACHE" > o/zig-cache-named
printf not-a-database > o/build.db
cat > o/bin/cosmic <<'INNER'
#!/bin/sh
if [ "${1-}" = work_db_integrity.tl ]; then mkdir -p o; exit 0; fi
echo 'test: FAIL  fake_test test_kept: it broke'
cat ]] .. running .. [[/*
i=0; while [ "$i" -lt 20000 ]; do printf 'large retained output %s\n' "$i"; i=$((i + 1)); done
exit 23
INNER
chmod 755 o/bin/cosmic
]], 493)

  -- The work directory is derived from RUNNER_TEMP, so pointing
  -- RUNNER_TEMP inside the candidate exercises the "work directory inside
  -- the candidate is refused" protection. RUNNER_TEMP itself always
  -- exists in CI, so the test creates it too. The refusal must leave it
  -- exactly as empty as it found it: nothing, not even the scratch
  -- directory, is created before the boundary check runs.
  local protected_runner_temp = fake .. "/inside-runner-temp"
  assert(Fs.mkdirs(protected_runner_temp))
  local protected = append(base, { "platform", "build" })
  assert(not Fixture.call("protected", protected, project, tmp .. "/logs",
    context(fake, protected_runner_temp, { TARGET = "x86_64-linux-musl" })).result.ok)
  assert(#assert(Fs.list(protected_runner_temp)) == 0,
    "refused RUNNER_TEMP was not left empty")

  assert(Fs.mkdirs(build_runner_temp))
  local work = build_runner_temp .. "/cosmic-ci/platform"
  local build = append(base, { "platform", "build" })
  local outcome = Fixture.call("build", build, project, tmp .. "/logs",
    context(fake, build_runner_temp, {
      TARGET = "x86_64-linux-musl",
      COSMIC_ZIG_CACHE_SEED = seed, COSMIC_CI_SELFTEST_REPLAY_FAILURE = "true",
      TMPDIR = tmp .. "/temporary",
    }), Clock.seconds(20))
  assert(outcome.result.code == 23, "suite failure was not primary")
  -- What the failed suite said of its failure is said again at the end.
  local again = Fixture.call("failures", append(base, { "failures" }), project, tmp .. "/logs",
    context(fake, build_runner_temp, { TARGET = "x86_64-linux-musl" }))
  assert(again.result.ok, again.err)
  Fixture.contains(again.out, "test: FAIL  fake_test test_kept: it broke")
  -- It was named while it ran, and is not now that it ended.
  local suite_said = assert(Fs.read(work .. "/local-diagnostics/local-test.out"))
  assert(suite_said:find("\nlocal suite\n[^\n]*/local%-diagnostics/local%-test%.out\n") ~= nil,
    suite_said:sub(1, 400))
  lacks(again.out, "was ended while")
  assert(#suite_said > 100000)
  assert(assert(Fs.read(work .. "/local-diagnostics/local-test.status")):find("23", 1, true))
  -- Neither of zig's caches is copied into o/: bin/zig uses both where
  -- they were restored, the project cache under the seed
  -- (COSMIC_ZIG_CACHE) and the global one (COSMIC_ZIG_GLOBAL_CACHE).
  assert(assert(Fs.read(fake .. "/o/zig-cache-named")) == seed .. "/zig-cache",
    "the project cache was not used where it was restored")
  assert(not assert(Fs.status(fake .. "/o/zig-cache")).is_dir, "project cache was copied into o/")
  assert(not assert(Fs.status(fake .. "/o/zig-global")).is_dir, "global cache was copied into o/")
  assert(assert(Fs.status(fake .. "/o/poison")).exists == false)
  assert(#assert(Fs.list(tmp .. "/temporary")) == 0,
    "snapshot inspection directory was retained")
end

--- A failed build's lines that say why are said again at the end of the
--- job, and a run where nothing failed says it kept none.
local function test_a_failed_build_is_said_again_at_the_end(tmp: string)
  local base, project = command(tmp)
  local fake = tmp .. "/fake"
  assert(Fs.mkdirs(fake .. "/bin"))
  assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
  Fixture.write(fake .. "/bin/zig", "#!/bin/sh\necho 'compiling'\necho 'error: the build broke' >&2\nexit 1\n", 493)
  local runner_temp = tmp .. "/runner-temp"
  assert(Fs.mkdirs(runner_temp))
  local env = context(fake, runner_temp, { TARGET = "x86_64-linux-musl" })
  local none = Fixture.call("none", append(base, { "failures" }), project, tmp .. "/logs", env)
  assert(none.result.ok, none.err)
  Fixture.contains(none.out, "no step kept a line")
  local built = Fixture.call("build", append(base, { "platform", "build" }), project, tmp .. "/logs", env,
    Clock.seconds(20))
  assert(not built.result.ok)
  -- The build's own output reaches the log, once it ends.
  Fixture.contains(built.out, "compiling")
  Fixture.contains(built.err, "error: the build broke")
  local again = Fixture.call("failures", append(base, { "failures" }), project, tmp .. "/logs", env)
  assert(again.result.ok, again.err)
  Fixture.contains(again.out, "error: the build broke")
  lacks(again.out, "compiling")
  lacks(again.out, "the tree does not build")
  -- One whose tree the compiler refuses, which bin/zig exits 5 for, is named so: a train is taken apart by it.
  Fixture.write(fake .. "/bin/zig", "#!/bin/sh\nexit 5\n", 493)
  local refused_temp = tmp .. "/refused-temp"
  assert(Fs.mkdirs(refused_temp))
  local refused = Fixture.call("refused", append(base, { "platform", "build" }), project, tmp .. "/logs",
    context(fake, refused_temp, { TARGET = "x86_64-linux-musl", GITHUB_ACTIONS = "true" }), Clock.seconds(20))
  assert(not refused.result.ok)
  Fixture.contains(refused.out, "::error title=core build and boot%3A the tree does not build::")
  -- A build a signal ends, saying nothing, is said to have been ended.
  Fixture.write(fake .. "/bin/zig", "#!/bin/sh\nkill -KILL $$\n", 493)
  local quiet_temp = tmp .. "/quiet-temp"
  assert(Fs.mkdirs(quiet_temp))
  local quiet = context(fake, quiet_temp, { TARGET = "x86_64-linux-musl" })
  assert(not Fixture.call("killed", append(base, { "platform", "build" }), project, tmp .. "/logs", quiet,
    Clock.seconds(20)).result.ok)
  local ended = Fixture.call("ended", append(base, { "failures" }), project, tmp .. "/logs", quiet)
  assert(ended.result.ok, ended.err)
  Fixture.contains(ended.out, ": signal")
  lacks(ended.out, "was ended while")
  -- A job ended while the build runs (the driver killed under it) has the
  -- end of what the build said printed by the failures step. The build
  -- ends at once after: the kill is pending on the driver before the build
  -- exits, so the driver never sees it end, and a build that slept on
  -- outlived the test, whose worker then retired as one that left a
  -- process running.
  Fixture.write(fake .. "/bin/zig", "#!/bin/sh\necho 'compiling still'\nkill -KILL $PPID\n", 493)
  local cut_temp = tmp .. "/cut-temp"
  assert(Fs.mkdirs(cut_temp))
  local cut = context(fake, cut_temp, { TARGET = "x86_64-linux-musl" })
  assert(not Fixture.call("cut", append(base, { "platform", "build" }), project, tmp .. "/logs", cut,
    Clock.seconds(20)).result.ok)
  local after_cut = Fixture.call("after cut", append(base, { "failures" }), project, tmp .. "/logs", cut)
  assert(after_cut.result.ok, after_cut.err)
  Fixture.contains(after_cut.out, "the job was ended while core build and boot ran; the end of what it said:\n" ..
      "compiling still\n")
end

--- A local run names a project cache to start from
--- (COSMIC_ZIG_CACHE_FROM), a developer's shared one, and keeps its own under
--- COSMIC_ZIG_CACHE_SEED: the first build copies the one into the other whole and builds with the copy, leaving the
--- one it came from as it was, and the next builds with what the first left.
local function test_a_local_build_starts_its_own_project_cache_once(tmp: string)
  local base, project = command(tmp)
  local fake, from, seed = tmp .. "/fake", tmp .. "/from", tmp .. "/kept"
  assert(Fs.mkdirs(fake .. "/bin"))
  assert(Fs.mkdirs(from .. "/o"))
  assert(Fs.write(from .. "/o/entry", "compiled"))
  assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
  Fixture.write(fake .. "/bin/zig", [[#!/bin/sh
printf '%s' "$COSMIC_ZIG_CACHE" > "$COSMIC_ZIG_CACHE/named"
printf '%s' "$COSMIC_BOOT_WHOLE" > "$COSMIC_ZIG_CACHE/whole"
[ -f "${COSMIC_ZIG_CACHE%/zig-cache}.unfinished" ] || exit 7
exit "${ZIG_STATUS-9}"
]], 493)
  local runner_temp = tmp .. "/runner-temp"
  assert(Fs.mkdirs(runner_temp))
  -- A copy an earlier run was cut off in.
  assert(Fs.mkdirs(seed .. "/zig-cache.partial/o"))
  assert(Fs.write(seed .. "/zig-cache.partial/o/cut", "off"))
  local function build(name: string, status: string)
    local outcome = Fixture.call(name, append(base, { "platform", "build" }),
      project, tmp .. "/logs", context(fake, runner_temp, { ZIG_STATUS = status,
        TARGET = "x86_64-linux-musl", COSMIC_ZIG_CACHE_FROM = from,
        COSMIC_ZIG_CACHE_SEED = seed,
      }))
    assert(not outcome.result.ok, "the build passed a failed bin/zig")
  end
  build("first", "9")
  local unfinished = seed .. ".unfinished"
  assert(assert(Fs.status(unfinished)).exists, "a boot that failed left no mark")
  local kept = seed .. "/zig-cache"
  assert(assert(Fs.read(kept .. "/o/entry")) == "compiled", "the project cache was not copied")
  assert(not assert(Fs.status(kept .. "/o/cut")).exists, "a copy cut off was built with")
  assert(assert(Fs.read(kept .. "/named")) == kept, "the build did not use the copy")
  -- A tree with a refused file gets no tool on CI (internal/build/boot.tl).
  assert(assert(Fs.read(kept .. "/whole")) == "1", "the boot was not told to refuse a tree that is not whole")
  assert(assert(Fs.status(from .. "/named")).exists == false, "the build wrote the cache it copied")
  assert(Fs.write(from .. "/o/entry", "another"))
  assert(Fs.write(kept .. "/o/first", "left"))
  build("second", "5")
  assert(not assert(Fs.status(unfinished)).exists, "a tree the compiler refuses was said to have failed the cache")
  assert(assert(Fs.read(kept .. "/o/entry")) == "compiled", "the kept cache was copied over")
  assert(assert(Fs.read(kept .. "/o/first")) == "left", "the first build's cache was not kept")
end

--- Where COSMIC_CI_REQUIRE_SANDBOX=1 (ci.yml's Linux legs), the sandbox
--- phase fails where the probe says a confined test's parts did not all
--- hold, and passes where they did; without it (a local run) it passes
--- either way. It writes the report to the summary in every case. Like
--- every operation on such a leg, the probe runs with each `cosmic test`
--- worker required sandboxed (COSMIC_TEST_SANDBOX=1), and without that
--- where the leg does not require it.
local function test_the_sandbox_phase_fails_where_confinement_is_unavailable(tmp: string)
  local base, project = command(tmp)
  local cases: {SandboxCase} = {
    { name = "unavailable", said = "Confinement: **unavailable** (unveil).", require = "1", ok = false },
    { name = "available", said = "Confinement: available.", require = "1", ok = true },
    { name = "unrequired", said = "Confinement: **unavailable** (unveil).", require = "", ok = true },
  }
  for _, case in ipairs(cases) do
    local fake = tmp .. "/" .. case.name
    local runner_temp = fake .. "-runner-temp"
    assert(Fs.mkdirs(fake .. "/o/bin"))
    assert(Fs.mkdirs(runner_temp))
    assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
    Fixture.write(fake .. "/o/bin/cosmic", "#!/bin/sh\nprintf '| Part |\\n\\n" ..
        case.said .. "\\nswitch=%s.\\n' \"$COSMIC_TEST_SANDBOX\"\n", 493)
    local summary = runner_temp .. "/summary.md"
    local outcome = Fixture.call("sandbox-" .. case.name, append(base, { "platform", "sandbox" }),
      project, tmp .. "/logs", context(fake, runner_temp, {
        TARGET = "x86_64-linux-musl", GITHUB_STEP_SUMMARY = summary,
        COSMIC_CI_REQUIRE_SANDBOX = case.require,
        -- Unset for the driver, whatever this test's own run was given
        -- (a developer's COSMIC_TEST_SANDBOX=0, or ci.yml's driver
        -- check's): the leg sets it, or leaves it.
        COSMIC_TEST_SANDBOX = "",
      }))
    assert(outcome.result.ok == case.ok, "the sandbox phase answered " ..
        tostring(outcome.result.ok) .. " where the probe said " .. case.said)
    Fixture.contains(summary, case.said)
    Fixture.contains(summary, if case.require == "1" then "switch=1." else "switch=." end)
    if not case.ok then Fixture.contains(outcome.err, "cannot confine a test") end
  end
end

--- A suite stands on declared-key verdicts in a push's run, a pull
--- request's and ci/run-local's (`local`), and nowhere else: on a Linux leg, its workers
--- sandboxed, and required to be, and on the macOS leg, keyed by what
--- they declare with no sandbox (COSMIC_CI_DECLARED_KEYS); a leg that
--- is neither, and the events ci.yml keeps for the weekly run and a
--- manual run with `every_test`, run every test.
local function test_a_suite_stands_on_verdicts_in_a_push_or_a_pull_request()
  local Orchestration = require("ci.orchestration")
  local function words(env: {string:string}): string
    return table.concat(Orchestration.test_words(env), " ")
  end
  for _, event in ipairs({ "push", "pull_request", "local" }) do
    local linux = { COSMIC_CI_REQUIRE_SANDBOX = "1", COSMIC_CI_DECLARED_KEYS = "0",
      COSMIC_CI_EVENT = event }
    assert(Orchestration.stands(linux) and words(linux) == "test", event)
    local mac = { COSMIC_CI_REQUIRE_SANDBOX = "0", COSMIC_CI_DECLARED_KEYS = "1",
      COSMIC_CI_EVENT = event }
    assert(Orchestration.stands(mac) and words(mac) == "test", "macOS " .. event)
    local neither = { COSMIC_CI_REQUIRE_SANDBOX = "0", COSMIC_CI_DECLARED_KEYS = "0",
      COSMIC_CI_EVENT = event }
    assert(not Orchestration.stands(neither) and words(neither) == "test --all",
      "a leg that neither sandboxes nor keys by declarations, " .. event)
  end
  for _, event in ipairs({ "workflow_dispatch", "schedule", "" }) do
    for _, leg in ipairs({ "COSMIC_CI_REQUIRE_SANDBOX", "COSMIC_CI_DECLARED_KEYS" }) do
      local env: mut {string:string} = {}
      env[leg] = "1"
      env["COSMIC_CI_EVENT"] = event
      assert(not Orchestration.stands(env) and words(env) == "test --all", leg .. " " .. event)
    end
  end
  assert(not Orchestration.stands({}), "a run that names no event")
  -- Standing, it may stand on what another run reached; else not.
  local pushed: {string:string} = { COSMIC_CI_REQUIRE_SANDBOX = "1", COSMIC_CI_EVENT = "push" }
  pushed = Orchestration.shares(pushed)
  assert(pushed["COSMIC_TEST_NO_SHARED"] == nil, "a train")
  local scheduled: {string:string} = { COSMIC_CI_REQUIRE_SANDBOX = "1", COSMIC_CI_EVENT = "schedule" }
  scheduled = Orchestration.shares(scheduled)
  assert(scheduled["COSMIC_TEST_NO_SHARED"] == "1", "main's scheduled run")
  -- A change to the harness is no reason to stand on nothing: its keys move (internal/build/declared_key.tl).
  assert(Orchestration.stands({ COSMIC_CI_REQUIRE_SANDBOX = "1", COSMIC_CI_EVENT = "push",
    COSMIC_CI_BASE_SHA = string.rep("a", 40) }),
    "a train with a base and a harness change")
end

--- ci.yml holds the markers of the tree to the merge base with main in the job that runs the format check (the platform leg
--- that runs it, a train's among them): a step finds it (driver.tl ceilings-base) and another names it COSMIC_CEILINGS_BASE.
local function test_the_format_check_holds_the_markers_to_the_merge_base_with_main()
  local text = assert(Fs.read(".github/workflows/ci.yml"))
  local workflow = CiWorkflow.parse(text)
  for _, name in ipairs({ "platform" }) do
    local job = assert(workflow.jobs[name], name)
    local found = false
    local named = false
    for _, step in ipairs(job.steps or {}) do
      local env = step.env or {}
      if step.id == "ceilings-base" then
        found = true
        assert(step.run == "cosmic-ci ceilings-base", name .. ": " .. tostring(step.run))
        assert(env["SHA"] == "${{ github.sha }}" and env["REF"] == "${{ github.ref }}",
          name .. ": the step is not told the commit and the ref it is of")
        assert(env["PR_BASE_REF"] == "${{ github.base_ref }}", name .. ": the step is not told the branch a pull request is for")
      end
      if step.run ~= nil and step.run:find("COSMIC_CEILINGS_BASE", 1, true) ~= nil then
        named = true
        assert(env["BASE"] == "${{ steps.ceilings-base.outputs.sha }}", name .. ": COSMIC_CEILINGS_BASE is named from " ..
            tostring(env["BASE"]))
      end
    end
    assert(found and named, name .. " names no base for the markers")
    local env = job.env or {}
    assert(env["COSMIC_CEILINGS_BASE"] == nil, name .. " sets COSMIC_CEILINGS_BASE in its environment")
  end
end

--- The portable suite keeps its verdicts in the native suite's file,
--- the one the driver names, and none where the driver names no
--- absolute path or turns the cache off.
local function test_the_portable_suite_shares_the_native_suites_verdicts()
  local Orchestration = require("ci.orchestration")
  for shared, portable in pairs({
      ["/runner/_temp/verdicts/verdicts.db"] = "/runner/_temp/verdicts/verdicts.db",
      ["/verdicts.db"] = "/verdicts.db",
      ["0"] = "0", [""] = "0", ["verdicts.db"] = "0",
  }) do
    local said = Orchestration.suite_verdicts({ COSMIC_VERDICT_CACHE = shared }, "portable")
    assert(said == portable, shared .. ": " .. said)
  end
  assert(Orchestration.suite_verdicts({}, "portable") == "0", "unset")
end

--- The native and the portable suite add the same variables to a driver's
--- environment that names a verdict cache, the cores cache among them: a
--- worker is keyed by each pinned variable it is given, so a cores cache
--- one suite names and the other does not keys every test of the two
--- apart, and the portable suite stands on none of the native suite's
--- verdicts. The phases hand them these: test_a_suite_is_given_nothing_that_names_the_run
--- and test_the_portable_suite_stands_on_the_local_suites_verdicts.
local function test_the_native_and_portable_suites_give_their_workers_one_environment()
  local Orchestration = require("ci.orchestration")
  local env = { COSMIC_VERDICT_CACHE = "/runner/_temp/verdicts/verdicts.db" }
  local function merged(name: string): {string:string}
    local out: mut {string:string} = {}
    for key, value in pairs(env) do
      out[key] = value
    end
    for key, value in pairs(Orchestration.suite_env(name, "/runner/_temp/cosmic-ci/platform", env)) do
      out[key] = value
    end
    return out
  end
  local native, portable = merged("local"), merged("portable")
  for key, value in pairs(native) do
    assert(portable[key] == value, key .. ": native " .. value .. ", portable " .. tostring(portable[key]))
  end
  for key, value in pairs(portable) do
    assert(native[key] == value, key .. ": portable " .. value .. ", native " .. tostring(native[key]))
  end
  assert(native["COSMIC_PORTABLE_CACHE"] == "/runner/_temp/cosmic-ci/platform/suite-cores",
    tostring(native["COSMIC_PORTABLE_CACHE"]))
end

--- The checked suite keeps a file of its own, apart from the local and
--- portable suites' shared one.
local function test_the_checked_suite_keeps_verdicts_of_its_own()
  local Orchestration = require("ci.orchestration")
  local shared = { COSMIC_VERDICT_CACHE = "/runner/_temp/verdicts/verdicts.db" }
  assert(Orchestration.suite_verdicts(shared, "checked") ==
      "/runner/_temp/verdicts/checked.db")
  assert(Orchestration.suite_verdicts({ COSMIC_VERDICT_CACHE = "0" }, "checked") == "0")
end

--- A fixture outside `sandboxed_fixtures` reads inputs its environment
--- names (COSMIC_FIXTURE_*), which no verdict's key holds, so it stands
--- on no verdict another run reached, and keeps none for one, even in a
--- Linux branch push's run, where every other suite shares them. Its
--- compiles are the file the leg's fixtures share with one another
--- alone, not the leg's cache, which ci.yml saves.
local function test_an_unsandboxed_fixture_neither_reads_nor_writes_shared_verdicts(tmp: string)
  local Orchestration = require("ci.orchestration")
  local env: {string:string} = { COSMIC_CI_REQUIRE_SANDBOX = "1", COSMIC_CI_EVENT = "push",
    COSMIC_TEST_SANDBOX = "1", COSMIC_VERDICT_CACHE = tmp .. "/verdicts.db",
    COSMIC_BUILD_CACHE = tmp .. "/build.db", COSMIC_FIXTURE_SOURCE = tmp .. "/source" }
  env = Orchestration.shares(env)
  assert(env["COSMIC_TEST_NO_SHARED"] == nil, "a Linux push's suite stands on shared verdicts")
  local fixture = Orchestration.fixture(env, tmp .. "/tmp", tmp .. "/fixture-compiles.db")
  assert(fixture["COSMIC_VERDICT_CACHE"] == "0", "the fixture may keep shared verdicts")
  assert(fixture["COSMIC_BUILD_CACHE"] == tmp .. "/fixture-compiles.db",
    "the fixture shares the leg's compiles, not its fixtures' own")
  assert(fixture["COSMIC_TEST_NO_SHARED"] == "1", "the fixture may stand on shared verdicts")
  assert(fixture["COSMIC_TEST_SANDBOX"] == "0" and fixture["TMPDIR"] == tmp .. "/tmp")
  assert(fixture["COSMIC_FIXTURE_SOURCE"] == tmp .. "/source")
end

--- A fixture keeps its leg's promises and is promised each COSMIC_FIXTURE_* variable its environment sets (`env:`),
--- which a fixture requires of each it reads: the leg's run fails one the driver did not set.
local function test_a_fixture_is_promised_its_variables(tmp: string)
  local Orchestration = require("ci.orchestration")
  local env: {string:string} = { COSMIC_CI_REQUIRE_SANDBOX = "1",
    COSMIC_TEST_PROMISES = "all_cores,pinned_zig,sandbox", COSMIC_TEST_LEG = "linux-x86_64",
    COSMIC_FIXTURE_TARGET = "x86_64-linux-musl", COSMIC_FIXTURE_ROOT = "/r", COSMIC_FIXTURE_EMPTY = "" }
  local fixture = Orchestration.fixture(env, tmp .. "/tmp", tmp .. "/fixture-compiles.db")
  assert(fixture["COSMIC_TEST_PROMISES"] ==
      "all_cores,pinned_zig,sandbox,env:COSMIC_FIXTURE_ROOT,env:COSMIC_FIXTURE_TARGET", fixture["COSMIC_TEST_PROMISES"])
  assert(fixture["COSMIC_TEST_LEG"] == "linux-x86_64")
  local none = Orchestration.fixture({}, tmp .. "/tmp", tmp .. "/fixture-compiles.db")
  assert(none["COSMIC_TEST_PROMISES"] == nil, "a fixture is promised what its leg did not promise")
end

--- The self-rebuild fixture's seed is a copy of the leg's compiles,
--- where COSMIC_BUILD_CACHE names them or, unnamed, in the cache
--- directory, rows still in the WAL among them; a leg that keeps none
--- (`0`, or no file) is refused rather than seeded with nothing, as is
--- one a build would refuse to read (a relative path, a file others may
--- write), and a seed already there is never written over.
local function test_the_self_rebuild_seed_copies_the_legs_compiles(tmp: string)
  local Orchestration = require("ci.orchestration")
  local function cache_at(path: string): Sqlite.Handle
    assert(Fs.mkdirs(Fs.dirname(path)))
    local db = assert(Sqlite.open(path, { writable = true }))
    assert(db:exec("PRAGMA journal_mode = WAL"))
    assert(db:exec("CREATE TABLE compiles (key TEXT); INSERT INTO compiles VALUES ('" ..
        path .. "')"))
    return db
  end
  local function seeded_from(path: string): string
    local db = assert(Sqlite.open(path))
    local rows = assert(db:rows("SELECT key FROM compiles"))
    assert(db:close())
    assert(#rows == 1, path .. ": " .. tostring(#rows) .. " rows")
    return assert(rows[1]):text(1)
  end

  local named = tmp .. "/named/cache.db"
  -- Left open while it is copied, so its row is in the WAL alone.
  local named_db = cache_at(named)
  assert(assert(Fs.status(named .. "-wal")).exists == true, "the cache's row is not in its WAL")
  assert(Orchestration.seed_compiles({ COSMIC_BUILD_CACHE = named }, tmp .. "/one.db"))
  assert(seeded_from(tmp .. "/one.db") == named)
  local again, again_trouble = Orchestration.seed_compiles({ COSMIC_BUILD_CACHE = named },
    tmp .. "/one.db")
  assert(not again and again_trouble:find("already exists", 1, true) ~= nil, again_trouble)
  assert(named_db:close())

  local default = tmp .. "/xdg/cosmic/build/cache.db"
  assert(cache_at(default):close())
  assert(Orchestration.seed_compiles({ XDG_CACHE_HOME = tmp .. "/xdg" }, tmp .. "/two.db"))
  assert(seeded_from(tmp .. "/two.db") == default)

  local off, off_trouble = Orchestration.seed_compiles({ COSMIC_BUILD_CACHE = "0" },
    tmp .. "/three.db")
  assert(not off and off_trouble:find("COSMIC_BUILD_CACHE=0", 1, true) ~= nil, off_trouble)
  local missing, missing_trouble = Orchestration.seed_compiles(
    { COSMIC_BUILD_CACHE = tmp .. "/missing.db" }, tmp .. "/four.db")
  assert(not missing and missing_trouble:find(tmp .. "/missing.db", 1, true) ~= nil, missing_trouble)
  local relative, relative_trouble = Orchestration.seed_compiles(
    { COSMIC_BUILD_CACHE = "named/cache.db" }, tmp .. "/five.db")
  assert(not relative and relative_trouble:find("absolute", 1, true) ~= nil, relative_trouble)
  assert(Fs.chmod(default, 0x1b4))
  local shared, shared_trouble = Orchestration.seed_compiles(
    { COSMIC_BUILD_CACHE = default }, tmp .. "/six.db")
  assert(not shared and shared_trouble:find("writable by its group", 1, true) ~= nil, shared_trouble)
  local a_dir, a_dir_trouble = Orchestration.seed_compiles(
    { COSMIC_BUILD_CACHE = tmp .. "/named" }, tmp .. "/seven.db")
  assert(not a_dir and a_dir_trouble:find("/named: not a file", 1, true) ~= nil, a_dir_trouble)
  local under_file, under_file_trouble = Orchestration.seed_compiles(
    { COSMIC_BUILD_CACHE = default .. "/cache.db" }, tmp .. "/eight.db")
  assert(not under_file and under_file_trouble:find("cache.db: not a directory", 1, true) ~= nil,
    under_file_trouble)
  for _, name in ipairs({ "three", "four", "five", "six", "seven", "eight" }) do
    assert(assert(Fs.status(tmp .. "/" .. name .. ".db")).exists ~= true, name)
  end
end

--- A fixture of `sandboxed_fixtures` runs as the leg's suites do: its
--- workers sandboxed where the leg's are, and its verdicts kept in
--- `fixtures.db` beside the leg's `verdicts.db`, which it stands on
--- where the suites stand on theirs -- a push's run -- and not on a
--- manual one with `every_test`.
local function test_a_sandboxed_fixture_keeps_verdicts_beside_the_legs(tmp: string)
  local Orchestration = require("ci.orchestration")
  local fixtures = Orchestration.suite_verdicts({ COSMIC_VERDICT_CACHE = tmp .. "/v/verdicts.db" },
    "fixtures")
  assert(fixtures == tmp .. "/v/fixtures.db", fixtures)
  local cases: {StandsCase} = { { event = "push", stands = true },
    { event = "workflow_dispatch", stands = false } }
  for _, case in ipairs(cases) do
    local env: {string:string} = { COSMIC_CI_REQUIRE_SANDBOX = "1", COSMIC_CI_EVENT = case.event,
      COSMIC_TEST_SANDBOX = "1",
      COSMIC_VERDICT_CACHE = tmp .. "/v/verdicts.db", COSMIC_BUILD_CACHE = tmp .. "/build.db" }
    local fixture = Orchestration.fixture(env, tmp .. "/tmp", tmp .. "/fixture-compiles.db",
      fixtures)
    assert(fixture["COSMIC_VERDICT_CACHE"] == fixtures, "the fixture keeps its verdicts apart")
    assert(fixture["COSMIC_TEST_SANDBOX"] == "1",
      "the fixture's workers are sandboxed where the leg's are")
    assert((fixture["COSMIC_TEST_NO_SHARED"] == nil) == case.stands, case.event)
    assert(fixture["COSMIC_BUILD_CACHE"] == tmp .. "/fixture-compiles.db")
  end
end

--- What `fixture_run` gives a fixture, on a Linux leg (its suites
--- sandboxed and required to be) and on macOS's (keyed by declaration,
--- no sandbox): one of `sandboxed_fixtures` runs as the leg's suites do
--- and keeps its verdicts in fixtures.db; any other runs unsandboxed and
--- shares none.
local function test_fixture_run_shares_only_a_sandboxed_fixtures_verdicts(tmp: string)
  local Orchestration = require("ci.orchestration")
  local legs: {string:{string:string}} = {
    linux = { COSMIC_CI_REQUIRE_SANDBOX = "1", COSMIC_TEST_SANDBOX = "1" },
    macos = { COSMIC_CI_DECLARED_KEYS = "1" },
  }
  for leg, values in pairs(legs) do
    local function env(): {string:string}
      local out: mut {string:string} = { COSMIC_CI_EVENT = "push",
        COSMIC_VERDICT_CACHE = tmp .. "/v/verdicts.db" }
      for name, value in pairs(values) do
        out[name] = value
      end
      return out
    end
    local sandboxed = Orchestration.fixture_run("runtime", env(), tmp .. "/tmp", tmp .. "/c.db")
    assert(sandboxed["COSMIC_VERDICT_CACHE"] == tmp .. "/v/fixtures.db", leg .. ": " ..
        tostring(sandboxed["COSMIC_VERDICT_CACHE"]))
    assert(sandboxed["COSMIC_TEST_NO_SHARED"] == nil, leg .. ": a push's fixture stands on nothing")
    assert(sandboxed["COSMIC_TEST_SANDBOX"] == values["COSMIC_TEST_SANDBOX"],
      leg .. ": the fixture's workers are not held as the leg's are")
    local plain = Orchestration.fixture_run("self_driven", env(), tmp .. "/tmp", tmp .. "/c.db")
    assert(plain["COSMIC_VERDICT_CACHE"] == "0" and plain["COSMIC_TEST_NO_SHARED"] == "1" and
        plain["COSMIC_TEST_SANDBOX"] == "0",
      leg .. ": an unsandboxed fixture shares verdicts")
  end
end

--- The source of the fixture module `source` with its comments taken
--- out, so a path commented out of a declaration is none of it.
local function code_of(source: string): string
  local text = Fixture.read("ci/fixtures/" .. source .. "_test.tl")
  return (text:gsub("%-%-[^\n]*", ""))
end

--- The tree paths the declaration of the fixture module `source` reads: the
--- grants of its [`Test.policy`].
local function declared_reads(source: string): {string:boolean}
  local code = code_of(source)
  local out: mut {string:boolean} = {}
  local policy = assert(code:match("\nTest%.policy%s*%(?%s*(%b{})"), source .. ": no Test.policy")
  local grants = assert(policy:match("grants%s*=%s*(%b{})"), source .. ": no grants")
  for path in grants:gmatch('path%s*=%s*"([^"]*)"') do
    out[path] = true
  end
  return out
end

--- A fixture module whose steps are bounded above the 30 s the driver gives
--- a fixture's tests (`fixture_test_timeout_s`) must give its test a limit that covers at least the longest bound, or a
--- cold run (a cache miss on a slow runner) fails the test on the clock
--- while its own steps are still inside their bounds. The module declares
--- it as `timeout` in its [`Test.policy`]; these four instead have the driver
--- give them COSMIC_TEST_TIMEOUT (see the `*_per_test_timeout_s` constants
--- in cosmic_ci/orchestration.tl).
local function test_a_fixture_limit_covers_its_longest_step_bound(tmp: string)
  local _ = tmp
  local driven: {string:boolean} = {
    fixed_point = true, self_driven = true, self_rebuild = true,
  }
  for _, entry in ipairs((assert(Fs.list("ci/fixtures")))) do
    local name = entry:match("^(.*)_test%.tl$")
    if name ~= nil and driven[name] == nil then
      local code = code_of(name)
      local longest = 0
      for seconds in code:gmatch("Clock%.seconds%((%d+)%)") do
        longest = math.max(longest, math.tointeger(tonumber(seconds)) or 0)
      end
      if longest > 30 then
        local policy = assert(code:match("\nTest%.policy%s*%(?%s*(%b{})"), name .. ": no Test.policy")
        local declared = tonumber(policy:match("timeout%s*=%s*(%d+)") or "")
        assert(declared ~= nil and declared >= longest,
          name .. ": a step is bounded at " .. tostring(longest) .. " s but the test's limit is " ..
            tostring(declared or 30) .. " s; declare `timeout` in its Test.policy")
      end
    end
  end
end

--- A sandboxed fixture's verdict is shared across runs and commits, so
--- its key must hold the parts of the product it exercises: each
--- normally declares the product's `prefix` -- its launcher, manifest and cores --
--- at the path the driver placed it, which keys the verdict by those
--- bytes, and no other launcher's or core's verdict stands for it; and
--- `product`, which checks the whole product, declares each of its
--- files, while no other declares the product's `cosmic` or `cosmic.db`,
--- which it does not run. Each
--- unsandboxed one names each variable it and its children read
--- ([`Fixture.inherited`] and the COSMIC_FIXTURE_* it requires) and
--- declares nothing else but `tool` and the host's zig cache where it needs them: nothing holds it
--- to a declaration, and it shares no verdict for one to key, but a
--- release that keys every unsandboxed run by declaration gives its
--- worker only the variables it declares. Any fixture that asks
--- ci.build_paths for a directory starts the running program on the
--- candidate's internal/build/paths.tl, and so declares `tool`: a worker run on
--- its closure alone lacks that resolver's modules.
local function test_every_sandboxed_fixture_is_keyed_by_the_product(tmp: string)
  local _ = tmp
  local Orchestration = require("ci.orchestration")
  local names: mut {string} = {}
  for _, entry in ipairs((assert(Fs.list("ci/fixtures")))) do
    local name = entry:match("^(.*)_test%.tl$")
    if name then names[#names + 1] = name end
  end
  table.sort(names)
  local sandboxed = 0
  for _, name in ipairs(names) do
    local code = code_of(name)
    if code:find("BuildPaths.", 1, true) then
      local policy = assert(code:match("\nTest%.policy%s*%(?%s*(%b{})"), name .. ": no Test.policy")
      assert(policy:find('profiles = { "cosmic" }', 1, true) and
          policy:find('{ path = "o/bin", letters = "rx" }', 1, true),
        name .. ": a fixture that starts the running program on internal/build/paths.tl does not declare tool")
    end
    if Orchestration.sandboxed_fixtures()[name] == true then
      sandboxed = sandboxed + 1
      -- Only its run sets a COSMIC_FIXTURE_* variable, and it reads files
      -- only its run places: a plain `cosmic test` in ci/ finds it n/a.
      local policy = assert(code:match("\nTest%.policy%s*%(?%s*(%b{})"), name .. ": no Test.policy")
      local requires = policy:match("requires%s*=%s*(%b{})") or ""
      assert(requires:find('"env:COSMIC_FIXTURE_[A-Z_]+"') ~= nil,
        name .. ": a sandboxed fixture requires no variable only its run sets " ..
          "(COSMIC_FIXTURE_PLACED where it reads only what was placed)")
      local host = declared_reads(name)
      assert(host["o/fixtures/product/prefix"] == true,
        name .. ": a sandboxed fixture's key does not hold the product's prefix")
      if name ~= "product" then
        for _, whole in ipairs({ "cosmic", "cosmic.db" }) do
          assert(host["o/fixtures/product/" .. whole] ~= true,
            name .. ": a sandboxed fixture that does not check the whole product declares its " ..
              whole .. ", which moves with every edit to the tool's code")
        end
      end
    else
      -- Each variable the fixture requires of the driver (COSMIC_FIXTURE_*,
      -- by its own [`Fixture.required`] or by [`Fixture.source_tree`]), and each
      -- its children inherit, is named, and no other: never the whole
      -- environment.
      local policy = code:match("\nTest%.policy%s*%(?%s*(%b{})")
      assert(policy ~= nil, name .. ": an unsandboxed fixture declares no Test.policy")
      local env = assert(policy:match("env%s*=%s*(%b{})"), name .. ": no env")
      local declared: mut {string:boolean} = {}
      for variable in env:gmatch('"([^"]*)"') do
        assert(variable ~= "*" and variable:match("^[%a][%w_]*$") ~= nil,
          name .. ": an unsandboxed fixture declares the variable " .. variable)
        declared[variable] = true
      end
      local wanted: mut {string:boolean} = {}
      for _, variable in ipairs(Fixture.inherited()) do
        wanted[variable] = true
      end
      for variable in code:gmatch('Fixture%.required%("([A-Z_]+)"%)') do
        wanted[variable] = true
      end
      if code:find("Fixture.source_tree(", 1, true) then wanted["COSMIC_FIXTURE_SOURCE"] = true end
      for variable in pairs(wanted) do
        assert(declared[variable] == true, name .. ": an unsandboxed fixture does not declare " ..
            variable .. ", which it or its children read")
      end
      for variable in pairs(declared) do
        assert(wanted[variable] == true, name .. ": an unsandboxed fixture declares " .. variable ..
            ", which neither it nor its children read")
      end
    end
  end
  local whole = declared_reads("product")
  for _, part in ipairs({ "cosmic", "hashes.sha256", "prefix", "manifest", "apps/hello",
      "apps/second", "cosmic.db", "targets.tsv" }) do
    assert(whole["o/fixtures/product/" .. part] == true,
      "product: the fixture that checks the whole product does not declare " .. part)
  end
  local listed = 0
  for _ in pairs(Orchestration.sandboxed_fixtures()) do
    listed = listed + 1
  end
  assert(sandboxed == listed and listed > 0, "a sandboxed fixture has no module")
end

--- A stand-in for the tree's tool that records its words, apart for the tree (`.ran`) and for a run in `ci/` (`.ci`).
local FAKE_TOOL <const> = "#!/bin/sh\ncase \"$PWD\" in */ci) printf '%s' \"$*\" > \"$0.ci\";; *) printf '%s' \"$*\" > \"$0.ran\";; esac\n"

--- COSMIC_CI_FORMAT=skip skips the format check on a leg, as ci.yml
--- sets on every leg but one; any other value runs it.
local function test_the_format_check_runs_unless_the_leg_skips_it(tmp: string)
  local base, project = command(tmp)
  local cases: {FormatCase} = {
    { name = "skip", switch = "skip", ok = true, ran = false },
    { name = "run", switch = "run", ok = false, ran = true },
    { name = "unset", switch = "", ok = false, ran = true },
  }
  for _, case in ipairs(cases) do
    local fake = tmp .. "/format-" .. case.name
    local runner_temp = fake .. "-runner-temp"
    local boundary = runner_temp .. "/cosmic-ci/platform/local-diagnostics/local-boundary"
    assert(Fs.mkdirs(fake .. "/o/bin"))
    assert(Fs.mkdirs(boundary))
    assert(Fs.write(boundary .. "/hashes.sha256", ""))
    assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
    assert(Fs.mkdirs(fake .. "/ci"))
    Fixture.write(fake .. "/o/bin/cosmic", FAKE_TOOL .. "exit 7\n", 493)
    local outcome = Fixture.call("format-" .. case.name, append(base, { "platform", "format" }),
      project, tmp .. "/logs", context(fake, runner_temp, {
        TARGET = "x86_64-linux-musl", COSMIC_CI_FORMAT = case.switch,
      }))
    assert(outcome.result.ok == case.ok, case.name .. ": the format phase answered " ..
        tostring(outcome.result.ok))
    local ran, _ = Fs.read(fake .. "/o/bin/cosmic.ran")
    assert((ran ~= nil) == case.ran, case.name .. ": the check ran: " .. tostring(ran))
    if case.ran then assert(ran == "check .", ran) end
    local got, _ = Fs.read(fake .. "/o/bin/cosmic.ci")
    assert(got == nil, case.name .. ": ci/ was checked apart from the tree's check")
  end
end

--- `ci/` is not checked apart: it is a part of the tree, which the tree's `cosmic check` checks, so a passing tree check
--- passes the phase with no run of the tool in `ci/`.
local function test_the_format_check_leaves_ci_to_the_trees_check(tmp: string)
  local base, project = command(tmp)
  local fake = tmp .. "/format-ci"
  local runner_temp = fake .. "-runner-temp"
  assert(Fs.mkdirs(fake .. "/o/bin"))
  assert(Fs.mkdirs(fake .. "/ci"))
  assert(Fs.mkdirs(runner_temp))
  assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
  Fixture.write(fake .. "/o/bin/cosmic", FAKE_TOOL .. 'case "$PWD" in */ci) exit 9;; esac\nexit 0\n', 493)
  local outcome = Fixture.call("format-ci", append(base, { "platform", "format" }), project, tmp .. "/logs",
    context(fake, runner_temp, { TARGET = "x86_64-linux-musl", COSMIC_CI_FORMAT = "run" }))
  assert(outcome.result.ok, "the format phase failed though the tree's check passed")
  assert(assert(Fs.read(fake .. "/o/bin/cosmic.ran")) == "check .")
  local got, _ = Fs.read(fake .. "/o/bin/cosmic.ci")
  assert(got == nil, "ci/ was checked apart: " .. tostring(got))
end

--- The format check keeps a native suite's boundary: where the suite
--- ran (its immediate snapshot is there) it runs only after the
--- boundary was checked. A job that ran no suite (ci.yml's `checked`,
--- on a light run) has neither snapshot, and the check runs.
local function test_the_format_check_waits_on_a_suites_boundary_alone(tmp: string)
  local base, project = command(tmp)
  local cases: {BoundaryCase} = {
    { name = "no-suite", immediate = false, boundary = false, ran = true },
    { name = "suite-unbounded", immediate = true, boundary = false, ran = false },
    { name = "suite-bounded", immediate = true, boundary = true, ran = true },
  }
  for _, case in ipairs(cases) do
    local fake = tmp .. "/format-boundary-" .. case.name
    local runner_temp = fake .. "-runner-temp"
    local diagnostics = runner_temp .. "/cosmic-ci/platform/local-diagnostics"
    assert(Fs.mkdirs(fake .. "/o/bin"))
    assert(Fs.mkdirs(fake .. "/ci"))
    assert(Fs.mkdirs(diagnostics))
    local kept: mut {string} = {}
    if case.immediate then kept[#kept + 1] = "local-immediate" end
    if case.boundary then kept[#kept + 1] = "local-boundary" end
    for _, snapshot in ipairs(kept) do
      assert(Fs.mkdirs(diagnostics .. "/" .. snapshot))
      assert(Fs.write(diagnostics .. "/" .. snapshot .. "/hashes.sha256", ""))
    end
    assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
    Fixture.write(fake .. "/o/bin/cosmic", FAKE_TOOL .. "exit 0\n", 493)
    local outcome = Fixture.call("format-boundary-" .. case.name, append(base, { "platform", "format" }),
      project, tmp .. "/logs", context(fake, runner_temp, {
        TARGET = "x86_64-linux-musl", COSMIC_CI_FORMAT = "run",
      }))
    assert(outcome.result.ok == case.ran, case.name .. ": the format phase answered " ..
        tostring(outcome.result.ok))
    local ran, _ = Fs.read(fake .. "/o/bin/cosmic.ran")
    assert((ran ~= nil) == case.ran, case.name .. ": the check ran: " .. tostring(ran))
  end
end

--- Every leg verifies its checked artifact (the manifest entry of its
--- checked core, as the contract's decoder reads it, and that the
--- artifact runs that core) without running a release cosmic: the
--- checked build leaves the tree's database as the tools find it, so
--- there is no rebuild to pay. Only the leg that runs the checked suite
--- (COSMIC_CI_CHECKED_SUITE) runs the checked cosmic on a file in the
--- tree, whose entry must agree with the decoder's. A leg that skips it
--- keeps none of its verdicts: a `checked.db` beside the leg's verdict
--- cache is the checked job's, and goes.
local function test_only_a_leg_that_runs_the_checked_suite_runs_the_checked_cosmic_in_the_tree(tmp: string)
  local base, project = command(tmp)
  local core = "the checked core"
  local digest = Hash.hex_sha256(core)
  local target = "x86_64-linux-musl"
  local right = "16384 " .. tostring(#core) .. " " .. digest
  local wrong = "16384 " .. tostring(#core) .. " " .. string.rep("0", 64)
  local function entry(fields: string): string
    return "printf '%s\\t%s\\t%s\\n' " .. fields .. "\n"
  end
  local function candidate(name: string, host_image: string,
                           checked: string, candidate_target: string): string, string
    local fake = tmp .. "/checked-" .. name
    local runner_temp = fake .. "-runner-temp"
    local format = runner_temp .. "/cosmic-ci/platform/contract/format"
    assert(Fs.mkdirs(fake .. "/o/bin"))
    assert(Fs.mkdirs(fake .. "/o/sanitized/bin"))
    assert(Fs.mkdirs(fake .. "/ci"))
    assert(Fs.mkdirs(format))
    assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
    assert(Fs.write(fake .. "/ci/darwin-tests.txt", "# why\ncore/d_test.tl\n"))
    assert(Fs.write(fake .. "/ci/aarch64-linux-tests.txt", "core/a_test.tl # why\n"))
    assert(Fs.write(fake .. "/o/sanitized/targets.tsv",
      "1\t1\trelease\t" .. candidate_target .. "\tLinux\tx86_64\n" ..
        "1\t2\tsanitized\tsanitized-" .. candidate_target .. "\tLinux\tx86_64\n"))
    assert(Fs.write(fake .. "/o/sanitized/cosmic-core", core))
    -- The release cosmic, which fails if run.
    Fixture.write(fake .. "/o/bin/cosmic", "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$0.ran\"\n" ..
        "exit 9\n", 493)
    -- The contract's decoder, which reads the checked artifact's entry.
    Fixture.write(format .. "/format-test-" .. candidate_target, "#!/bin/sh\n" ..
        "case \"$1 $2\" in '--inspect '*/o/sanitized/bin/cosmic) ;; *) exit 9 ;; esac\n" ..
        "printf '%s\\n' 'prefix 32768 manifest 28672 4096 database 32768 0 entries 2' " ..
        "'entry 1 1 1 0 16384 1 " .. string.rep("1", 64) .. " 1 " .. string.rep("1", 64) .. "' " ..
        "'entry 1 2 1 0 16384 " .. tostring(#core) .. " " .. digest .. " " .. tostring(#core) .. " " ..
        digest .. "'\n", 493)
    -- The checked artifact: a script that prints for each run what the
    -- tool would print, `tool.tl entry` with `checked`, its core at the
    -- first aligned offset past it. Its `-e` accepts only a chunk that prints
    -- the three keys, in order.
    local script = "#!/bin/sh\nprintf '%s\\n' \"$1\" >> \"$0.ran\"\n" ..
      "if [ \"$1\" = -e ]; then case \"$2\" in " ..
      "*\"print(Store.meta('runtime_context'), Store.meta('host'), Store.meta('host_image'))\"*) ;; " ..
      "*) exit 9 ;; esac\n" ..
      "printf '%s\\t%s\\t%s\\n' portable-v1 " .. candidate_target .. " " .. host_image .. "; exit 0; fi\n" ..
      "if [ \"$1\" = test ]; then " ..
      "if [ \"" .. candidate_target .. "\" = aarch64-macos ]; then " ..
      "[ \"$*\" = 'test --all core/socket_sigpipe_checked_test.tl core/d_test.tl' ] || exit 9; fi\n" ..
      "if [ \"" .. candidate_target .. "\" = aarch64-linux-musl ]; then " ..
      "[ \"$*\" = 'test --all core/a_test.tl' ] || exit 9; fi\n" ..
      "printf '%s\\n' \"$*|${COSMIC_TEST_NO_SHARED-unset}\" >> \"$0.argv\"\n" ..
      "printf '%s\\n' " ..
      "'test: key parts: host kernel 01, host 02, system , runtime 04, compiler 05, harness 06' " ..
      "'test: 7 tests passed in 2 modules; 3 ran, 4 stood, 55 ms; sandboxed'; exit 0; fi\n" ..
      entry(checked) .. "exit 0\n"
    Fixture.write(fake .. "/o/sanitized/bin/cosmic",
      script .. string.rep("#", 16384 - #script) .. core, 493)
    return fake, runner_temp
  end
  local record Case
    name: string
    target: string
    switch: string
    image: string
    checked: string
    ok: boolean
    ran: string
    removed: boolean
    event?: string
    argv?: string
  end
  local cases: {Case} = {
    { name = "skip", target = target, switch = "skip", image = digest, checked = right,
      ok = true, ran = "-e\n", removed = true },
    { name = "macos-skip", switch = "skip", image = digest, checked = right,
      target = "aarch64-macos", ok = true, ran = "-e\ntest\n", removed = true },
    { name = "aarch64-linux-skip", switch = "skip", image = digest, checked = right,
      target = "aarch64-linux-musl", ok = true, ran = "-e\ntest\n", removed = true },
    { name = "run", target = target, switch = "run", image = digest, checked = right,
      ok = true, ran = "-e\n/tool.tl\ntest\n", removed = false, argv = "test --census --all|1\n" },
    -- The sandboxed push of ci.yml's `checked` job stands on its verdicts.
    { name = "run-standing", target = target, switch = "run", image = digest, checked = right,
      ok = true, ran = "-e\n/tool.tl\ntest\n", removed = false, argv = "test --census|unset\n",
      event = "push" },
    { name = "another-core", target = target, switch = "skip", image = string.rep("0", 64),
      checked = right, ok = false, ran = "-e\n", removed = false },
    { name = "checked-disagrees", target = target, switch = "run", image = digest,
      checked = wrong, ok = false, ran = "-e\n/tool.tl\n", removed = false },
  }
  for _, case in ipairs(cases) do
    local selected_target = case.target
    local fake, runner_temp = candidate(case.name, case.image, case.checked, selected_target)
    local verdicts = runner_temp .. "/verdicts"
    assert(Fs.mkdirs(verdicts))
    assert(Fs.write(verdicts .. "/verdicts.db", "native\n"))
    assert(Fs.write(verdicts .. "/checked.db", "checked\n"))
    local outcome = Fixture.call("checked-" .. case.name, append(base, { "platform", "checked" }),
      project, tmp .. "/logs", context(fake, runner_temp, {
        TARGET = selected_target, COSMIC_CI_CHECKED_SUITE = case.switch,
        COSMIC_CI_EVENT = case.event or "",
        COSMIC_CI_REQUIRE_SANDBOX = if case.event then "1" else "" end,
        COSMIC_VERDICT_CACHE = verdicts .. "/verdicts.db",
      }))
    assert(outcome.result.ok == case.ok, case.name .. ": the checked phase answered " ..
        tostring(outcome.result.ok) .. ": " .. Fixture.read(outcome.err))
    assert(assert(Fs.read(verdicts .. "/verdicts.db")) == "native\n", case.name .. ": the native verdicts moved")
    local got, _ = Fs.read(verdicts .. "/checked.db")
    assert((got == nil) == case.removed,
      case.name .. ": the checked verdicts were " .. (if case.removed then "kept" else "removed" end))
    local ran, _ = Fs.read(fake .. "/o/sanitized/bin/cosmic.ran")
    if ran then ran = ran:gsub("[^\n]*/test/portable/tool%.tl", "/tool.tl") end
    assert(ran == case.ran, case.name .. ": the checked cosmic ran: " .. tostring(ran))
    local released, _ = Fs.read(fake .. "/o/bin/cosmic.ran")
    assert(released == nil, case.name .. ": the release cosmic ran: " .. tostring(released))
    if case.argv ~= nil then
      local argv, _ = Fs.read(fake .. "/o/sanitized/bin/cosmic.argv")
      assert(argv == case.argv, case.name .. ": the suite ran as: " .. tostring(argv))
    end
    -- The suite that ran wrote its row, with what its output said.
    local db = assert(Sqlite.open(runner_temp .. "/cosmic-ci/operations.db"))
    local rows = State.suite_rows(db)
    assert(db:close())
    if case.argv ~= nil then
      assert(#rows == 1, case.name .. ": " .. tostring(#rows) .. " suite rows")
      local row = rows[1]
      assert(assert(row).worker == "worker" and row.phase == "checked" and row.suite == "checked")
      assert(row.status == "pass" and row.exit_code == 0 and row.tests == 7)
      assert(row.ran == 3 and row.stood == 4 and row.elapsed_ms == 55)
      local parts = assert(row.parts)
      assert(parts["runtime"] == "04" and parts["harness"] == "06" and parts["system"] == "")
    else
      assert(#rows == 0, case.name .. ": a suite that did not run wrote a row")
    end
  end
end

--- ci.yml's `checked` job runs the checked suite apart from every leg:
--- `boot` builds the cores and boots, and runs no native suite;
--- `checked-build` then builds the checked core and the target's format
--- decoder, and lays the decoder out where assemble's format-contract
--- fixture would, in the contract, for the `checked` phase to read.
local function test_the_checked_job_boots_and_builds_what_the_checked_phase_reads(tmp: string)
  local base, project = command(tmp)
  local target = "x86_64-linux-musl"
  local fake = tmp .. "/checked-job"
  local runner_temp = fake .. "-runner-temp"
  assert(Fs.mkdirs(fake .. "/bin"))
  assert(Fs.mkdirs(runner_temp))
  assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
  -- bin/zig logs each build, and leaves what it names.
  Fixture.write(fake .. "/bin/zig", "#!/bin/sh\nmkdir -p o\nprintf '%s\\n' \"$*\" >> o/zig.ran\n" ..
      "case \"$*\" in\n" ..
      "'build cores boot -Dboot-cores=all') mkdir -p o/bin && printf '#!/bin/sh\\necho ran >> \"$0.ran\"\\n' > o/bin/cosmic && " ..
      "chmod 755 o/bin/cosmic ;;\n" ..
      "'build sanitized -Dboot-cores=all') mkdir -p o/sanitized/bin ;;\n" ..
      "'build portable-format-" .. target .. "') mkdir -p o/portable-fixture/format && " ..
      "printf decoder > o/portable-fixture/format/format-test-" .. target .. " ;;\n" ..
      "*) exit 9 ;;\nesac\n", 493)
  local env = context(fake, runner_temp, { TARGET = target })
  for _, phase in ipairs({ "boot", "checked-build" }) do
    local outcome = Fixture.call("checked-job-" .. phase, append(base, { "platform", phase }),
      project, tmp .. "/logs", env)
    assert(outcome.result.ok, phase .. " failed: " .. Fixture.read(outcome.err))
  end
  assert(assert(Fs.read(fake .. "/o/zig.ran")) == "build cores boot -Dboot-cores=all\nbuild sanitized -Dboot-cores=all\n" ..
      "build portable-format-" .. target .. "\n", tostring((assert(Fs.read(fake .. "/o/zig.ran")))))
  local got, _ = Fs.read(fake .. "/o/bin/cosmic.ran")
  assert(got == nil, "boot ran the native suite")
  local decoder = runner_temp .. "/cosmic-ci/platform/contract/format/format-test-" .. target
  assert(assert(Fs.read(decoder)) == "decoder", "the decoder is not where the checked phase reads it")
  local st = assert(Fs.stat(decoder))
  assert(st.mode & 0x49 == 0x49, "the decoder is not executable: " .. tostring(st.mode))
  local db = assert(Sqlite.open(runner_temp .. "/cosmic-ci/operations.db"))
  assert(#State.suite_rows(db) == 0, "a suite ran")
  assert(db:close())
  -- Again on the same work directory, it refuses to lay over a decoder.
  local again = Fixture.call("checked-job-again", append(base, { "platform", "checked-build" }),
    project, tmp .. "/logs", env)
  assert(not again.result.ok, "checked-build laid a decoder over another")
end

--- `assemble` runs again on a work directory where an earlier attempt failed or ended: what it makes goes first, the
--- unpacked source's build directory with it. What other phases left stays.
local function test_assemble_clears_what_an_earlier_attempt_left(tmp: string)
  local base, project = command(tmp)
  local fake = tmp .. "/again"
  local runner_temp = fake .. "-runner-temp"
  local work = runner_temp .. "/cosmic-ci/platform"
  assert(Fs.mkdirs(fake .. "/bin"))
  assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
  -- It stops the phase at its first step after the clearing.
  Fixture.write(fake .. "/bin/verify-codesign", "#!/bin/sh\nexit 9\n", 493)
  local made = { "product/cosmic", "product-setup/logs/out", "contract/format/program", "contract/launcher/launcher",
    "launcher-setup/logs/out", "prebuilt/targets.tsv", "runtime/old.db", "runtime-setup/logs/out",
    "portable-source/AGENTS.md", "portable-source.tar",
    "portable-diagnostics/cosmic-portable" }
  local kept = { "local-diagnostics/local-test.out", "suite-cores/core" }
  local env = context(fake, runner_temp, { TARGET = "x86_64-linux-musl", COSMIC_CI_FORMAT = "skip" })
  -- The tree's resolver names a build directory outside the source it builds, and only of a source that is there.
  local built = tmp .. "/built"
  assert(Fs.write(fake .. "/internal/build/paths.tl", "local Fs = require(\"cosmic.fs\")\nlocal record Paths\n" ..
      "  main: function(argv: {string}): integer\nend\nfunction Paths.main(argv: {string}): integer\n" ..
      "  local root = assert(Fs.absolute(assert(argv[1])))\n" ..
      "  assert(Fs.put(Fs.stdout, \"" .. built .. "/\" .. Fs.basename(root) .. \"\\n\"))\n  return 0\nend\nreturn Paths\n"))
  for _, list in ipairs({ made, kept }) do
    for _, name in ipairs(list) do
      assert(Fs.mkdirs(Fs.dirname(work .. "/" .. name)))
      assert(Fs.write(work .. "/" .. name, "left"))
    end
  end
  -- The second attempt finds no source, as after a new `build`, and the build directory of one.
  for attempt = 1, 2 do
    assert(Fs.mkdirs(built .. "/portable-source"))
    assert(Fs.write(built .. "/portable-source/build.db", "left"))
    local outcome = Fixture.call("assemble-again", append(base, { "platform", "assemble" }), project, tmp .. "/logs", env)
    assert(outcome.result.code == 9, tostring(outcome.result.code) .. ": " .. Fixture.read(outcome.err))
    assert(not assert(Fs.status(built .. "/portable-source")).exists,
      "attempt " .. tostring(attempt) .. " kept the source's build directory")
  end
  for _, name in ipairs(made) do
    assert(not assert(Fs.status(work .. "/" .. name)).exists, "assemble kept an earlier attempt's " .. name)
  end
  for _, name in ipairs(kept) do
    assert(assert(Fs.status(work .. "/" .. name)).exists, "assemble removed " .. name)
  end
end

--- The native suite (`build`) writes its row, with what its output
--- said; where the row cannot be written -- here an operations database
--- whose suite_runs table has another shape -- the suite's own status
--- still decides the phase, which passes, and says so on stderr.
local function test_the_native_suite_writes_its_row_and_a_lost_row_fails_nothing(tmp: string)
  local base, project = command(tmp)
  local cases: {NativeCase} = { { name = "rows", broken = false }, { name = "broken", broken = true } }
  for _, case in ipairs(cases) do
    local fake = tmp .. "/native-" .. case.name
    local runner_temp = fake .. "-runner-temp"
    assert(Fs.mkdirs(fake .. "/bin"))
    assert(Fs.mkdirs(fake .. "/ci/testdata/portable"))
    assert(Fs.mkdirs(runner_temp .. "/cosmic-ci"))
    assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
    assert(Fs.write(fake .. "/ci/testdata/portable/work_db_integrity.tl", "\n"))
    -- bin/zig's boot leaves a cosmic whose suite says its figures, and
    -- which passes the integrity check.
    Fixture.write(fake .. "/bin/zig", "#!/bin/sh\nmkdir -p o/bin\nprintf db > o/build.db\n" ..
        "cat > o/bin/cosmic <<'EOF'\n#!/bin/sh\n" ..
        "if [ \"$1 $2\" = \"test --census\" ]; then printf '%s\\n' " ..
        "'test: key parts: host kernel 01, host 02, system 03, runtime 04, compiler 05, harness 06' " ..
        "'test: 9 tests passed in 2 modules; 5 ran, 4 stood, 77 ms; sandboxed'; fi\nexit 0\nEOF\n" ..
        "chmod 755 o/bin/cosmic\n", 493)
    local database = runner_temp .. "/cosmic-ci/operations.db"
    if case.broken then
      local db = assert(Sqlite.open(database, { writable = true }))
      assert(db:exec("CREATE TABLE suite_runs (id INTEGER PRIMARY KEY)"))
      assert(db:close())
    end
    local outcome = Fixture.call("native-" .. case.name, append(base, { "platform", "build" }),
      project, tmp .. "/logs", context(fake, runner_temp, { TARGET = "x86_64-linux-musl",
        TMPDIR = tmp }))
    local err = Fixture.read(outcome.err)
    assert(outcome.result.ok, case.name .. ": the build phase failed: " .. err)
    if not case.broken then
      -- The suite and its boundary run again by name on the same work directory, where the old boundary is gone until
      -- its phase runs: it would vouch for the new suite's database.
      local environment = context(fake, runner_temp, { TARGET = "x86_64-linux-musl", TMPDIR = tmp })
      local boundary = runner_temp .. "/cosmic-ci/platform/local-diagnostics/local-boundary"
      for _, phase in ipairs({ "local-boundary", "local-boundary", "local-suite" }) do
        local again = Fixture.call("native-again", append(base, { "platform", phase }), project, tmp .. "/logs", environment)
        assert(again.result.ok, phase .. " again: " .. Fixture.read(again.err))
        assert(assert(Fs.status(boundary)).exists == (phase == "local-boundary"), phase .. ": the boundary's snapshot")
      end
    end
    local db = assert(Sqlite.open(database))
    if case.broken then
      local count = assert(db:rows("SELECT COUNT(*) FROM suite_runs"))
      assert(assert(count[1]):integer(1) == 0, case.name .. ": " .. tostring(assert(count[1]):integer(1)) .. " rows")
      assert(err:find("local suite: row not recorded", 1, true), err)
    else
      local rows = State.suite_rows(db)
      assert(#rows == 2, case.name .. ": " .. tostring(#rows) .. " suite rows")
      local row = rows[1]
      assert(assert(row).suite == "local" and row.phase == "build" and row.status == "pass")
      assert(row.exit_code == 0 and row.tests == 9 and row.ran == 5 and row.stood == 4)
      assert(row.elapsed_ms == 77 and row.sandbox == "sandboxed")
      local parts = assert(row.parts)
      assert(parts["runtime"] == "04" and parts["harness"] == "06")
    end
    local phases = assert(db:rows("SELECT phase, status FROM operation_events " ..
        "WHERE event = 'complete' AND phase IN ('local suite', 'platform: build') ORDER BY id"))
    assert(#phases == (if case.broken then 2 else 3 end) and assert(phases[1]):text(2) == "success" and assert(phases[2]):text(2) == "success",
      case.name .. ": the phases did not succeed")
    assert(db:close())
  end
end

--- ci.yml's platform legs on a full run, by name.
local function full_run_legs(): {string: {string: string}}
  local entries, why = Shape.decode_into(Jobs.platform("full"), Shape.list(Shape.map(Shape.string)))
  assert(entries ~= nil, tostring(why))
  local legs: mut {string: {string: string}} = {}
  for _, entry in ipairs(entries) do
    legs[assert(entry["name"])] = entry
  end
  return legs
end

--- The checked core's suite runs on no leg of ci.yml's platform job
--- (COSMIC_CI_CHECKED_SUITE=skip) but whole in a job of its own, beside the
--- legs, `checked` (phase `checked`), and the whole suite on a checked run
--- in the same job's other phase, `narrowing`. Each runs the phases that build what it reads: run after a
--- leg's own suites, the suite would make that leg the run's longest. The
--- format check, which gives the same verdict on every leg, runs on one,
--- linux-x86_64, in a step of its own (COSMIC_CI_FORMAT=run there alone),
--- and every leg's assemble skips it.
local function test_the_checked_suite_runs_in_jobs_of_its_own_and_the_format_check_on_one_leg()
  local text = assert(Fs.read(".github/workflows/ci.yml"))
  local jobs = CiWorkflow.parse(text).jobs
  local platform = assert(jobs["platform"])
  local env = assert(platform.env)
  assert(env["COSMIC_CI_CHECKED_SUITE"] == "skip", "a leg runs the checked suite: " ..
      tostring(env["COSMIC_CI_CHECKED_SUITE"]))
  assert(env["COSMIC_CI_FORMAT"] == "skip", "a leg's assemble checks the format: " .. tostring(env["COSMIC_CI_FORMAT"]))
  local formats = 0
  for _, step in ipairs(assert(platform.steps)) do
    local run = step.run or ""
    if run:find("cosmic-ci platform format", 1, true) ~= nil then
      formats = formats + 1
      -- linux-x86_64's, on every run but the daily one, whose commit the
      -- train checked.
      assert(step["if"] == "matrix.leg == 'linux-x86_64' && (matrix.part == 'all' || matrix.part == 'check') && " ..
          "github.event.schedule != '41 3 * * 1-6'" and assert(step.env)["COSMIC_CI_FORMAT"] == "run",
        "the format check runs on another leg, or is skipped: " .. tostring(step["if"]))
    end
  end
  assert(formats == 1, "the legs check the format in " .. tostring(formats) .. " steps")
  local function phases_of(job: CiWorkflow.Job): string
    local phases: mut {string} = {}
    for _, step in ipairs(assert(job.steps)) do
      local run = step.run
      local phase: string?
      if run ~= nil then phase = run:match("cosmic%-ci platform ([%w-]+)$") end
      if phase ~= nil then phases[#phases + 1] = phase end
    end
    return table.concat(phases, " ")
  end
  local checked = assert(jobs["checked"], "ci.yml has no checked job")
  assert(assert(checked.env)["COSMIC_CI_CHECKED_SUITE"] == "run", "the checked job does not run the checked suite")
  -- Each phase (`matrix.phase`) runs its own: the checked suite on the checked core, or the narrowing suite.
  assert(phases_of(checked) == "boot checked-build checked checked-narrowing",
    "the checked job runs the phases " .. phases_of(checked))
  for _, gone in ipairs({ "format", "narrowing", "checked-shard", "checked-narrowing", "checked-narrowing-merge", "seed", "reuse" }) do
    assert(jobs[gone] == nil, "ci.yml has a job " .. gone)
  end
end

--- ci.yml's platform job's legs, by name, and its environment.
local function platform_legs_and_env(): {string: {string: string}}, {string: string}
  local text = assert(Fs.read(".github/workflows/ci.yml"))
  local platform = assert(CiWorkflow.parse(text).jobs["platform"])
  return full_run_legs(), assert(platform.env)
end

--- The fixed-point regression, the slowest fixture on every leg, runs
--- only on the weekly scheduled run, Sunday's, and on a dispatch that
--- asks for it with `fixed_point` (COSMIC_CI_FIXED_POINT).
local function test_the_fixed_point_fixture_runs_on_the_weekly_run_and_when_asked()
  local _, env = platform_legs_and_env()
  local value = assert(env["COSMIC_CI_FIXED_POINT"], "ci.yml's platform job sets no COSMIC_CI_FIXED_POINT")
  assert(value == "${{ (github.event.schedule == '41 3 * * 0' || inputs.fixed_point) && 'run' || 'skip' }}",
    "the fixed-point fixture runs on more than the weekly run and an asking dispatch, or not on them: " .. value)
end

--- Every whole leg runs the
--- portable suite: no switch skips it (COSMIC_CI_PORTABLE_SUITE), and the four legs
--- are a glibc and a musl x86-64 host, a Linux and a macOS aarch64 one.
local function test_every_leg_runs_the_portable_suite()
  local legs, env = platform_legs_and_env()
  assert(env["COSMIC_CI_PORTABLE_SUITE"] == nil, "a leg skips the portable suite")
  local names: mut {string} = {}
  for name in pairs(legs) do
    names[#names + 1] = name
  end
  table.sort(names)
  assert(table.concat(names, " ") == "alpine-x86_64 linux-aarch64 linux-x86_64 macos-aarch64", table.concat(names, " "))
  assert(assert(assert(legs["alpine-x86_64"])["image"]):find("alpine", 1, true) ~= nil and
      assert(assert(legs["linux-x86_64"])["image"]):find("alpine", 1, true) == nil and
      assert(legs["macos-aarch64"])["image"] == "", "the legs' hosts")
end

--- A leg that skips the portable suite (COSMIC_CI_PORTABLE_SUITE=skip)
--- starts no suite and says so, still records the artifact's digest
--- that attest compares, and its boundary, with no suite's database or
--- cache to hold, passes.
local function test_a_leg_that_skips_the_portable_suite_still_attests(tmp: string)
  local base, project = command(tmp)
  local fake = tmp .. "/portable-skip"
  local runner_temp = fake .. "-runner-temp"
  local work = runner_temp .. "/cosmic-ci/platform"
  local diagnostics = work .. "/portable-diagnostics"
  assert(Fs.mkdirs(fake))
  assert(Fs.mkdirs(diagnostics))
  assert(Fs.mkdirs(work .. "/portable-source"))
  assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
  local executable = diagnostics .. "/cosmic-portable"
  local seen = fake .. "-seen"
  Fixture.write(executable, "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$SEEN\"\nexit 0\n", 493)
  local digest = Hash.hex_sha256((assert(Fs.read(executable)))) .. "\n"
  assert(Fs.write(diagnostics .. "/portable-artifact.before.sha256", digest))
  for _, phase in ipairs({ "portable", "portable-boundary" }) do
    local outcome = Fixture.call("portable-skip-" .. phase,
      append(base, { "platform", phase, "success" }), project, tmp .. "/logs",
      context(fake, runner_temp, {
        TARGET = "x86_64-linux-musl", SEEN = seen, COSMIC_CI_EVENT = "push",
        COSMIC_CI_PORTABLE_SUITE = "skip",
        COSMIC_VERDICT_CACHE = runner_temp .. "/verdicts/verdicts.db",
        XDG_CACHE_HOME = tmp .. "/cache",
      }))
    local err = Fixture.read(outcome.err)
    assert(outcome.result.ok, phase .. ": failed: " .. err)
    assert(err:find(": skipped on this leg (COSMIC_CI_PORTABLE_SUITE=skip)", 1, true) ~= nil,
      phase .. ": " .. err)
  end
  local ran, _ = Fs.read(seen)
  assert(ran == nil, "a skipped portable suite ran the artifact: " .. tostring(ran))
  assert(assert(Fs.read(diagnostics .. "/portable-artifact.after.sha256")) == digest,
    "a skipped portable suite recorded no digest for attest")
  local immediate, _ = Fs.read(diagnostics .. "/portable-immediate/hashes.sha256")
  local boundary, _ = Fs.read(diagnostics .. "/portable-boundary/hashes.sha256")
  assert(immediate == nil and boundary == nil,
    "a skipped portable suite snapshotted a database")
end

--- A gating suite's workers are given none of what names the run --
--- GitHub's GITHUB_*, RUNNER_* and ACTIONS_*, CI, systemd's per-unit
--- variables, the container's HOSTNAME, the driver's own COSMIC_CI_*
--- switches -- so a test that declares a variable among them is keyed the
--- same from run to run and can stand on an earlier run's verdict. The rest reaches them: PATH, HOME, the proxy
--- and certificate variables, COSMIC_CI_REQUIRE_SANDBOX, which a test
--- reads, and what the driver sets. What the suite does is still decided
--- from the driver's own environment: a Linux push's run stands on
--- verdicts (no --all) though COSMIC_CI_EVENT does not reach the suite.
local function test_a_suite_is_given_nothing_that_names_the_run(tmp: string)
  local base, project = command(tmp)
  local fake = tmp .. "/fake"
  assert(Fs.mkdirs(fake .. "/bin"))
  assert(Fs.mkdirs(fake .. "/ci/testdata/portable"))
  assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
  assert(Fs.write(fake .. "/ci/testdata/portable/work_db_integrity.tl", "\n"))
  local seen = tmp .. "/seen"
  Fixture.write(fake .. "/bin/zig", [[#!/bin/sh
mkdir -p o/bin
printf 'db' > o/build.db
cat > o/bin/cosmic <<'SCRIPT'
#!/bin/sh
if [ "$1" = test ]; then printf '%s\n' "$*" > "$SEEN.words"; env > "$SEEN.env"; fi
exit 0
SCRIPT
chmod 755 o/bin/cosmic
]], 493)
  local runner_temp = tmp .. "/runner-temp"
  assert(Fs.mkdirs(runner_temp))
  local outcome = Fixture.call("forgets-run", append(base, { "platform", "build" }),
    project, tmp .. "/logs", context(fake, runner_temp, {
      TARGET = "x86_64-linux-musl", SEEN = seen,
      GITHUB_RUN_ID = "36306898411", GITHUB_SHA = "0123abcd",
      GITHUB_STEP_SUMMARY = runner_temp .. "/summary.md",
      RUNNER_NAME = "GitHub Actions 12", RUNNER_TRACKING_ID = "github_1f2e",
      ACTIONS_RUNTIME_TOKEN = "token", CI = "true", INVOCATION_ID = "abc",
      JOURNAL_STREAM = "8:1234", HOSTNAME = "4f1c2d3e5a6b",
      COSMIC_CI_SCOPE = "light", COSMIC_CI_EVENT = "push",
      COSMIC_CI_CHECKED_SUITE = "skip", COSMIC_CI_REQUIRE_SANDBOX = "1",
      HOME = "/home/runner", HTTPS_PROXY = "http://proxy:3128",
      SSL_CERT_FILE = "/etc/ssl/cert.pem", XDG_CACHE_HOME = tmp .. "/cache",
    }))
  assert(outcome.result.ok, "the build failed: " .. Fixture.read(outcome.err))
  local env: mut {string:string} = {}
  for line in (assert(Fs.read(seen .. ".env"))):gmatch("[^\n]+") do
    local name, value = line:match("^([^=]+)=(.*)$")
    if name ~= nil and value ~= nil then env[name] = value end
  end
  for name in pairs(env) do
    assert(not (name:match("^GITHUB_") or name:match("^RUNNER_") or
      name:match("^ACTIONS_")), "the suite was given " .. name)
    assert(name == "COSMIC_CI_REQUIRE_SANDBOX" or not name:match("^COSMIC_CI_"),
      "the suite was given " .. name)
  end
  for _, name in ipairs({ "CI", "INVOCATION_ID", "JOURNAL_STREAM", "HOSTNAME" }) do
    assert(env[name] == nil, "the suite was given " .. name)
  end
  for name, value in pairs({ COSMIC_CI_REQUIRE_SANDBOX = "1", HOME = "/home/runner",
      HTTPS_PROXY = "http://proxy:3128", SSL_CERT_FILE = "/etc/ssl/cert.pem",
      XDG_CACHE_HOME = tmp .. "/cache", TARGET = "x86_64-linux-musl",
      COSMIC_WORKER = "worker", FUZZ_ITERS = "0", COSMIC_TEST_SANDBOX = "1" }) do
    assert(env[name] == value, name .. " did not reach the suite: " .. tostring(env[name]))
  end
  assert(env["PATH"] ~= nil and env["PATH"] ~= "", "PATH did not reach the suite")
  -- The cores cache the portable suite is given too, so the two key their workers alike.
  local cores = env["COSMIC_PORTABLE_CACHE"] or ""
  assert(cores:sub(-#"/runner-temp/cosmic-ci/platform/suite-cores") == "/runner-temp/cosmic-ci/platform/suite-cores",
    "the native suite's cores cache: " .. tostring(env["COSMIC_PORTABLE_CACHE"]))
  assert(env["COSMIC_TEST_NO_SHARED"] == nil, "a Linux push's suite stands on shared verdicts")
  assert(assert(Fs.read(seen .. ".words")) == "test --census\n", "a Linux push's suite ran --all")
end

--- The portable suite stands on verdicts where the other suites do --
--- a Linux leg's push or pull request run -- on the local suite's file
--- ([`ci.orchestration.suite_verdicts`]); where
--- they do not (main's scheduled run), it runs every test.
local function test_the_portable_suite_stands_on_the_local_suites_verdicts(tmp: string)
  local base, project = command(tmp)
  local cases: {PortableCase} = {
    { event = "pull_request", words = "test --census\n", shared = false },
    { event = "push", words = "test --census\n", shared = false },
    { event = "schedule", words = "test --census --all\n", shared = true },
  }
  for _, case in ipairs(cases) do
    local fake = tmp .. "/portable-" .. case.event
    local runner_temp = fake .. "-runner-temp"
    local work = runner_temp .. "/cosmic-ci/platform"
    local diagnostics = work .. "/portable-diagnostics"
    local fresh = work .. "/portable-source"
    assert(Fs.mkdirs(fake))
    assert(Fs.mkdirs(diagnostics))
    assert(Fs.mkdirs(fresh .. "/o"))
    assert(Fs.mkdirs(fresh .. "/ci/testdata/portable"))
    assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
    build_resolver(fresh)
    assert(Fs.write(fresh .. "/o/build.db", "db"))
    assert(Fs.write(fresh .. "/ci/testdata/portable/work_db_integrity.tl", "\n"))
    local executable = diagnostics .. "/cosmic-portable"
    Fixture.write(executable, [[#!/bin/sh
if [ "$1" = test ]; then printf '%s\n' "$*" > "$SEEN.words"; env > "$SEEN.env"; fi
exit 0
]], 493)
    assert(Fs.write(diagnostics .. "/portable-artifact.before.sha256",
      Hash.hex_sha256((assert(Fs.read(executable)))) .. "\n"))
    local seen = fake .. "-seen"
    local outcome = Fixture.call("portable-" .. case.event,
      append(base, { "platform", "portable" }), project, tmp .. "/logs",
      context(fake, runner_temp, {
        TARGET = "x86_64-linux-musl", SEEN = seen,
        COSMIC_CI_EVENT = case.event, COSMIC_CI_REQUIRE_SANDBOX = "1",
        -- As on a leg that runs it, whatever the leg running this test sets.
        COSMIC_CI_PORTABLE_SUITE = "run",
        COSMIC_VERDICT_CACHE = runner_temp .. "/verdicts/verdicts.db",
        XDG_CACHE_HOME = tmp .. "/cache",
      }))
    assert(outcome.result.ok, case.event .. ": the portable phase failed: " ..
        Fixture.read(outcome.err))
    assert(assert(Fs.read(seen .. ".words")) == case.words, case.event .. ": " ..
        tostring((assert(Fs.read(seen .. ".words")))))
    local env: mut {string:string} = {}
    for line in (assert(Fs.read(seen .. ".env"))):gmatch("[^\n]+") do
      local name, value = line:match("^([^=]+)=(.*)$")
      if name ~= nil and value ~= nil then env[name] = value end
    end
    assert(env["COSMIC_VERDICT_CACHE"] == runner_temp .. "/verdicts/verdicts.db",
      case.event .. ": " .. tostring(env["COSMIC_VERDICT_CACHE"]))
    -- The native suite's cores cache (test_a_suite_is_given_nothing_that_names_the_run).
    -- The work directory as the driver resolves it, so by its tail.
    local cores = env["COSMIC_PORTABLE_CACHE"] or ""
    local tail = "/portable-" .. case.event .. "-runner-temp/cosmic-ci/platform/suite-cores"
    assert(cores:sub(-#tail) == tail,
      case.event .. ": the portable suite's cores cache: " .. tostring(env["COSMIC_PORTABLE_CACHE"]))
    assert((env["COSMIC_TEST_NO_SHARED"] == "1") == case.shared,
      case.event .. ": COSMIC_TEST_NO_SHARED=" .. tostring(env["COSMIC_TEST_NO_SHARED"]))
  end
end

--- The self-driven fixture's boot of the tree by the product runs unless ci.yml says skip (a pull request, a train), and a
--- value it does not know fails the phase rather than run or skip it unasked.
local function test_the_self_boot_runs_unless_ci_skips_it()
  local Orchestration = require("ci.orchestration")
  assert(Orchestration.self_boot({}) == "run" and Orchestration.self_boot({ COSMIC_CI_SELF_BOOT = "" }) == "run")
  assert(Orchestration.self_boot({ COSMIC_CI_SELF_BOOT = "skip" }) == "skip")
  assert(Orchestration.self_boot({ COSMIC_CI_SELF_BOOT = "run" }) == "run")
  Test.raises(function() Orchestration.self_boot({ COSMIC_CI_SELF_BOOT = "Skip" }) end, "must be run or skip")
end

--- A train's checked jobs each run a share of the checked suite (COSMIC_CI_CHECKED_SHARD, ci.yml's
--- `checked`), and every other run the whole suite, whose run alone checks the C functions.
local function test_a_share_of_the_checked_suite_runs_only_its_share()
  local Orchestration = require("ci.orchestration")
  local words = { "cosmic", "test", "--census" }
  assert(table.concat(Orchestration.with_share(words, "2/2"), " ") == "cosmic test --census --shard 2/2")
  assert(Orchestration.with_share(words, nil) == words and Orchestration.with_share(words, "") == words,
    "a whole run is given a share")
  assert(#words == 3, "the share was added to the caller's words")
end

--- A share of the checked suite writes the C functions its tests did not enter under the runner's temporary
--- directory, one file a share, for the `ci` gate's join; a whole run, which checks them itself, writes none.
local function test_a_share_names_where_it_writes_what_it_did_not_enter()
  local Orchestration = require("ci.orchestration")
  assert(Orchestration.checked_unentered("2/3", "/tmp/r") == "/tmp/r/checked-unentered/share-2.txt")
  assert(Orchestration.checked_unentered(nil, "/tmp/r") == nil)
  assert(Orchestration.checked_unentered("2/3", nil) == nil)
  assert(Orchestration.checked_unentered("two", "/tmp/r") == nil)
end

--- The checked suite and the others alike ([`suite_run`]): the words are
--- decided on the driver's environment, then what names the run is
--- forgotten and the rest is kept.
local function test_a_suite_run_forgets_the_run_after_deciding_its_words()
  local words, env = suite_run({
    GITHUB_RUN_ID = "1", RUNNER_NAME = "r", ACTIONS_RUNTIME_TOKEN = "t",
    CI = "true", HOSTNAME = "4f1c", COSMIC_CI_SCOPE = "light",
    COSMIC_CI_EVENT = "push", COSMIC_CI_REQUIRE_SANDBOX = "1",
    HOME = "/home/runner", COSMIC_WORKER = "w",
  })
  assert(table.concat(words, " ") == "test", "a Linux push's run ran --all")
  for _, name in ipairs({ "GITHUB_RUN_ID", "RUNNER_NAME", "ACTIONS_RUNTIME_TOKEN",
      "CI", "HOSTNAME", "COSMIC_CI_SCOPE", "COSMIC_CI_EVENT" }) do
    assert(env[name] == nil, "the suite was given " .. name)
  end
  assert(env["COSMIC_CI_REQUIRE_SANDBOX"] == "1" and env["HOME"] == "/home/runner" and
      env["COSMIC_WORKER"] == "w" and env["FUZZ_ITERS"] == "0")
  local all, all_env = suite_run({
    COSMIC_CI_EVENT = "schedule", COSMIC_CI_REQUIRE_SANDBOX = "1" })
  assert(table.concat(all, " ") == "test --all" and
      all_env["COSMIC_TEST_NO_SHARED"] == "1", "main's scheduled run")
end

--- The macOS leg's suites stand on shared verdicts in pushes and
--- pull requests, keyed by each test's declarations. Scheduled runs and
--- unsandboxed fixtures stand on none.
local function test_the_macos_leg_stands_on_verdicts_keyed_by_declarations(tmp: string)
  local Orchestration = require("ci.orchestration")
  for _, event in ipairs({ "push", "pull_request" }) do
    local words, env = suite_run({
      COSMIC_CI_EVENT = event, COSMIC_CI_REQUIRE_SANDBOX = "0",
      -- As the macOS leg's environment, whatever the run of this test holds.
      COSMIC_CI_DECLARED_KEYS = "1", COSMIC_TEST_SANDBOX = "" })
    assert(table.concat(words, " ") == "test",
      event .. ": the macOS leg ran --all")
    assert(env["COSMIC_TEST_NO_SHARED"] == nil, event .. ": the macOS leg stands on no shared verdict")
    assert(env["COSMIC_CI_DECLARED_KEYS"] == nil, event .. ": the suite was given the driver's switch")
    assert((env["COSMIC_TEST_SANDBOX"] or "") == "",
      event .. ": the macOS leg's suite was held to a sandbox")
  end
  local all, scheduled = suite_run({ COSMIC_CI_EVENT = "schedule",
    COSMIC_CI_REQUIRE_SANDBOX = "0", COSMIC_CI_DECLARED_KEYS = "1" })
  assert(table.concat(all, " ") == "test --all" and scheduled["COSMIC_TEST_NO_SHARED"] == "1",
    "the macOS leg's scheduled run")
  local _, pushed = suite_run({ COSMIC_CI_EVENT = "push",
    COSMIC_CI_REQUIRE_SANDBOX = "0", COSMIC_CI_DECLARED_KEYS = "1" })
  local fixture = Orchestration.fixture(pushed, tmp .. "/tmp", tmp .. "/fixture-compiles.db")
  assert(fixture["COSMIC_TEST_NO_SHARED"] == "1" and fixture["COSMIC_VERDICT_CACHE"] == "0")
end

--- A darwin list names one path a line; a comment, on a line of its
--- own or after a path, names nothing. That the list names test modules
--- of the tree, each once, the tree's own internal/build/ci_tree_test.tl holds.
local function test_a_darwin_list_names_a_path_a_line()
  local Orchestration = require("ci.orchestration")
  local parsed = Orchestration.darwin_modules("# why\n\n  a_test.tl  # because\n#b_test.tl\n")
  assert(#parsed == 1 and parsed[1] == "a_test.tl", table.concat(parsed, ","))
end

--- The darwin list runs where the native suite stands on verdicts:
--- `--all` over the listed modules, so none of them stands on one. A
--- run of every test already (the scheduled run's `--all`) runs them.
local function test_the_darwin_list_runs_where_the_native_suite_stands()
  local Orchestration = require("ci.orchestration")
  local modules = { "core/a_test.tl", "internal/build/b_test.tl" }
  local words = Orchestration.darwin_words({ "test" }, modules)
  assert(words ~= nil and table.concat(words, " ") ==
      "test --all --census core/a_test.tl internal/build/b_test.tl", tostring(words and
          table.concat(words, " ")))
  assert(Orchestration.darwin_words({ "test", "--all" }, modules) == nil,
    "a run of every test ran the darwin list again")
  assert(Orchestration.darwin_words({ "test" }, {}) == nil)
end

--- A listed module does not stand in the darwin suite: in a project
--- whose one test stood on its verdict, keyed by declarations as the
--- macOS leg's suite is, the darwin suite's words run it again.
local function test_a_listed_module_runs_where_it_would_stand(tmp: string)
  local Orchestration = require("ci.orchestration")
  local host = assert(Proc.executable())
  local project = tmp .. "/darwin-project"
  assert(Fs.mkdirs(project))
  assert(Fs.write(project .. "/a_test.tl", "local function test_a()\n  assert(true)\nend\n"))
  assert(Fs.write(project .. "/b_test.tl", "local function test_b()\n  assert(true)\nend\n"))
  local env = Fixture.environment({ COSMIC_TEST_SANDBOX = "0",
    COSMIC_VERDICT_CACHE = "0", COSMIC_TEST_ALL = "", COSMIC_TEST_NO_SHARED = "", TMPDIR = tmp })
  local function run(label: string, words: {string}): string
    local outcome = Fixture.call_with_environment(label, append({ host }, words), project,
      tmp .. "/logs", env)
    local out = Fixture.read(outcome.out)
    assert(outcome.result.ok, label .. ": " .. out .. Fixture.read(outcome.err))
    return out
  end
  run("darwin-first", { "test" })
  local again = run("darwin-again", { "test" })
  assert(again:find("0 ran, 2 stood", 1, true), "the tests did not stand: " .. again)
  local words = assert(Orchestration.darwin_words({ "test" }, { "a_test.tl" }))
  local listed = run("darwin-listed", words)
  assert(listed:find("1 ran, 0 stood", 1, true), "the listed module stood: " .. listed)
end

--- The darwin suite is a phase of its own (`darwin-suite`, after
--- `local-boundary`), which on the macOS leg, where it stands on
--- verdicts, runs the listed modules with a row of its own, "darwin",
--- and fails where they fail. The scheduled run's native suite, `--all`,
--- runs them already, as does a native suite where none stood (a core
--- change's), and a Linux leg has none: there it does nothing.
local function test_the_darwin_suite_runs_on_the_macos_legs_gating_runs_alone(tmp: string)
  local base, project = command(tmp)
  local darwin = "test --all --census core/a_test.tl internal/build/b_test.tl"
  local cases: {DarwinCase} = {
    { name = "macos-push", target = "aarch64-macos", event = "push", sandbox = "0",
      ran = "test --census\n" .. darwin .. "\n", suites = "local darwin", ok = true,
      stood = 3 },
    { name = "macos-failing", target = "aarch64-macos", event = "push", sandbox = "0",
      ran = "test --census\n" .. darwin .. "\n", suites = "local darwin", ok = false,
      stood = 3 },
    { name = "macos-none-stood", target = "aarch64-macos", event = "push", sandbox = "0",
      ran = "test --census\n", suites = "local", ok = true, stood = 0 },
    { name = "macos-schedule", target = "aarch64-macos", event = "schedule", sandbox = "0",
      ran = "test --census --all\n", suites = "local", ok = true, stood = 0 },
    { name = "linux-push", target = "x86_64-linux-musl", event = "push", sandbox = "1",
      ran = "test --census\n", suites = "local", ok = true, stood = 3 },
  }
  for _, case in ipairs(cases) do
    local fake = tmp .. "/" .. case.name
    local runner_temp = fake .. "-runner-temp"
    assert(Fs.mkdirs(fake .. "/bin"))
    assert(Fs.mkdirs(fake .. "/ci/testdata/portable"))
    assert(Fs.mkdirs(runner_temp .. "/cosmic-ci"))
    assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
    assert(Fs.write(fake .. "/ci/testdata/portable/work_db_integrity.tl", "\n"))
    assert(Fs.write(fake .. "/ci/darwin-tests.txt",
      "# why\ncore/a_test.tl\n\ninternal/build/b_test.tl # and why\n"))
    -- bin/zig's boot leaves a cosmic that logs each command line and
    -- says a suite's figures: the native suite's with the case's stood
    -- count, and a failure, in the failing case, for the darwin suite's
    -- line.
    local failing = if case.ok then "" else
      "if [ \"$*\" = '" .. darwin .. "' ]; then printf '%s\\n' " ..
        "'test: 1 of 2 tests failed, 0 infrastructure errors, 5 ms; unsandboxed'; exit 1; fi\n" end
    Fixture.write(fake .. "/bin/zig", "#!/bin/sh\nmkdir -p o/bin\nprintf db > o/build.db\n" ..
        "cat > o/bin/cosmic <<'EOF'\n#!/bin/sh\n" ..
        "if [ \"$1\" = test ]; then printf '%s\\n' \"$*\" >> \"$0.ran\"; fi\n" .. failing ..
        "case \"$*\" in 'test --census'*) printf '%s\\n' " ..
        "'test: " .. tostring(2 + case.stood) .. " tests passed in 2 modules; 2 ran, " .. tostring(case.stood) ..
        " stood, 5 ms; unsandboxed'; exit 0;; esac\n" ..
        "if [ \"$1\" = test ]; then printf '%s\\n' " ..
        "'test: 2 tests passed in 2 modules; 2 ran, 0 stood, 5 ms; unsandboxed'; fi\nexit 0\nEOF\n" ..
        "chmod 755 o/bin/cosmic\n", 493)
    local env = context(fake, runner_temp, { TARGET = case.target,
      TMPDIR = tmp, COSMIC_CI_EVENT = case.event,
      COSMIC_CI_REQUIRE_SANDBOX = case.sandbox,
      COSMIC_CI_DECLARED_KEYS = if case.sandbox == "1" then "0" else "1" end })
    for _, phase in ipairs({ "build", "local-boundary", "darwin-suite" }) do
      local outcome = Fixture.call("darwin-" .. case.name .. "-" .. phase,
        append(base, { "platform", phase }), project, tmp .. "/logs", env)
      local err = Fixture.read(outcome.err)
      local ok = case.ok or phase ~= "darwin-suite"
      assert(outcome.result.ok == ok, case.name .. ": " .. phase .. ": " .. err)
    end
    local ran, _ = Fs.read(fake .. "/o/bin/cosmic.ran")
    assert(ran == case.ran, case.name .. ": " .. tostring(ran))
    local db = assert(Sqlite.open(runner_temp .. "/cosmic-ci/operations.db"))
    local names: mut {string} = {}
    for _, row in ipairs(State.suite_rows(db)) do
      names[#names + 1] = row.suite
      local passed = case.ok or row.suite ~= "darwin"
      assert(row.status == (if passed then "pass" else "fail" end), case.name .. ": " .. row.suite ..
          ": " .. tostring(row.status))
      local stood = if row.suite == "local" then case.stood else 0 end
      assert(not passed or (row.ran == 2 and row.stood == stood), case.name .. ": " .. row.suite)
    end
    assert(db:close())
    assert(table.concat(names, " ") == case.suites, case.name .. ": " .. table.concat(names, " "))
  end
end

--- What the checked job's leg promises and `checked`, which the run's core
--- does not have: the phase leaves that one out.
--- Read from capabilities.json, so a promise added there does not fail this test (#4259).
local narrowing_promised <const> = (function(): string
  local kept: mut {string} = {}
  for _, name in ipairs(assert(Capabilities.legs()["linux-x86_64-checked-narrowing"])) do
    if name ~= "checked" then kept[#kept + 1] = name end
  end
  return table.concat(kept, ",")
end)()

--- Runs the `checked-narrowing` phase of a fixture checkout for each of
--- `cases` and holds what the fixture's tool was run as, and whether the
--- phase failed, to the case.
local function run_narrowing_cases(tmp: string, cases: {ChecksCase})
  local base, project = command(tmp)
  for _, case in ipairs(cases) do
    local fake = tmp .. "/" .. case.name
    local runner_temp = fake .. "-runner-temp"
    assert(Fs.mkdirs(fake .. "/bin"))
    assert(Fs.mkdirs(fake .. "/ci/testdata/portable"))
    assert(Fs.mkdirs(runner_temp .. "/cosmic-ci"))
    assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
    -- bin/zig's boot leaves a cosmic that logs the command line and the
    -- test timeout it was given, and says what a checked run does.
    local written = if case.empty == true then "0 fact wraps and 0 parameter checks" else
      "12 fact wraps and 7 parameter checks" end
    local summary = if case.report then
      "printf '%s\\n' 'test: run-time types: 0 violations, 0 distinct, at 0 places' " ..
        "'test: run-time types: " .. written .. " written in the compile; 0 tests stood on checked verdicts'\n" else "" end
    Fixture.write(fake .. "/bin/zig", "#!/bin/sh\nmkdir -p o/bin\nprintf db > o/build.db\n" ..
        "cat > o/bin/cosmic <<'EOF'\n#!/bin/sh\n" ..
        "if [ \"$1\" = test ]; then printf '%s %s %s %s\\n' \"$*\" \"$COSMIC_TEST_TIMEOUT\" \"$COSMIC_TEST_PROMISES\" \"${COSMIC_VERDICT_CACHE:--}\" >> \"$0.ran\"; fi\n" ..
        summary .. "exit " .. tostring(case.status) .. "\nEOF\n" ..
        "chmod 755 o/bin/cosmic\n", 493)
    local given: mut {string:string} = { TARGET = case.target, TMPDIR = tmp,
      COSMIC_WORKER = "linux-x86_64-checked",
      COSMIC_CI_EVENT = "push" }
    for name, value in pairs(case.env or {}) do
      given[name] = (value:gsub("@", tmp))
    end
    local env = context(fake, runner_temp, given)
    for _, phase in ipairs({ "boot", "checked-narrowing" }) do
      local outcome = Fixture.call("checked-narrowing-" .. case.name .. "-" .. phase,
        append(base, { "platform", phase }), project, tmp .. "/logs", env)
      local ok = phase == "boot" or case.ok
      assert(outcome.result.ok == ok, case.name .. ": " .. phase .. ": " .. Fixture.read(outcome.err))
    end
    local ran, _ = Fs.read(fake .. "/o/bin/cosmic.ran")
    assert(ran == case.ran, case.name .. ": " .. tostring(ran))
  end
end

--- The `checked-narrowing` phase runs the whole suite on a checked run
--- (`test --check-types`, no module named) on the linux-x86_64 leg, with the checked run's test
--- timeout, fails where that run fails or reports nothing of its checks, and
--- does nothing on another target.
local function test_the_checked_narrowing_phase_runs_the_whole_suite_checked_on_linux_x86_64(tmp: string)
  local promised = narrowing_promised
  local cases: {ChecksCase} = {
    -- A run that requires no sandbox stands on nothing: every test runs, and the cache variable names no file here.
    { name = "linux", target = "x86_64-linux-musl", report = true, status = 0, ok = true,
      ran = "test --check-types --census --all 120 " .. promised .. " 0\n" },
    { name = "linux-failing", target = "x86_64-linux-musl", report = true, status = 1, ok = false,
      ran = "test --check-types --census --all 120 " .. promised .. " 0\n" },
    { name = "linux-unchecked", target = "x86_64-linux-musl", report = false, status = 0, ok = false,
      ran = "test --check-types --census --all 120 " .. promised .. " 0\n" },
    { name = "linux-empty", target = "x86_64-linux-musl", report = true, status = 0, ok = false, empty = true,
      ran = "test --check-types --census --all 120 " .. promised .. " 0\n" },
    { name = "linux-aarch64", target = "aarch64-linux-musl", report = true, status = 0, ok = true,
      ran = nil },
  }
  run_narrowing_cases(tmp, cases)
end

--- The phase stands on `narrowing.db`, beside the file COSMIC_VERDICT_CACHE
--- names, where the job may stand on verdicts (it requires the sandbox):
--- a push and a pull request both.
local function test_the_checked_narrowing_phase_stands_on_a_verdict_file_of_its_own(tmp: string)
  local promised = narrowing_promised
  local cases: {ChecksCase} = {
    -- A job that restores verdicts (ci.yml's names the file and requires the sandbox) stands on them in
    -- `narrowing.db`, beside the file it names.
    { name = "linux-standing", target = "x86_64-linux-musl", report = true, status = 0, ok = true,
      env = { COSMIC_CI_REQUIRE_SANDBOX = "1", COSMIC_CI_EVENT = "push", COSMIC_VERDICT_CACHE = "@/verdicts/verdicts.db" },
      ran = "test --check-types --census 120 " .. promised .. " " .. tmp .. "/verdicts/narrowing.db\n" },
    { name = "linux-pull-request", target = "x86_64-linux-musl", report = true, status = 0, ok = true,
      env = { COSMIC_CI_REQUIRE_SANDBOX = "1", COSMIC_CI_EVENT = "pull_request",
        COSMIC_VERDICT_CACHE = "@/verdicts/verdicts.db" },
      ran = "test --check-types --census 120 " .. promised .. " " .. tmp .. "/verdicts/narrowing.db\n" },
  }
  run_narrowing_cases(tmp, cases)
end

--- A native suite that passed with none standing ran every test it
--- chose; one where any stood, that failed, or that the driver ended
--- did not, nor did one that said no summary or ran a share.
local function test_a_native_suite_ran_every_test_where_none_stood()
  local Orchestration = require("ci.orchestration")
  local function line(ran: integer, stood: integer): string
    return string.format("test: %d tests passed in 3 modules; %d ran, %d stood, 5 ms; unsandboxed\n",
      ran + stood, ran, stood)
  end
  assert(Orchestration.native_ran_every(line(4, 0), 0))
  assert(not Orchestration.native_ran_every(line(4, 1), 0))
  assert(not Orchestration.native_ran_every(line(4, 0), 1))
  assert(not Orchestration.native_ran_every(line(4, 0), 124))
  assert(not Orchestration.native_ran_every("", 0))
  assert(not Orchestration.native_ran_every(
    "test: 4 tests passed in 3 modules; 4 ran, 0 stood, 5 ms; unsandboxed; shard 1 of 2\n", 0))
  assert(not Orchestration.native_ran_every(
    "test: 1 of 4 tests failed, 0 infrastructure errors, 5 ms; unsandboxed\n", 1))
end

--- The noexec launcher uses the same keyed product contract as the
--- ordinary launcher, adding only a requested private mount grant.
local function test_noexec_launcher_declares_its_grant_and_keeps_keyed_verdicts(tmp: string)
  local Orchestration = require("ci.orchestration")
  assert(Orchestration.sandboxed_fixtures()["launcher_noexec"] == true)
  local source = code_of("launcher_noexec")
  assert(source:find('{ path = "/noexec", letters = "rwc" }', 1, true) and
      source:find('profiles = { "system" }', 1, true))
  assert(source:find('Env.get("COSMIC_TEST_NOEXEC")', 1, true))
  assert(not source:find("COSMIC_PORTABLE_NOEXEC_ROOT", 1, true) and
      not source:find("/dev/shm", 1, true), "noexec fixture discovers host scratch")
  for _, target in ipairs({ "x86_64-linux-musl", "aarch64-linux-musl" }) do
    assert(Orchestration.noexec_fixture(target), target .. ": no noexec fixture scheduled")
    local env = Orchestration.fixture_run("launcher_noexec", {
      COSMIC_CI_EVENT = "push", COSMIC_CI_REQUIRE_SANDBOX = "1",
      COSMIC_TEST_SANDBOX = "1",
      COSMIC_FIXTURE_TARGET = target,
      COSMIC_VERDICT_CACHE = tmp .. "/verdicts.db",
    }, tmp .. "/tmp", tmp .. "/compiles.db")
    assert(env["COSMIC_TEST_SANDBOX"] == "1")
    assert(env["COSMIC_VERDICT_CACHE"] == tmp .. "/fixtures.db" and env["COSMIC_TEST_NO_SHARED"] == nil)
  end
  for _, target in ipairs({ "aarch64-macos", "x86_64-windows", "", "unknown" }) do
    assert(not Orchestration.noexec_fixture(target), target .. ": unsupported noexec fixture scheduled")
  end
end

--- A suite on a leg is given the requirements the leg promises
--- (ci/capabilities.json) and its name, so its `cosmic test`
--- fails a module for lacking one; a worker that is no leg's is given
--- none, and a list the caller set is left alone.
local function test_a_leg_is_given_the_requirements_it_promises()
  local Orchestration = require("ci.orchestration")
  local linux: {string:string} = { COSMIC_WORKER = "linux-x86_64" }
  linux = Orchestration.promise(linux)
  assert(linux["COSMIC_TEST_LEG"] == "linux-x86_64")
  assert(("," .. assert(linux["COSMIC_TEST_PROMISES"]) .. ","):find(",nest,", 1, true), linux["COSMIC_TEST_PROMISES"])
  local mac: {string:string} = { COSMIC_WORKER = "macos-aarch64" }
  mac = Orchestration.promise(mac)
  assert(mac["COSMIC_TEST_LEG"] == "macos-aarch64")
  local given = "," .. assert(mac["COSMIC_TEST_PROMISES"]) .. ","
  assert(given:find(",path:/bin/sh,", 1, true) and given:find(",path:/usr/bin/env,", 1, true) and
      given:find(",loopback,", 1, true),
    mac["COSMIC_TEST_PROMISES"])
  assert(not given:find(",sandbox,", 1, true) and not given:find(",nest,", 1, true),
    mac["COSMIC_TEST_PROMISES"])
  for _, worker in ipairs({ "provenance", "fuzz", "" }) do
    local other: {string:string} = { COSMIC_WORKER = worker }
    other = Orchestration.promise(other)
    assert(other["COSMIC_TEST_PROMISES"] == nil and other["COSMIC_TEST_LEG"] == nil, worker)
  end
  local chosen: {string:string} = { COSMIC_WORKER = "linux-x86_64", COSMIC_TEST_PROMISES = "proc" }
  chosen = Orchestration.promise(chosen)
  assert(chosen["COSMIC_TEST_PROMISES"] == "proc" and chosen["COSMIC_TEST_LEG"] == nil)
end

--- The portable suite is promised `portable` beside its leg's names, once,
--- so the leg's run fails a module that requires it and finds it n/a; a suite
--- that is promised nothing is left so.
local function test_the_portable_suite_is_promised_portable()
  local Orchestration = require("ci.orchestration")
  local leg = Orchestration.promise({ COSMIC_WORKER = "linux-x86_64" })
  local given = assert(Orchestration.portable_promise(leg)["COSMIC_TEST_PROMISES"])
  assert(given == assert(leg["COSMIC_TEST_PROMISES"]) .. ",portable", given)
  local again = Orchestration.portable_promise(Orchestration.portable_promise(leg))
  assert(again["COSMIC_TEST_PROMISES"] == given, again["COSMIC_TEST_PROMISES"])
  local none = Orchestration.portable_promise({ COSMIC_WORKER = "fuzz" })
  assert(none["COSMIC_TEST_PROMISES"] == nil, none["COSMIC_TEST_PROMISES"])
end

--- A suite on a slow leg is given the leg's slowdown, which multiplies each test's limit; the reference leg, the
--- checked ones (their own limit) and a worker that is no leg's are given none, and a slowdown the caller set is
--- left alone.
local function test_a_slow_leg_is_given_its_slowdown()
  local Orchestration = require("ci.orchestration")
  for _, worker in ipairs({ "macos-aarch64", "linux-aarch64" }) do
    local slowed = Orchestration.slowdown({ COSMIC_WORKER = worker })
    assert(slowed["COSMIC_TEST_SLOWDOWN"] == "3", worker)
  end
  for _, worker in ipairs({ "linux-x86_64", "alpine-x86_64", "linux-x86_64-checked", "provenance", "" }) do
    local plain = Orchestration.slowdown({ COSMIC_WORKER = worker })
    assert(plain["COSMIC_TEST_SLOWDOWN"] == nil, worker)
  end
  local chosen = Orchestration.slowdown({ COSMIC_WORKER = "macos-aarch64", COSMIC_TEST_SLOWDOWN = "5" })
  assert(chosen["COSMIC_TEST_SLOWDOWN"] == "5")
  local suite = Orchestration.suite_run({ COSMIC_WORKER = "linux-aarch64" })
  assert(suite.env["COSMIC_TEST_SLOWDOWN"] == "3")
end

--- A fixture runner is given its leg's promises as a candidate
--- suite is, Unix sockets among them.
local function test_a_fixture_is_given_its_legs_promises(tmp: string)
  local Orchestration = require("ci.orchestration")
  for _, source in ipairs({ "format", "runtime" }) do
    local env: {string:string} = {
      COSMIC_WORKER = "linux-x86_64-checked", COSMIC_CI_EVENT = "push",
      COSMIC_TEST_SANDBOX = "1",
      COSMIC_VERDICT_CACHE = tmp .. "/verdicts.db",
    }
    env = Orchestration.promise(env)
    local candidate = "," .. assert(env["COSMIC_TEST_PROMISES"]) .. ","
    assert(candidate:find(",unix_socket,", 1, true), candidate)
    local fixture = Orchestration.fixture_run(source, env, tmp .. "/tmp", tmp .. "/c.db")
    local given = "," .. assert(fixture["COSMIC_TEST_PROMISES"]) .. ","
    -- All of them, and the `env:` of each COSMIC_FIXTURE_* variable it is given.
    assert((given:gsub("env:COSMIC_FIXTURE_[%w_]+,", "")) == candidate,
      "the fixture changed its leg's promises: " .. given)
    assert(fixture["COSMIC_TEST_LEG"] == "linux-x86_64-checked")
    assert(fixture["COSMIC_TEST_SANDBOX"] == (if source == "runtime" then "1" else "0" end))
  end
  local words, candidate = suite_run({ COSMIC_WORKER = "linux-x86_64-checked" })
  assert(words[1] == "test")
  assert(("," .. assert(candidate["COSMIC_TEST_PROMISES"]) .. ","):find(",unix_socket,", 1, true),
    candidate["COSMIC_TEST_PROMISES"])
  local unknown = Orchestration.fixture_run("format", {
    COSMIC_TEST_PROMISES = "proc, unix_socket ,future_requirement,checked",
  }, tmp .. "/tmp", tmp .. "/c.db")
  assert(unknown["COSMIC_TEST_PROMISES"] == "proc, unix_socket ,future_requirement,checked",
    "the fixture changed the promises it was given")
end

--- A fixture whose time grows toward its bound is warned of from 75% of
--- it, before a run fails there: the fixed-point regression gave no sign
--- until it failed. Its time is said in whole seconds and a share
--- rounded down.
local function test_a_fixtures_time_is_said_against_its_bound()
  local Orchestration = require("ci.orchestration")
  local s = Clock.seconds(1)
  local under = Orchestration.bound_lines("some-regression", 329 * s + 999, 440 * s)
  assert(#under == 1 and under[1] == "fixture: some-regression: took 329 s of its 440 s bound (74%)",
    table.concat(under, "|"))
  local near = Orchestration.bound_lines("some-regression", 378 * s, 440 * s)
  assert(#near == 2 and near[1] == "fixture: some-regression: took 378 s of its 440 s bound (85%)",
    table.concat(near, "|"))
  assert(near[2]:find("^::warning::fixture some%-regression took 378 s of its 440 s bound %(85%%%)") ~= nil, near[2])
  assert(#Orchestration.bound_lines("some-regression", 330 * s, 440 * s) == 2, "75% is warned of")
  local past = Orchestration.bound_lines("some-regression", 500 * s, 440 * s)
  local first = assert(past[1])
  assert(first:find("(113%)", 1, true) ~= nil, first)
  local suite = Orchestration.bound_lines("local", 900 * s, 1200 * s, "suite")
  assert(#suite == 2 and suite[1] == "suite: local: took 900 s of its 1200 s bound (75%)" and
      suite[2]:find("^::warning::suite local took 900 s") ~= nil, table.concat(suite, "|"))
end

--- A fixture's figures reach the job's log, each line with the fixture's
--- name, in the order of their files, and a fixture with none says nothing.
local function test_a_fixtures_figures_are_said_with_its_name(tmp: string)
  local Orchestration = require("ci.orchestration")
  local directory = tmp .. "/figures"
  assert(Fs.mkdirs(directory))
  assert(Fs.write(directory .. "/b.figure", "second: 2 ms\n"))
  assert(Fs.write(directory .. "/a.figure", "first: 1 ms\nfirst again: 3 ms\n"))
  assert(Fs.write(directory .. "/notes.txt", "not a figure\n"))
  local sink = assert(Descriptor.open_write(tmp .. "/sink"))
  local said = Orchestration.say_figures("some-regression", directory, sink)
  assert(Fs.close(sink))
  assert(said == 3, "said " .. tostring(said))
  assert(assert(Fs.read(tmp .. "/sink")) ==
      "some-regression: first: 1 ms\nsome-regression: first again: 3 ms\nsome-regression: second: 2 ms\n")
  assert(Orchestration.say_figures("none", tmp .. "/absent") == 0)
  assert(Fs.mkdirs(tmp .. "/empty"))
  assert(Orchestration.say_figures("none", tmp .. "/empty") == 0)
end

--- A fixture project made again at the same path starts with no build
--- directory: that is outside the project, named by its path, and what
--- the fixture before had placed there would refuse the next placement.
local function test_a_fixture_project_made_again_has_no_build_left(tmp: string)
  local Orchestration = require("ci.orchestration")
  local driver = tmp .. "/ci/driver.tl"
  assert(Fs.mkdirs(tmp .. "/ci"))
  assert(Fs.mkdirs(tmp .. "/ci/fixtures"))
  assert(Fs.write(driver, "return 0\n"))
  assert(Fs.write(tmp .. "/ci/fixtures/a_test.tl", "\n"))
  local project = Orchestration.fixture_project(driver, tmp .. "/work")
  local placed = BuildPaths.driven(project) .. "/fixtures/launcher"
  assert(Fs.mkdirs(placed))
  assert(Fs.write(placed .. "/file", "earlier"))
  assert(Orchestration.fixture_project(driver, tmp .. "/work") == project)
  assert(assert(Fs.read(project .. "/fixtures/a_test.tl")) == "\n")
  assert(assert(Fs.status(placed)).exists ~= true, "the earlier fixture's placement was kept")
end

--- The fixture project holds the driver namespace's JSON data beside its
--- modules (the capabilities and run names the driver reads), leaves its
--- directories and its own tests, and refuses any file but a module among the fixtures.
local function test_a_fixture_project_takes_the_drivers_json_data(tmp: string)
  local Orchestration = require("ci.orchestration")
  local driver = tmp .. "/ci/driver.tl"
  assert(Fs.mkdirs(tmp .. "/ci"))
  assert(Fs.mkdirs(tmp .. "/ci/fixtures"))
  assert(Fs.write(driver, "return 0\n"))
  assert(Fs.write(tmp .. "/ci/capabilities.json", "{}\n"))
  assert(Fs.write(tmp .. "/ci/run_names.json", "{}\n"))
  assert(Fs.write(tmp .. "/ci/driver_test.tl", "\n"))
  local project = Orchestration.fixture_project(driver, tmp .. "/work")
  assert(assert(Fs.status(project .. "/ci/driver_test.tl")).exists ~= true,
    "the namespace's own test was copied")
  assert(assert(Fs.read(project .. "/ci/driver.tl")) == "return 0\n")
  assert(assert(Fs.read(project .. "/ci/capabilities.json")) == "{}\n")
  assert(assert(Fs.read(project .. "/ci/run_names.json")) == "{}\n")
  assert(assert(Fs.status(project .. "/ci/fixtures")).exists ~= true, "the fixtures were copied as modules")
  assert(Fs.write(tmp .. "/ci/fixtures/data.json", "{}\n"))
  local called, _ = pcall(Orchestration.fixture_project, driver, tmp .. "/work")
  assert(not called, "a JSON file among the fixtures was copied")
end

local type Orch = require("ci.orchestration")

--- A bound for a group that should end at once: only a hang reaches it.
local lane_hang_guard = Clock.seconds(20)

--- Groups of `/bin/sh` scripts for [`ci.orchestration.run_groups`], whose log
--- goes to `sink` when it ends, with an `events` list of how each ended.
local record LaneRig
  events: {string}
  sink: integer
  group: function(name: string, script: string, timeout_ns?: integer): Orch.Group
  serial: function(name: string, status: integer): Orch.Group
end

local function lane_rig(tmp: string): LaneRig
  local Orchestration = require("ci.orchestration")
  local Runner = require("ci.runner")
  local candidate, state = tmp .. "/candidate", tmp .. "/state"
  assert(Fs.mkdirs(candidate))
  assert(Fs.mkdirs(state))
  assert(Fs.mkdirs(tmp .. "/logs"))
  local c: Runner.Context = { database = state .. "/operations.db", worker = "worker",
    run = "run", attempt = "1", candidate = candidate }
  local events: mut {string} = {}
  local sink = assert(Descriptor.open_write(tmp .. "/sink"))
  local function group(name: string, script: string, timeout_ns?: integer): Orch.Group
    local out, err = tmp .. "/logs/" .. name .. ".out", tmp .. "/logs/" .. name .. ".err"
    return {
      name = name,
      run = function(): integer
        events[#events + 1] = "run:" .. name
        return 0
      end,
      start = function(): Runner.Running
        events[#events + 1] = "start:" .. name
        return Runner.spawn(c, name, { argv = { "/bin/sh", "-c", script }, cwd = candidate,
          output = out, error = err, timeout_ns = timeout_ns or lane_hang_guard })
      end,
      finish = function(outcome: Runner.Outcome): integer
        events[#events + 1] = "finish:" .. name .. ":" .. outcome.status
        assert(Orchestration.replay(out, err, sink, sink))
        return outcome.code
      end,
      abandon = function(outcome: Runner.Outcome)
        events[#events + 1] = "abandon:" .. name .. ":" .. outcome.status
        assert(Orchestration.replay(out, err, sink, sink))
      end,
    }
  end
  local function serial(name: string, status: integer): Orch.Group
    local made = group(name, "exit 0")
    return {
      name = name,
      run = function(): integer
        events[#events + 1] = "run:" .. name
        return status
      end,
      start = made.start,
      finish = made.finish,
      abandon = made.abandon,
    }
  end
  return { events = events, sink = sink, group = group, serial = serial }
end

--- A watched group is named as running while it runs and not after,
--- and a failed one's lines that say why are kept, said again at the end.
local function test_a_watched_group_is_named_while_it_runs_and_its_failure_kept(tmp: string)
  local Orchestration = require("ci.orchestration")
  local Failures = require("ci.failures")
  local Seams = require("ci.seams")
  local rig = lane_rig(tmp)
  local job = tmp .. "/job"
  assert(Fs.mkdirs(job .. "/cosmic-ci"))
  local seams = Seams.calls()
  local get, put = seams.env_get, seams.fs_put
  local said: mut {string} = {}
  seams.env_get = function(name: string): string?
    if name == "RUNNER_TEMP" then return job end
    if name == "GITHUB_ACTIONS" then return "" end
    return get(name)
  end
  seams.fs_put = function(fd: integer, bytes: string): boolean, string
    if fd == Fs.stdout then
      said[#said + 1] = bytes
      return true, ""
    end
    return put(fd, bytes)
  end
  local ran, raised = pcall(function()
    local function files(name: string): function(): (string, string)
      return function(): (string, string)
        return tmp .. "/logs/" .. name .. ".out", tmp .. "/logs/" .. name .. ".err"
      end
    end
    -- The other lane's group runs until the failure stops it, and is abandoned.
    local high = Orchestration.watched_group(rig.group("high", "sleep 30"), "fixture: high", files("high"))
    local lane = Orchestration.watched_group(rig.group("lane",
      "cat " .. job .. "/cosmic-ci/running/*; echo 'error: the lane broke' >&2; exit 3"), "fixture: lane", files("lane"))
    assert(Orchestration.run_groups(high, { lane }, true) == 3)
    assert(Failures.command({}) == 0)
  end)
  seams.env_get, seams.fs_put = get, put
  assert(ran, tostring(raised))
  local lane_said = assert(Fs.read(tmp .. "/logs/lane.out"))
  assert(lane_said:find("fixture: lane\n" .. tmp .. "/logs/lane.out\n", 1, true) ~= nil, lane_said)
  local printed = table.concat(said)
  assert(printed:find("error: the lane broke", 1, true) ~= nil, printed)
  assert(printed:find("was ended while", 1, true) == nil, printed)
  assert(table.concat(rig.events, " "):find("abandon:high", 1, true) ~= nil, table.concat(rig.events, " "))
end

local function gone(pid: integer): boolean
  local alive, _ = sys.kill(pid, 0)
  return not alive
end

local function pid_of(path: string): integer
  assert(Fixture.appears(path, lane_hang_guard), "the command never wrote " .. path)
  return assert(math.tointeger(tonumber((assert(Fs.read(path)):gsub("%s", "")))))
end

--- A shell loop that waits for `path` to exist, for ten seconds at most: the event a group waits on, in place of a guess
--- at how long the other group takes.
local function wait_for(path: string): string
  return "i=0; while [ ! -e " .. path .. " ] && [ $i -lt 1000 ]; do sleep 0.01; i=$((i+1)); done"
end

local function test_a_failing_group_stops_the_other_lane_and_starts_nothing_after(tmp: string)
  local Orchestration = require("ci.orchestration")
  for _, high_fails in ipairs({ false, true }) do
    local dir = tmp .. (if high_fails then "/high" else "/low" end)
    local rig = lane_rig(dir)
    local hang = "echo $$ > " .. dir .. "/hung.pid; (sleep 30) & wait"
    -- It fails once the other group is up, so the failure has a running group to stop.
    local fail = wait_for(dir .. "/hung.pid") .. "; exit 7"
    local high_command, first_command = hang, fail
    if high_fails then high_command, first_command = fail, hang end
    local high = rig.group("high", high_command)
    local first = rig.group("first", first_command)
    local after = rig.group("after", "touch " .. dir .. "/after.ran")
    local started = Clock.monotonic_ns()
    local status = Orchestration.run_groups(high, { first, after }, true)
    assert(status == 7, "the failing group's status was not returned: " .. tostring(status))
    assert(Clock.monotonic_ns() - started < Clock.seconds(10), "the hung group was waited out")
    assert(gone(pid_of(dir .. "/hung.pid")), "the other lane's group was left running")
    assert(not assert(Fs.status(dir .. "/after.ran")).exists and
        not table.concat(rig.events, " "):find("start:after", 1, true),
      "a group started after a failure")
    local hung = if high_fails then "first" else "high" end
    local failed = if high_fails then "high" else "first" end
    local text = table.concat(rig.events, " ")
    assert(text:find("finish:" .. failed .. ":exit", 1, true) and
        text:find("abandon:" .. hung .. ":cancelled", 1, true),
      "the stopped group was not reaped and reported: " .. text)
  end
end

local function test_a_hung_group_meets_its_own_timeout_beside_a_running_lane(tmp: string)
  local Orchestration = require("ci.orchestration")
  local rig = lane_rig(tmp)
  local high = rig.group("high", "sleep 30", Clock.ms(300))
  local long = rig.group("long", "sleep 30")
  local started = Clock.monotonic_ns()
  local status = Orchestration.run_groups(high, { long }, true)
  assert(status == 124, "a timeout was not the group's status: " .. tostring(status))
  assert(Clock.monotonic_ns() - started < Clock.seconds(10),
    "the hung group ran past its own timeout")
  local text = table.concat(rig.events, " ")
  assert(text:find("finish:high:timeout", 1, true) and
      text:find("abandon:long:cancelled", 1, true), text)
  -- The low lane's group is bound by its own timeout as well, and it is
  -- not lengthened for sharing the budget.
  local rig_low = lane_rig(tmp .. "/low")
  local quick = rig_low.group("high", "sleep 30")
  local slow = rig_low.group("slow", "sleep 30", Clock.ms(300))
  assert(Orchestration.run_groups(quick, { slow }, true) == 124)
  assert(table.concat(rig_low.events, " "):find("finish:slow:timeout", 1, true))
end

local function test_group_logs_are_replayed_whole_and_in_the_order_the_groups_end(tmp: string)
  local Orchestration = require("ci.orchestration")
  local rig = lane_rig(tmp)
  -- The high group ends last: it waits for the last of the others, then a beat for the orchestrator to reap it.
  local high = rig.group("high", "echo h1; " .. wait_for(tmp .. "/two.done") .. "; sleep 0.3; echo h2; echo e1 >&2")
  local one = rig.group("one", "echo a1; echo a2")
  local two = rig.group("two", "echo b1; echo b2; touch " .. tmp .. "/two.done")
  assert(Orchestration.run_groups(high, { one, two }, true) == 0)
  assert(Fs.close(rig.sink))
  assert(assert(Fs.read(tmp .. "/sink")) == "a1\na2\nb1\nb2\nh1\nh2\ne1\n",
    "logs were interleaved or out of order: " .. assert(Fs.read(tmp .. "/sink")))
  assert(table.concat(rig.events, " ") == "start:high start:one finish:one:success " ..
      "start:two finish:two:success finish:high:success", table.concat(rig.events, " "))
end

local function test_without_lanes_the_groups_run_one_after_another_as_before(tmp: string)
  local Orchestration = require("ci.orchestration")
  local rig = lane_rig(tmp)
  local status = Orchestration.run_groups(rig.serial("high", 0),
    { rig.serial("a", 0), rig.serial("b", 3), rig.serial("c", 0) }, false)
  assert(status == 3 and table.concat(rig.events, " ") == "run:high run:a run:b",
    "the serial path changed: " .. table.concat(rig.events, " "))
  local ok = lane_rig(tmp .. "/ok")
  assert(Orchestration.run_groups(ok.serial("high", 0), { ok.serial("a", 0) }, false) == 0)
  assert(table.concat(ok.events, " ") == "run:high run:a")
  assert(not table.concat(rig.events, " "):find("start:", 1, true), "the serial path spawned a group")
end

local function test_the_lanes_are_off_unless_asked_for_and_never_exceed_the_processors()
  assert(fixture_lanes({}, 8) == nil)
  assert(fixture_lanes({ COSMIC_CI_FIXTURE_BUDGET = "skip" }, 8) == nil)
  assert(fixture_lanes({ COSMIC_CI_FIXTURE_BUDGET = "run" }, 1) == nil,
    "one processor was shared by two lanes")
  for cpus = 2, 64 do
    local high, low = fixture_lanes({ COSMIC_CI_FIXTURE_BUDGET = "run" }, cpus)
    assert(high ~= nil and low ~= nil and low == 1 and high >= 1 and high + low == cpus,
      "the lanes' workers are not the processors at " .. tostring(cpus))
  end
end

local function test_only_the_two_linux_legs_ask_for_the_fixture_lanes()
  local legs, env = platform_legs_and_env()
  local value = assert(env["COSMIC_CI_FIXTURE_BUDGET"], "ci.yml's platform job sets no COSMIC_CI_FIXTURE_BUDGET")
  local one, two = value:match("^%${{ %(matrix%.leg == '([%w_-]+)' || " ..
      "matrix%.leg == '([%w_-]+)'%) && 'run' || 'skip' }}$")
  assert(one ~= nil and two ~= nil and legs[one] ~= nil and legs[two] ~= nil and
      ((one == "linux-aarch64" and two == "alpine-x86_64") or
        (two == "linux-aarch64" and one == "alpine-x86_64")),
    "the fixture lanes run on other legs than linux-aarch64 and alpine-x86_64: " .. value)
end

--- COSMIC_CI_FORMAT_CHANGED names a file of the paths a pull request
--- changed, one a line: the check lays out only those (`--changed`,
--- after a `--`, so a path is never an option), none where
--- none changed; a file that cannot be read checks the whole tree.
local function test_the_format_check_lays_out_only_the_paths_changed(tmp: string)
  local base, project = command(tmp)
  local listed = tmp .. "/changed-paths"
  assert(Fs.write(listed, "cosmic/fs.tl\nci/driver.tl\neval/report.tmpl\neval/agent\ndoc/a b.md\n"))
  local empty = tmp .. "/changed-none"
  assert(Fs.write(empty, ""))
  for _, case in ipairs({
      { name = "listed", changed = listed, ran = "check --changed -- cosmic/fs.tl ci/driver.tl eval/report.tmpl eval/agent doc/a b.md" },
      { name = "none", changed = empty, ran = "check --changed --" },
      { name = "unread", changed = tmp .. "/no-such-list", ran = "check ." },
      { name = "unset", changed = "", ran = "check ." },
  }) do
    local fake = tmp .. "/format-changed-" .. assert(case["name"])
    local runner_temp = fake .. "-runner-temp"
    assert(Fs.mkdirs(fake .. "/o/bin"))
    assert(Fs.mkdirs(fake .. "/ci"))
    assert(Fs.mkdirs(runner_temp))
    assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
    Fixture.write(fake .. "/o/bin/cosmic", FAKE_TOOL .. "exit 0\n", 493)
    local outcome = Fixture.call("format-changed-" .. assert(case["name"]), append(base, { "platform", "format" }),
      project, tmp .. "/logs", context(fake, runner_temp, {
        TARGET = "x86_64-linux-musl", COSMIC_CI_FORMAT = "run",
        COSMIC_CI_FORMAT_CHANGED = assert(case["changed"]),
      }))
    assert(outcome.result.ok, assert(case["name"]) .. ": the format phase failed")
    local ran, _ = Fs.read(fake .. "/o/bin/cosmic.ran")
    assert(ran == case["ran"], assert(case["name"]) .. ": the check ran " .. tostring(ran))
    local apart, _ = Fs.read(fake .. "/o/bin/cosmic.ci")
    assert(apart == nil, assert(case["name"]) .. ": ci/ was checked apart from the tree's check")
  end
end

--- A pull request's `check` job runs the test modules it changed with type checks and unsandboxed, each from the
--- tree's own tool, and its `product` job those of the checked core that the change reaches from the one assemble
--- built. A change that reaches none starts nothing, nor does a list that cannot be read but for the
--- checked core's, all of which then run; a run that fails fails its phase. A search for a train's bad change runs the
--- tests named as the suite of its worker does.
local function test_the_changed_tests_run_on_what_only_a_train_has(tmp: string)
  local base, project = command(tmp)
  local fake, runner_temp = tmp .. "/tree", tmp .. "/runner-temp"
  for _, dir in ipairs({ fake .. "/o/bin", fake .. "/o/sanitized/bin", fake .. "/bin", fake .. "/ci", runner_temp .. "/cosmic-ci" }) do
    assert(Fs.mkdirs(dir))
  end
  assert(Fs.write(fake .. "/AGENTS.md", "fixture\n"))
  local db = assert(Sqlite.open(fake .. "/o/cosmic.db", { writable = true }))
  assert(db:exec("CREATE TABLE modules (path TEXT, file TEXT, kind TEXT, source BLOB); " ..
      "CREATE TABLE imports (path TEXT, requires TEXT); CREATE TABLE decl_imports (path TEXT, requires TEXT); " ..
      "INSERT INTO modules VALUES ('a', 'a.tl', 'module', deflate('')), ('a_test', 'a_test.tl', 'test', deflate('')), " ..
      "('b_test', 'b_test.tl', 'test', deflate('Test.policy{ requires = { \"checked\" } }')); " ..
      "INSERT INTO imports VALUES ('b_test', 'a')"))
  assert(db:close())
  local tool = "#!/bin/sh\ncase \",$COSMIC_TEST_PROMISES,\" in *,checked,*) echo x > \"$0.promised\" ;; esac\n" ..
    "printf '%s|%s|%s|%s|%s\\n' \"$*\" \"$COSMIC_TEST_SANDBOX\" \"$COSMIC_TEST_TIMEOUT\" " ..
    "\"$COSMIC_TEST_LEG\" \"$COSMIC_TEST_PLATFORM\" >> \"$0.ran\"\n" ..
    "if [ -e unchecked ]; then :; else echo 'test: run-time types: 3 fact wraps and 2 parameter checks written in the compile'; fi\n" ..
    "if [ -e writes ]; then echo x >> written; fi\n"
  Fixture.write(fake .. "/o/bin/cosmic", tool, 493)
  Fixture.write(fake .. "/o/sanitized/bin/cosmic", tool .. "exit 3\n", 493)
  Fixture.write(fake .. "/bin/zig", "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$0.ran\"\n", 493)
  assert(Fs.write(fake .. "/b_test.tl", ""))
  for _, case in ipairs({
      { phase = "changed-types", listed = "a.tl\na_test.tl\n", ok = "yes",
          ran = "test --all --check-types a_test.tl|1|120|linux-x86_64|\n" },
      { phase = "changed-unsandboxed", listed = "a.tl\na_test.tl\n", ok = "yes",
          ran = "test --all a_test.tl|0||macos-aarch64|other\n" },
      { phase = "changed-core", listed = "a_test.tl\n", ok = "yes" },
      { phase = "changed-core", listed = "a.tl\n", ok = "no", ran = "test --all b_test.tl|1|120|linux-x86_64-checked|\n" },
      { phase = "changed-core", ok = "no", ran = "test --all b_test.tl|1|120|linux-x86_64-checked|\n" },
      { phase = "changed-types", listed = "a.tl\n", ok = "yes" },
      { phase = "changed-unsandboxed", ok = "yes" },
      -- A checked run that carried no check, and an unsandboxed one that wrote into the checkout, fail.
      { phase = "changed-types", listed = "a_test.tl\n", ok = "no", mark = "unchecked",
          ran = "test --all --check-types a_test.tl|1|120|linux-x86_64|\n" },
      { phase = "changed-unsandboxed", listed = "a_test.tl\n", ok = "no", mark = "writes",
          ran = "test --all a_test.tl|0||macos-aarch64|other\n" },
      { phase = "named-suite", ok = "yes", ran = "test --all b_test.tl|1||linux-x86_64|\n" },
      { phase = "named-suite", ok = "yes", worker = "linux-x86_64-checked-narrowing",
          ran = "test --check-types --all b_test.tl|1|120|linux-x86_64-checked-narrowing|\n" },
      { phase = "named-suite", ok = "no", worker = "linux-x86_64-checked",
          ran = "test --all b_test.tl|1|120|linux-x86_64-checked|\n" },
  }) do
    if case.mark ~= nil then assert(Fs.write(fake .. "/" .. case.mark, "")) end
    local phase = assert(case.phase)
    local ran_by = fake .. (if phase == "changed-core" or case.worker == "linux-x86_64-checked" then "/o/sanitized" else "/o" end) .. "/bin/cosmic.ran"
    local _, _ = Fs.remove(ran_by)
    local promised = ran_by:gsub("ran$", "promised")
    local _, _ = Fs.remove(promised)
    local list = tmp .. "/changed-paths"
    local _, _ = Fs.remove(list)
    if case.listed ~= nil then assert(Fs.write(list, case.listed)) end
    local outcome = Fixture.call(phase, append(base, { "platform", phase }), project, tmp .. "/logs",
      context(fake, runner_temp, { TARGET = "x86_64-linux-musl", TMPDIR = tmp, COSMIC_WORKER = case.worker or "linux-x86_64",
        COSMIC_CI_NAMED_TESTS = "b_test", COSMIC_CI_REQUIRE_SANDBOX = "1", COSMIC_CI_EVENT = "pull_request", COSMIC_CI_FORMAT_CHANGED = list }))
    assert(outcome.result.ok == (case.ok == "yes"), phase .. ": " .. Fixture.read(outcome.err))
    local ran, _ = Fs.read(ran_by)
    assert(ran == case.ran, phase .. " ran " .. tostring(ran))
    -- The core of a checked run has no such instruments, whatever its leg promises.
    assert(assert(Fs.status(promised)).exists == (ran ~= nil and ran:find("linux-x86_64-checked|", 1, true) ~= nil), phase .. "'s promises")
  end
  -- Only the checked core's search builds it.
  assert(Fixture.read(fake .. "/bin/zig.ran") == "build sanitized -Dboot-cores=all\n")
end

--- A suite stops starting tests its margin before the driver would end
--- it (COSMIC_TEST_DEADLINE), so a suite that runs out of time keeps the
--- verdicts it reached; what else its environment holds stays.
local function test_a_suite_stops_starting_tests_before_its_bound()
  local Orchestration = require("ci.orchestration")
  local env = Orchestration.deadlined({ COSMIC_TEST_TIMEOUT = "10" }, Clock.seconds(720), Clock.seconds(210))
  assert(env["COSMIC_TEST_DEADLINE"] == "510" and env["COSMIC_TEST_TIMEOUT"] == "10",
    tostring(env["COSMIC_TEST_DEADLINE"]))
end

--- A command that exited nonzero says nothing more of how it ended,
--- unless its settle left remains, which the kept line names.
local function test_the_ended_line_names_the_remains_of_a_failed_exit()
  local Orchestration = require("ci.orchestration")
  assert(Orchestration.ended_line("build", { status = "exit", code = 2, elapsed_ns = 0 }) == "")
  local line = Orchestration.ended_line("build", { status = "exit", code = 2, elapsed_ns = 0,
    trouble = "child: process group 7 still has members after SIGKILL" })
  assert(line == "\nerror: build: exit: child: process group 7 still has members after SIGKILL\n", line)
end

--- What a manual run gives `cosmic test` is a word each, and nothing at all is refused rather than run as the whole tree.
local function test_the_given_words_are_run_as_they_are()
  local Orchestration = require("ci.orchestration")
  assert(table.concat(Orchestration.given_words(" cosmic/net_test.tl  ci;ls\n"), "|") == "test|--all|cosmic/net_test.tl|ci;ls")
  for _, none in ipairs({ "", " \n", "--jobs 4", "a_test.tl --list" }) do
    Test.raises(function() Orchestration.given_words(none) end, "names no test")
  end
end

--- A named module is run by its file, one that is not there is left out, and what is no module's name is refused.
local function test_the_named_modules_are_run_by_their_files()
  local Orchestration = require("ci.orchestration")
  local function words(text: string): string
    local found = Orchestration.named_words(text, function(path: string): boolean
      return path ~= "gone_test.tl"
    end)
    return if found == nil then "none" else table.concat(found, " ") end
  end
  assert(words("a.b_test gone_test c_test") == "test --all a/b_test.tl c_test.tl", words("a.b_test gone_test c_test"))
  assert(words("gone_test") == "none" and words("") == "none")
  for _, bad in ipairs({ "--jobs", "a.b", "a/b_test", "a_test;ls" }) do
    Test.raises(function() words(bad) end, "names no test module")
  end
end
