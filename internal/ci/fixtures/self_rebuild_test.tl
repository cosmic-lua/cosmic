local BuildPaths = require("internal.ci.build_paths")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Sqlite = require("cosmic.sqlite")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Fixture = require("internal.ci.fixture")
local Process = require("internal.ci.process")

local Test = require("cosmic.test")
local TreeMarkers = require("internal.ci.tree_markers")

--- Run unsandboxed and sharing nothing (internal/ci/orchestration.tl's
--- `fixture`), its worker is given the variables it names: what the
--- driver says where the candidate and its products are
--- (COSMIC_FIXTURE_*) and what the children it starts read
--- ([`Fixture.inherited`], which each of them hands on and no more, and
--- which internal/ci/orchestration_test.tl holds this list to). It
--- declares `tool`, as [`BuildPaths.directory`] starts the running
--- program on the candidate's internal/build/paths.tl, whose modules a worker run
--- on its closure alone would lack.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
  env = {
    "COSMIC_FIXTURE_COMPILES",
    "COSMIC_FIXTURE_RUNTIME",
    "COSMIC_FIXTURE_SOURCE",
    "PATH",
    "HOME",
    "XDG_CACHE_HOME",
    "TMPDIR",
    "COSMIC_PORTABLE_CACHE",
    "COSMIC_VERDICT_CACHE",
    "COSMIC_AUTO_BOOT",
    "COSMIC_TEST_SANDBOX",
    "COSMIC_TEST_HELD",
    "COSMIC_BOOTSTRAP", "COSMIC_BUILD_HOME",
    "COSMIC_ZIG",
    "COSMIC_ZIG_CACHE",
    "COSMIC_ZIG_GLOBAL_CACHE",
    "ZIG_LIB_DIR",
    "ZIG_GLOBAL_CACHE_DIR",
    "ZIG_LOCAL_CACHE_DIR",
    "SDKROOT",
    "DEVELOPER_DIR",
    "COSMIC_TEST_TIMEOUT",
    "FUZZ_ITERS",
    "MACOSX_DEPLOYMENT_TARGET",
    "TOOLCHAINS",
    "COSMIC_BOOTSTRAP_ATTEMPTS",
    "COSMIC_BOOTSTRAP_VERIFY",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "CURL_CA_BUNDLE",
    "ALL_PROXY",
    "HTTPS_PROXY",
    "HTTP_PROXY",
    "NO_PROXY",
    "all_proxy",
    "https_proxy",
    "http_proxy",
    "no_proxy",
  },
  requires = {
    "env:COSMIC_FIXTURE_COMPILES",
    "env:COSMIC_FIXTURE_RUNTIME",
    "env:COSMIC_FIXTURE_SOURCE",
  },
}

local start, finish, supervised = Process.start, Process.finish, Process.supervised
local fifo, await_ready, release = Process.fifo, Process.await_ready, Process.release
-- A call that finds the tool stale rebuilds it from the tree first. Every
-- case takes back the compiles the leg's boot made of the tree
-- ([`seeded_compiles`]), so it compiles only what it edited: what they
-- check is the rebuild's way through the lock, the artifact and the
-- re-entry, which a compile of every module only slows. A case took 41 s
-- at most, all its runs together, beside the file's others on a four-core
-- host (December 23, 2026), so the bound, over three times that, names a
-- hung rebuild rather than a slow one. The driver bounds each test here
-- too (orchestration.tl's `self_rebuild_per_test_timeout_s`), which this
-- leaves room inside for the `rename` case's last run (`rerun_timeout_ns`).
local rebuild_timeout_ns <const> = Clock.seconds(150)

-- The `rename`/`unlink` cases' run once the rebuilt tool is released: it
-- builds the tree from the seeded compiles, runs four tests and writes
-- their coverage: some seconds of one core, which grow with the tree, on a
-- runner that other fixtures load, so not Process.finish's default 30 s.
-- A wait that runs out ends the child with SIGTERM, which says nothing
-- on its streams; the assert after it reports the status and stderr.
local rerun_timeout_ns <const> = Clock.seconds(90)

--- A copy of the leg's compiles (COSMIC_FIXTURE_COMPILES, orchestration.tl's
--- `seed_compiles`) for one case's rebuild to take back
--- (COSMIC_BUILD_CACHE), so one case's rows never stand in another's,
--- and the rows it holds. Its directory is its own and 0700, since
--- internal/build/shared_compiles.tl's `open` refuses a file in a directory
--- another user could write, as a umask of 002 leaves the case's.
local record Seed
  path: string
  rows: integer
end

--- A count, kept where the closure that adds to it can write.
local record Tally
  mut value: integer
end

--- How many compiles `path` holds, and how many of them a build took
--- or made at `since_ns` or later. The table's name carries its
--- format's version (internal/build/cache_formats.tl), so each that matches is
--- counted.
local function compiles_in(path: string, since_ns: integer): integer, integer
  local db = assert(Sqlite.open(path))
  local total: Tally = { value = 0 }
  local used: Tally = { value = 0 }
  local ok, failure = pcall(function(): boolean
    local tables = assert(db:rows(
      "SELECT name FROM sqlite_schema WHERE type = 'table' AND name GLOB 'compiled_v*'"))
    for _, row in ipairs(tables) do
      local counts = assert(db:rows("SELECT count(*), " ..
          "count(*) FILTER (WHERE used_ns >= ?1) FROM \"" .. row:text(1) .. "\"",
        { { integer = since_ns } }))
      total.value = total.value + assert(counts[1]):integer(1)
      used.value = used.value + assert(counts[1]):integer(2)
    end
    return true
  end)
  local _, _ = db:close()
  if not ok then error(failure) end
  return total.value, used.value
end

local function seeded_compiles(case_root: string): Seed
  local dir = case_root .. "/compiles"
  assert(sys.mkdir(dir, 0x1c0))
  local path = dir .. "/cache.db"
  Fixture.copy(Fixture.required("COSMIC_FIXTURE_COMPILES"), path, 0x180)
  local rows, _ = compiles_in(path, 0)
  assert(rows > 0, path .. ": the seed holds no compiles")
  return { path = path, rows = rows }
end

--- Fails `label` unless the rebuilds since `since_ns` took back more of
--- `seed`'s compiles than they compiled: a rebuild that could not open the
--- copy, or whose keys no longer match the boot's, compiles every module
--- and passes, slowly, until it meets the bound this file exists to keep
--- it under. A row a build evicts or drops as damaged counts as one it
--- took, which only loosens the check. `err` is what the rebuilding run
--- said.
local function took_compiles(label: string, seed: Seed, since_ns: integer, err: string)
  assert(not err:find("build: shared compiles:", 1, true),
    label .. ": the rebuild could not take back its compiles; it said:\n" .. err)
  local total, used = compiles_in(seed.path, since_ns)
  local made = total - seed.rows
  local taken = used - made
  assert(taken > made, label .. ": the rebuild took back " .. tostring(taken) ..
      " compiles and made " .. tostring(made))
end

-- Compares exactly the first `length` bytes of `program` against `expected`,
-- which must itself be exactly `length` bytes. A length mismatch on either
-- side, or a byte difference within the compared range, fails with a
-- message. A program longer than `length` still passes, since only its
-- prefix matters.
local function compare_prefix(expected: string, program: string,
                              length: integer): boolean, string
  if #expected ~= length then
    return false, "expected prefix has " .. tostring(#expected) ..
      " bytes, want " .. tostring(length)
  end
  if #program < length then
    return false, "rebuilt artifact prefix has " .. tostring(#program) ..
      " bytes, want " .. tostring(length)
  end
  if program:sub(1, length) ~= expected then
    return false, "rebuilt artifact prefix bytes differ"
  end
  return true, ""
end

-- A fresh tree, the tree the product was booted from
-- (COSMIC_FIXTURE_SOURCE), the same fixture every rebuild/refusal case
-- starts from, but without its tests ([`Fixture.leave_out_tests`]): the tool
-- carries none, and a rebuild would compile each. `kept` names, by their paths
-- from the tree's root, those a case runs.
local function archive_tree(tree: string, kept?: {string})
  Fixture.source_tree(tree)
  Fixture.leave_out_tests(tree)
  for _, path in ipairs(kept or {}) do
    Fixture.copy(Fixture.required("COSMIC_FIXTURE_SOURCE") .. "/" .. path, tree .. "/" .. path)
  end
end

-- Copies the fixture-only runtime into the archived tree's tool,
-- executable, and returns its path. The runtime was booted from the tree
-- the product was, at another path; it is put here as the tool a boot of
-- this copy would have written, built from this copy.
local function place_runtime(fixture_dir: string, tree: string): string
  local program = BuildPaths.directory(tree) .. "/bin/cosmic"
  Fixture.mkdir(BuildPaths.directory(tree) .. "/bin")
  Fixture.retargeted(fixture_dir .. "/runtime.old", program, assert(sys.realpath(tree)), 0x1ed)
  return program
end

-- Makes `edit` (one of internal/ci/tree_markers.tl's, whose edited files
-- internal/build/tree_marker_edits_test.tl type-checks on every local run) to the copy of
-- the tree at `tree`; fails loudly where a marker line is not found, rather
-- than leave the edit unapplied.
local function apply_edit(tree: string, edit: TreeMarkers.Edit)
  local path = tree .. "/" .. edit.path
  local text, missing = TreeMarkers.applied(Fixture.read(path), edit)
  assert(text ~= nil, "marker line not found: " .. missing)
  Fixture.write(path, text)
end

-- Make the fixture runtime stale and verify argv and environment on re-entry.
local function apply_step8_edit(tree: string)
  apply_edit(tree, TreeMarkers.step8)
  -- The spaced argument is a selector too, and `cosmic test` fails on a
  -- selector that matches no test module, so it names one.
  Fixture.mkdir(tree .. "/argument with spaces")
  Fixture.write(tree .. "/argument with spaces/step8_test.tl",
    "local function test_selected()\n  assert(true)\nend\n")
end

-- Marks `cmd/cosmic/docs.tl`'s verdict with an extra line, distinguishable from
-- the runtime's own stale embedded copy -- so a self-rebuilt `docs` verb's
-- output can be told apart from a docs table it merely read unchanged.
local function apply_docs_marker_edit(tree: string)
  apply_edit(tree, TreeMarkers.docs_marker)
end

local function cache_entries(cache: string): integer
  local count = 0
  for _, name in ipairs((assert(Fs.list(cache)))) do
    if name:match("^core%-") then count = count + 1 end
  end
  return count
end

-- The `rename`/`unlink` self-rebuild race: the fixture-only runtime pauses
-- right after adopting its own descriptors, the artifact is renamed away or
-- unlinked from under it, and the release makes it re-enter and rebuild
-- itself from the database at the same logical path. Then, in the same
-- case, a core input edit is checked to be refused without touching the
-- artifact.
local function run_rebuild_case(fixture_dir: string,
                                tmp: string, action: string)
  local case_root = tmp .. "/case-" .. action
  local tree = case_root .. "/tree"
  local cache = case_root .. "/cache"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  archive_tree(tree, { "internal/build/embed_test.tl" })
  local program = place_runtime(fixture_dir, tree)
  local original_hash = Fixture.hash(program)
  local prefix_length = Fixture.read_prefix_length(fixture_dir)
  apply_step8_edit(tree)

  local ready = fifo(case_root, diagnostics, "ready-" .. action)
  local go = fifo(case_root, diagnostics, "go-" .. action)

  local seed = seeded_compiles(case_root)
  local since = Clock.now_ns()
  supervised(function(active: Process.Fleet)
    local values = Fixture.environment({
      COSMIC_BUILD_CACHE = seed.path,
      COSMIC_PORTABLE_CACHE = cache,
      COSMIC_PORTABLE_STARTUP_TEST_READY = ready,
      COSMIC_PORTABLE_STARTUP_TEST_GO = go,
      COSMIC_STEP8_REENTRY = "kept with spaces",
    })
    local child = start("rebuild-" .. action,
      { program, "test", "internal/build/embed_test.tl", "argument with spaces" }, tree, values,
      diagnostics)
    Process.adopt(active, child)

    await_ready(case_root, diagnostics, "first-" .. action, ready, child)
    local entries_before = cache_entries(cache)
    assert(entries_before == 1,
      action .. ": expected exactly one cache entry before rebuild, found " ..
        tostring(entries_before))

    if action == "rename" then
      assert(Fs.rename(program, case_root .. "/adopted-artifact"))
    else
      assert(Fs.remove(program))
    end

    release(case_root, diagnostics, "first-" .. action, go)
    -- The rebuilt artifact starts once more at the same logical path.
    await_ready(case_root, diagnostics, "second-" .. action, ready,
      child, rebuild_timeout_ns)
    release(case_root, diagnostics, "second-" .. action, go)

    local result = finish(child, rerun_timeout_ns)
    assert(result.ok, action .. ": self-rebuild child did not exit " ..
        "successfully (code " .. tostring(result.code) .. ", signal " ..
        tostring(result.signal) .. ", timed out " .. tostring(result.timed_out) ..
        "); it said:\n" .. Fixture.read(child.err))

    Fixture.assert_executable(program)
    assert(Fixture.read(child.out):match(
      "test: %d+ tests? passed in [^;]+; [1-9][0-9]* ran, 0 stood"),
      action .. ": self-rebuild output did not match the expected pattern")
    local err = Fixture.read(child.err)
    took_compiles(action, seed, since, err)
    local stale_lines = Fixture.count_occurrences(err,
      "the tool is stale; rebuilding it from the tree")
    assert(stale_lines == 1, action .. ": self-rebuild reported " ..
        tostring(stale_lines) .. " stale-rebuild lines, want 1")
    assert(not err:find("the tool is still stale after a reboot", 1, true),
      action .. ": the tool is still stale after its own rebuild")

    local expected_prefix = Fixture.read(fixture_dir .. "/runtime.old.prefix")
    local matched, mismatch =
      compare_prefix(expected_prefix, Fixture.read(program), prefix_length)
    assert(matched, action .. ": " .. mismatch)

    local entries_after = cache_entries(cache)
    assert(entries_after == entries_before,
      action .. ": self-rebuild changed the cache entry count from " ..
        tostring(entries_before) .. " to " .. tostring(entries_after))
    assert(Fixture.hash(program) ~= original_hash,
      action .. ": self-rebuild did not change the artifact")

    -- A core input cannot be represented by a database-only rebuild; with
    -- COSMIC_AUTO_BOOT=0 the tool refuses rather than running zig.
    local startup_h = tree .. "/core/startup.h"
    Fixture.write(startup_h, Fixture.read(startup_h) ..
        "\n/* step-8 core-change fixture */\n")
    local before_refusal = Fixture.hash(program)
    local refusal_values = Fixture.environment({
      COSMIC_PORTABLE_CACHE = cache,
      COSMIC_STEP8_REENTRY = "kept with spaces",
      COSMIC_AUTO_BOOT = "0",
    })
    local refused = Fixture.call_with_environment("core-change-" .. action,
      { program, "test", "internal/build/embed_test.tl", "argument with spaces" }, tree, diagnostics,
      refusal_values)
    assert(refused.result.code == 3,
      action .. ": core-change refusal exit status was " ..
        tostring(refused.result.code) .. ", want 3")
    Fixture.contains(refused.err, "the tool is stale; run bin/zig build boot")
    assert(Fixture.hash(program) == before_refusal,
      action .. ": core-change refusal touched the artifact")
    assert(cache_entries(cache) == entries_before,
      action .. ": core-change refusal changed the cache entry count")
    -- An option the tree may have added is not refused by a stale tool
    -- as a usage error: the staleness is found first.
    local optioned = Fixture.call_with_environment("core-change-option-" .. action,
      { program, "uses", "--an-option-this-tool-lacks" }, tree, diagnostics,
      refusal_values)
    assert(optioned.result.code == 3,
      action .. ": a stale tool refused an unknown option with exit status " ..
        tostring(optioned.result.code) .. ", want 3")
    Fixture.contains(optioned.err, "the tool is stale; run bin/zig build boot")
    -- Running a file builds the tree as `test` does, and meets the same guard.
    local ran = Fixture.call_with_environment("core-change-file-" .. action,
      { program, "internal/build/embed_test.tl" }, tree, diagnostics, refusal_values)
    assert(ran.result.code == 3,
      action .. ": a stale tool ran a file with exit status " ..
        tostring(ran.result.code) .. ", want 3")
    Fixture.contains(ran.err, "the tool is stale; run bin/zig build boot")
  end)
end

-- One of the three ways a stale tool (a pinned Lua version, an edited
-- checker, or an edited launcher generator) is refused outright, when
-- COSMIC_AUTO_BOOT=0 says not to boot, without ever reaching `test.run` or
-- touching the artifact.
local function run_refusal_case(fixture_dir: string,
                                tmp: string, name: string)
  local case_root = tmp .. "/refuse-" .. name
  local tree = case_root .. "/tree"
  local cache = case_root .. "/cache"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  archive_tree(tree)
  local program = place_runtime(fixture_dir, tree)
  local before = Fixture.hash(program)

  if name == "lua-pin" then
    local pin = tree .. "/vendor/lua/PIN"
    Fixture.write(pin, Fixture.read(pin) .. "\n# refusal fixture\n")
  elseif name == "tl-checker" then
    local checker = tree .. "/lang/check/init.tl"
    -- A line of code: a seed file's comment moves no fingerprint.
    local moved, edits = Fixture.read(checker):gsub("\nreturn Check%s*$", "\nlocal refusal_fixture <const> = 1\nreturn Check\n")
    assert(edits == 1, "lang/check/init.tl no longer ends with `return Check`: the refusal case edits nothing")
    Fixture.write(checker, moved)
  elseif name == "launcher" then
    local launcher = tree .. "/internal/build/launcher.tl"
    Fixture.write(launcher, Fixture.read(launcher) ..
        "\n-- refusal fixture\n")
  else
    error("unknown refusal fixture: " .. name)
  end

  local values = Fixture.environment({ COSMIC_PORTABLE_CACHE = cache,
    COSMIC_AUTO_BOOT = "0" })
  local outcome = Fixture.call_with_environment(name .. "-refusal",
    { program, "test" }, tree, diagnostics, values)
  assert(outcome.result.code == 3, name .. ": refusal exit status was " ..
      tostring(outcome.result.code) .. ", want 3")
  Fixture.contains(outcome.err, "the tool is stale; run bin/zig build boot")
  assert(Fixture.hash(program) == before, name .. ": refusal touched the " ..
      "artifact")
end

-- A pure unit test of [`compare_prefix`] itself, with three synthetic cases: an
-- exact match, a program too short to hold the expected prefix, and a mutated
-- byte within the compared range.
local function test_self_rebuild_prefix_comparison(_tmp: string)
  local expected = "abc"
  local matched, mismatch = compare_prefix(expected, "abc-suffix", 3)
  assert(matched, mismatch)

  local short_ok = compare_prefix(expected, "ab", 3)
  assert(not short_ok, "short prefix comparison unexpectedly passed")

  local mutated_ok = compare_prefix(expected, "axc-suffix", 3)
  assert(not mutated_ok, "mutated prefix comparison unexpectedly passed")
end

-- Marks `internal/build/fix/init.tl`'s verb with an extra line, as the docs marker
-- does for `docs`: a `fix` the stale tool ran itself would not print it.
local function apply_fix_marker_edit(tree: string)
  apply_edit(tree, TreeMarkers.fix_marker)
end

-- The runner starts tests in this order: the three longest come first, so none runs on alone at the end.

-- `fix` in cosmic's own tree fixes with the tree's rules and layout, so a
-- tool older than the tree rebuilds itself before it fixes anything.
local function test_self_rebuild_fix_verb(tmp: string)
  local fixture_dir = Fixture.required("COSMIC_FIXTURE_RUNTIME")
  local case_root = tmp .. "/case-fix"
  local tree = case_root .. "/tree"
  local cache = case_root .. "/cache"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  archive_tree(tree)
  local program = place_runtime(fixture_dir, tree)
  local before_hash = Fixture.hash(program)
  apply_fix_marker_edit(tree)

  local seed = seeded_compiles(case_root)
  local since = Clock.now_ns()
  local values = Fixture.environment({ COSMIC_PORTABLE_CACHE = cache,
    COSMIC_BUILD_CACHE = seed.path })
  local outcome = Fixture.call_with_environment("fix-rebuild",
    { program, "check", "internal/build/clock.tl" }, tree, diagnostics, values,
    rebuild_timeout_ns)
  assert(outcome.result.code == 0, "fix: exit status was " ..
      tostring(outcome.result.code) .. ", want 0")
  Fixture.contains(outcome.out, "step8-fix-marker")
  took_compiles("fix", seed, since, Fixture.read(outcome.err))
  local stale_lines = Fixture.count_occurrences(Fixture.read(outcome.err),
    "the tool is stale; rebuilding it from the tree")
  assert(stale_lines == 1, "fix: reported " .. tostring(stale_lines) ..
      " stale-rebuild lines, want 1")
  assert(Fixture.hash(program) ~= before_hash,
    "fix: self-rebuild did not change the artifact")

  local second = Fixture.call_with_environment("fix-fresh",
    { program, "check", "internal/build/clock.tl" }, tree, diagnostics, values)
  assert(second.result.code == 0, "fix: second exit status was " ..
      tostring(second.result.code) .. ", want 0")
  Fixture.contains(second.out, "step8-fix-marker")
  assert(not Fixture.read(second.err):find("the tool is stale", 1, true),
    "fix: second invocation reported staleness though the tool is fresh")

  -- Files apart from the tool that the build refuses, one for what it holds and one that requires it: a run that
  -- names neither passes and says so, and a run that names either fails.
  Fixture.write(tree .. "/scratch_apart.tl", "local record scratch_apart\n  size: integer\nend\n\n" ..
      "scratch_apart.size = \"not an integer\"\n\nreturn scratch_apart\n")
  Fixture.write(tree .. "/scratch_reader.tl",
    "local Apart = require(\"scratch_apart\")\n\nprint(tostring(Apart.size))\n")
  local note = "check: note: the build left out files apart from the tool that it refused"
  for index, named in ipairs({ "internal/build/clock.tl", "scratch_apart.tl", "scratch_reader.tl" }) do
    local want = if index == 1 then 0 else 1 end
    local run = Fixture.call_with_environment("check-apart-" .. tostring(index),
      { program, "check", named }, tree, diagnostics, values)
    local said = Fixture.read(run.out) .. Fixture.read(run.err)
    assert(run.result.code == want, "check: with scratch_apart.tl refused, naming " .. named .. " exited " ..
        tostring(run.result.code) .. ", want " .. tostring(want) .. "; it said:\n" .. said)
    assert(said:find("scratch_apart.tl:5:", 1, true) ~= nil,
      "check: naming " .. named .. " did not say why scratch_apart.tl was refused:\n" .. said)
    assert((said:find(note, 1, true) ~= nil) == (index == 1),
      "check: naming " .. named .. ": the note that the run goes on without the refused files is wrong:\n" .. said)
  end
end

-- A stale tool that renames a member of a module it carries is rebuilt twice in the one command: before the rename,
-- and after it, to go on with a tool that knows the new name. It names one path: the files it wrote link to tests, which
-- this tree has none of.
local function test_a_stale_tool_rebuilds_before_and_after_a_rename(tmp: string)
  local fixture_dir = Fixture.required("COSMIC_FIXTURE_RUNTIME")
  local case_root = tmp .. "/case-fix-rename"
  local tree = case_root .. "/tree"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  archive_tree(tree)
  local program = place_runtime(fixture_dir, tree)
  apply_fix_marker_edit(tree)
  local values = Fixture.environment({ COSMIC_PORTABLE_CACHE = case_root .. "/cache",
    COSMIC_BUILD_CACHE = seeded_compiles(case_root).path })

  local clock_file = tree .. "/internal/build/clock.tl"
  Fixture.write(clock_file, (Fixture.read(clock_file):gsub("\nreturn clock\n$", "\nlocal _ = 1\n%0")))
  local renamed = Fixture.call_with_environment("fix-rename",
    { program, "fix", "--rename", "internal.build.clock.clock.elapsed_ms=ms_since", "internal/build/clock.tl" }, tree,
    diagnostics, values, rebuild_timeout_ns)
  local rename_said = Fixture.read(renamed.err)
  assert(renamed.result.code == 0, "fix --rename: exit status was " .. tostring(renamed.result.code) .. "; it said:\n" ..
      rename_said)
  Fixture.contains(clock_file, "function clock.ms_since(")
  assert(Fixture.count_occurrences(rename_said, "the tool is stale; rebuilding it from the tree") == 2,
    "fix --rename: did not rebuild the tool before and after the rename:\n" .. rename_said)
end

-- A refused module the tool carries: no tool is written, and `check` writes nothing. `fix` writes the checker's rewrite,
-- and goes on or, run again, passes.
local function test_a_refused_module_of_the_tool_writes_no_tool_and_fix_mends_it(tmp: string)
  local fixture_dir = Fixture.required("COSMIC_FIXTURE_RUNTIME")
  local case_root = tmp .. "/case-fix-refused"
  local tree = case_root .. "/tree"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  archive_tree(tree)
  local program = place_runtime(fixture_dir, tree)
  local values = Fixture.environment({ COSMIC_PORTABLE_CACHE = case_root .. "/cache",
    COSMIC_BUILD_CACHE = seeded_compiles(case_root).path })

  local path = tree .. "/cmd/cosmic/docs.tl"
  local broken = Fixture.read(path):gsub("\nreturn docs_verb\n$",
    "\nlocal function mended_fixture(n: integer): string\n  return \"n=\" .. n\nend\nmended_fixture(1)\n%0")
  Fixture.write(path, broken)
  local checked = Fixture.call_with_environment("check-refused-module",
    { program, "check", "cmd/cosmic/docs.tl" }, tree, diagnostics, values, rebuild_timeout_ns)
  assert(checked.result.code == 3 and Fixture.read(path) == broken, "check: rewrote a refused module, or took it")
  -- A project's run, which names files of its own, writes none of the checkout's.
  local project = case_root .. "/project"
  Fixture.mkdir(project .. "/cmd")
  Fixture.write(project .. "/cmd/a.tl", "print(1)\n")
  local elsewhere = Fixture.call_with_environment("fix-elsewhere", { program, "fix", "cmd" }, project, diagnostics, values,
    rebuild_timeout_ns)
  assert(Fixture.read(path) == broken, "fix: a project's run rewrote the checkout; it said:\n" .. Fixture.read(elsewhere.err))
  Fixture.contains(elsewhere.err, "cmd/cosmic/docs.tl:")
  local mended = Fixture.call_with_environment("fix-refused-module",
    { program, "fix", "cmd/cosmic/docs.tl" }, tree, diagnostics, values, rebuild_timeout_ns)
  Fixture.contains(mended.err, "rewrote cmd/cosmic/docs.tl:")
  Fixture.contains(path, "return \"n=\" .. tostring(n)")
end

-- Each way of losing the artifact is a test of its own, so each self-rebuild
-- has a test's whole time limit to itself rather than half of one.
local function test_self_rebuild_after_a_rename(tmp: string)
  run_rebuild_case(Fixture.required("COSMIC_FIXTURE_RUNTIME"), tmp, "rename")
end

local function test_self_rebuild_after_an_unlink(tmp: string)
  run_rebuild_case(Fixture.required("COSMIC_FIXTURE_RUNTIME"), tmp, "unlink")
end

local function test_self_rebuild_refusals(tmp: string)
  local fixture_dir = Fixture.required("COSMIC_FIXTURE_RUNTIME")
  for _, name in ipairs({ "lua-pin", "tl-checker", "launcher" }) do
    run_refusal_case(fixture_dir, tmp, name)
  end
end

--- One way a rebuild by the stale tool fails, and what it then does.
local record FailedRebuild
  name: string
  --- The file the case adds or edits, and what its refusal says of it.
  path: string
  said: string
  --- The line the file ends with, before which `line` is put; none for a file the case adds, holding `line` alone.
  last?: string
  line: string
  auto_boot: string
  boots: boolean
  --- The line run, `docs` of a module by default.
  words?: {string}
  --- What the boot is handed to rewrite, "" by default.
  mends?: string
end

-- A rebuild the stale tool cannot finish boots only where the compiler
-- moved, since its own compiler may then be what refuses the tree. A
-- stand-in for the pinned release says whether bin/zig ran, and with
-- what, and builds nothing.
local function run_failed_rebuild_case(tmp: string, case: FailedRebuild)
  local fixture_dir = Fixture.required("COSMIC_FIXTURE_RUNTIME")
  local case_root = tmp .. "/case-failed-" .. case.name
  local tree = case_root .. "/tree"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  archive_tree(tree)
  local program = place_runtime(fixture_dir, tree)
  local before = Fixture.hash(program)
  local file = tree .. "/" .. case.path
  local last = case.last
  if last == nil then
    Fixture.mkdir((file:gsub("/[^/]*$", "")))
    Fixture.write(file, case.line .. "\n")
  else
    local text = Fixture.read(file)
    local ending = "\n" .. last .. "\n"
    assert(text:sub(-#ending) == ending, case.path .. " no longer ends with `" .. last .. "`: the case edits nothing")
    Fixture.write(file, text:sub(1, -#ending) .. case.line .. ending)
  end

  local ran = case_root .. "/ran"
  local stand_in = case_root .. "/stand-in"
  Fixture.write(stand_in, "#!/bin/sh\necho \"$* mends=$COSMIC_BOOT_MENDS.\" >> '" .. ran .. "'\nexit 1\n")
  assert(sys.chmod(stand_in, 0x1ed))
  local seed = seeded_compiles(case_root)
  local since = Clock.now_ns()
  local line: mut {string} = { program }
  for _, word in ipairs(case.words or { "docs", "cosmic.child" }) do
    line[#line + 1] = word
  end
  local outcome = Fixture.call_with_environment("failed-rebuild-" .. case.name, line, tree, diagnostics, Fixture.environment({
    COSMIC_PORTABLE_CACHE = case_root .. "/cache",
    COSMIC_BUILD_CACHE = seed.path,
    COSMIC_AUTO_BOOT = case.auto_boot,
    COSMIC_BOOTSTRAP = stand_in,
    COSMIC_BOOTSTRAP_VERIFY = "",
  }), rebuild_timeout_ns)
  local err = Fixture.read(outcome.err)
  assert(outcome.result.code == 3, case.name .. ": exit status was " .. tostring(outcome.result.code) ..
      ", want 3; it said:\n" .. err)
  Fixture.contains(outcome.err, "the tool is stale; rebuilding it from the tree")
  Fixture.contains(outcome.err, case.said)
  -- A file the case adds stops the build before it compiles any.
  if last ~= nil then took_compiles(case.name, seed, since, err) end
  local booted = if assert(Fs.status(ran)).exists then Fixture.read(ran) else "" end
  if case.boots then
    Fixture.contains(outcome.err, "its compiler or checker has changed; booting it instead of rebuilding")
    assert(booted:find("internal/build/zig.tl build boot", 1, true) ~= nil,
      case.name .. ": no boot was started; bin/zig ran: " .. booted .. "; it said:\n" .. err)
    assert(booted:find("mends=" .. (case.mends or "") .. ".", 1, true) ~= nil,
      case.name .. ": the boot was handed other files to rewrite; bin/zig ran: " .. booted)
  else
    assert(booted == "", case.name .. ": a boot was started: " .. booted)
    assert((err:find("run bin/zig build boot", 1, true) ~= nil) == (case.auto_boot == "0"),
      case.name .. ": whether it says to boot is wrong; it said:\n" .. err)
  end
  assert(Fixture.hash(program) == before, case.name .. ": a failed rebuild touched the artifact")
end

-- A line the tool's checker refuses.
local refused_line <const> = "local refusal_fixture: integer = \"no\""

-- internal/build/plans.tl is in the compile identity
-- (internal/build/code_identity.tl) as one of its own roots.
local function test_a_rebuild_that_fails_once_the_compiler_moved_boots(tmp: string)
  run_failed_rebuild_case(tmp, { name = "compiler", path = "internal/build/plans.tl", said = "internal/build/plans.tl:",
    last = "return plans", line = refused_line, auto_boot = "1", boots = true,
    words = { "fix", "./internal/build/plans.tl" }, mends = "internal/build/plans.tl" })
end

-- lang/positions.tl is in the compile identity through the
-- checker. Where a boot may not start by itself, the run says to start
-- one.
local function test_a_rebuild_that_fails_once_the_checker_moved_says_to_boot(tmp: string)
  run_failed_rebuild_case(tmp, { name = "checker", path = "lang/positions.tl",
    said = "lang/positions.tl:", last = "return positions", line = refused_line, auto_boot = "0", boots = false })
end

-- The same refusal in a module neither the compiler nor the checker runs
-- is the tree's own error, and starts no boot.
local function test_a_rebuild_that_fails_on_the_trees_own_error_does_not_boot(tmp: string)
  run_failed_rebuild_case(tmp, { name = "own-error", path = "cmd/cosmic/docs.tl", said = "cmd/cosmic/docs.tl:",
    last = "return docs_verb", line = refused_line, auto_boot = "1", boots = false })
end

-- Two files of one import path stop the build before it records the
-- tree's identities or parses a file. The code that compiles is named
-- from what is staged all the same, by the first of the two files, which
-- the tool carries: it has not moved, and a boot would refuse the tree too.
local function test_a_rebuild_that_fails_on_two_files_of_one_path_does_not_boot(tmp: string)
  run_failed_rebuild_case(tmp, { name = "shared-path", path = "internal/build/plans/init.tl",
    said = "internal/build/plans/init.tl", line = "return {}", auto_boot = "1", boots = false })
end

-- A message of the language server protocol, framed.
local function framed(body: string): string
  return "Content-Length: " .. tostring(#body) .. "\r\n\r\n" .. body
end

-- A session of `cosmic lsp` in a project, its tool outdated by `edit` once the
-- session has begun: the message that would stage the project has the tool
-- rebuilt from its checkout and the process replaced, and the tool that took
-- its place goes on with the session, which it was not sent the start of.
local function lsp_session_across_a_rebuild(program: string, case_root: string,
                                            values: {string:string}, edit: function())
  local project = case_root .. "/project"
  Fixture.mkdir(project)
  local said = case_root .. "/logs/lsp-rebuild.err"
  local fd = assert(Fs.open_write(said)):release()
  local handle <close> = assert(Child.start({ program, "lsp" }, { cwd = project, env = values,
    stdin = "stream", stdout = "stream", stderr = fd, timeout_ns = rebuild_timeout_ns }))
  assert(sys.close(fd))
  local input = assert(handle.stdin_stream)
  local output = assert(handle.stdout_stream)
  local before_hash = Fixture.hash(program)
  assert(input:write(framed('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":"file://' ..
      project .. '","capabilities":{}}}')))
  local answered = ""
  while answered:find('"serverInfo"', 1, true) == nil do
    local chunk, why = output:read()
    assert(chunk ~= nil and chunk ~= false, "lsp: no answer to initialize: " .. tostring(why) .. Fixture.read(said))
    answered = answered .. tostring(chunk)
  end
  edit()
  assert(input:write(framed('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file://' ..
      project .. '/main.tl","languageId":"teal","version":1,"text":"return 1\\n"}}}') ..
      framed('{"jsonrpc":"2.0","id":2,"method":"shutdown"}') .. framed('{"jsonrpc":"2.0","method":"exit"}')))
  assert(input:close())
  local rest = assert(Stream.read_all(output))
  local result = assert(handle:wait(Clock.seconds(30)))
  local err = Fixture.read(said)
  assert(result.code == 0, "lsp: exit status was " .. tostring(result.code) .. ", want 0: " .. err)
  assert(Fixture.count_occurrences(err, "the tool is stale; rebuilding it from the tree") == 1,
    "lsp: the session did not rebuild its tool once: " .. err)
  assert(Fixture.hash(program) ~= before_hash, "lsp: the rebuild did not change the artifact")
  assert(rest:find('/main.tl', 1, true) ~= nil and rest:find('"id":2,"result":null', 1, true) ~= nil,
    "lsp: the session did not go on after the rebuild: " .. rest .. err)
end

-- `cosmic docs` never compiles the tree itself, unlike `test`, so it relies
-- entirely on `internal.build.reboot.stale_exit` to notice a stale embedded copy of
-- `internal.build.docs` and rebuild before running. That is the case AGENTS.md's
-- promise that a tool older than the tree rebuilds itself depends on for
-- a verb other than `test`. A first call against an edited tree rebuilds
-- once and shows the edit; a second, now-fresh call shows it again without
-- rebuilding again.
local function test_self_rebuild_docs_verb(tmp: string)
  local fixture_dir = Fixture.required("COSMIC_FIXTURE_RUNTIME")
  local case_root = tmp .. "/case-docs"
  local tree = case_root .. "/tree"
  local cache = case_root .. "/cache"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  archive_tree(tree)
  local program = place_runtime(fixture_dir, tree)
  local before_hash = Fixture.hash(program)
  local documented = tree .. "/" .. TreeMarkers.docs_marker.path
  local unedited = Fixture.read(documented)
  apply_docs_marker_edit(tree)

  local seed = seeded_compiles(case_root)
  local since = Clock.now_ns()
  local values = Fixture.environment({ COSMIC_PORTABLE_CACHE = cache,
    COSMIC_BUILD_CACHE = seed.path })
  local outcome = Fixture.call_with_environment("docs-rebuild",
    { program, "docs", "cosmic.child" }, tree, diagnostics, values,
    rebuild_timeout_ns)
  assert(outcome.result.code == 0, "docs: exit status was " ..
      tostring(outcome.result.code) .. ", want 0")
  took_compiles("docs", seed, since, Fixture.read(outcome.err))
  Fixture.contains(outcome.out, "step8-docs-marker")
  local stale_lines = Fixture.count_occurrences(Fixture.read(outcome.err),
    "the tool is stale; rebuilding it from the tree")
  assert(stale_lines == 1, "docs: reported " .. tostring(stale_lines) ..
      " stale-rebuild lines, want 1")
  assert(Fixture.hash(program) ~= before_hash,
    "docs: self-rebuild did not change the artifact")

  local second = Fixture.call_with_environment("docs-fresh",
    { program, "docs", "cosmic.child" }, tree, diagnostics, values)
  assert(second.result.code == 0, "docs: second exit status was " ..
      tostring(second.result.code) .. ", want 0")
  Fixture.contains(second.out, "step8-docs-marker")
  assert(not Fixture.read(second.err):find("the tool is stale", 1, true),
    "docs: second invocation reported staleness though the tool is fresh")

  lsp_session_across_a_rebuild(program, case_root, values, function()
    Fixture.write(documented, unedited)
  end)
end

-- A tree whose only refusal is a test's still rebuilds the tool: the tool carries no test, so the rebuild says the
-- refusal and writes it, and the verb goes on with the tree's code. Before, every command refused until the test built.
local function test_self_rebuild_past_a_refused_test(tmp: string)
  local fixture_dir = Fixture.required("COSMIC_FIXTURE_RUNTIME")
  local case_root = tmp .. "/case-refused-test"
  local tree = case_root .. "/tree"
  local cache = case_root .. "/cache"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  archive_tree(tree)
  local program = place_runtime(fixture_dir, tree)
  local before_hash = Fixture.hash(program)
  apply_docs_marker_edit(tree)
  Fixture.write(tree .. "/internal/build/zz_refused_test.tl",
    "local function test_refused()\n  local x: integer = \"no\"\n  assert(x)\nend\n")

  local seed = seeded_compiles(case_root)
  local since = Clock.now_ns()
  local values = Fixture.environment({ COSMIC_PORTABLE_CACHE = cache,
    COSMIC_BUILD_CACHE = seed.path })
  local outcome = Fixture.call_with_environment("refused-test-rebuild",
    { program, "docs", "cosmic.child" }, tree, diagnostics, values,
    rebuild_timeout_ns)
  local err = Fixture.read(outcome.err)
  assert(outcome.result.code == 0, "refused test: exit status was " ..
      tostring(outcome.result.code) .. ", want 0: " .. err)
  took_compiles("refused test", seed, since, err)
  Fixture.contains(outcome.out, "step8-docs-marker")
  Fixture.contains(outcome.err, "internal/build/zz_refused_test.tl")
  Fixture.contains(outcome.err, "only files the tool does not carry")
  assert(Fixture.hash(program) ~= before_hash,
    "refused test: the rebuild did not write the tool")

  local second = Fixture.call_with_environment("refused-test-fresh",
    { program, "docs", "cosmic.child" }, tree, diagnostics, values)
  assert(second.result.code == 0, "refused test: second exit status was " ..
      tostring(second.result.code) .. ", want 0")
  assert(not Fixture.read(second.err):find("the tool is stale", 1, true),
    "refused test: the second run found the tool stale, though it was written")
end

-- Marks `cmd/cosmic/test.tl`'s verb with an extra line, as the fix marker does
-- for `fix`: a `test` the stale tool ran itself would not print it.
local function apply_test_marker_edit(tree: string)
  apply_edit(tree, TreeMarkers.test_marker)
end

-- Runs of one stale tool started at once in one checkout -- an editor's,
-- a watcher's and a terminal's -- rebuild it one at a time: each either
-- rebuilds it or waits for the run that is and re-enters on the tool that
-- run wrote, and every one shows the edit. Unserialized, their rebuilds
-- would write o/cosmic.db, o/carried.db and the tool under one another,
-- and end in "disk I/O error" or "portable program database has no SQLite
-- header" and a spurious "(the tool is stale)" failure. The runs are of
-- `test` on one small test file: `test` writes the working database and
-- so waits for a run that holds it, as `fix` does, but it does not check
-- the tree, which took most of this test's time on a leg with no
-- whole-tree memo. `docs` and `todos` only read, and wait for no run
-- (internal/build/reboot.tl's `stale_exit`): one started while another holds the
-- working database says so and prints at once, from what that run last
-- committed.
local function test_self_rebuild_by_concurrent_runs(tmp: string)
  local fixture_dir = Fixture.required("COSMIC_FIXTURE_RUNTIME")
  local case_root = tmp .. "/case-concurrent"
  local tree = case_root .. "/tree"
  local cache = case_root .. "/cache"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  archive_tree(tree, { "cmd/cosmic/version_test.tl" })
  local program = place_runtime(fixture_dir, tree)
  local before_hash = Fixture.hash(program)
  apply_docs_marker_edit(tree)
  apply_test_marker_edit(tree)

  local seed = seeded_compiles(case_root)
  local since = Clock.now_ns()
  local values = Fixture.environment({ COSMIC_PORTABLE_CACHE = cache,
    COSMIC_BUILD_CACHE = seed.path })
  local said: mut {string} = {}
  supervised(function(active: Process.Fleet)
    for n = 1, 3 do
      Process.adopt(active, start("concurrent-" .. tostring(n),
        { program, "test", "cmd/cosmic/version_test.tl" }, tree, values, diagnostics))
    end
    local rebuilt = 0
    for _, child in ipairs(active.children) do
      local result = finish(child, rebuild_timeout_ns)
      local err = Fixture.read(child.err)
      assert(result.ok, child.label .. ": exit status " ..
          tostring(result.code) .. ", want 0; it said:\n" .. err)
      said[#said + 1] = err
      Fixture.contains(child.out, "step8-test-marker")
      -- Started together, before any rebuild could land, each run meets
      -- the tool stale: it rebuilds, waits for the run that does (or for
      -- one writing o/cosmic.db, which holds the same lock), or finds
      -- that run's rebuild already landed and enters it.
      assert(err:find("the tool is stale; rebuilding it from the tree", 1, true) or
          err:find("in this checkout is [^\n]*; waiting for it") or
          err:find("rebuilt the tool; entering it", 1, true),
        child.label .. ": neither rebuilt the tool, waited nor entered " ..
          "another's; it said:\n" .. err)
      rebuilt = rebuilt + Fixture.count_occurrences(err,
        "the tool is stale; rebuilding it from the tree")
    end
    assert(rebuilt >= 1, "concurrent: no run rebuilt the tool")
  end)
  took_compiles("concurrent", seed, since, table.concat(said, "\n"))
  assert(Fixture.hash(program) ~= before_hash,
    "concurrent: no run changed the artifact")

  -- Another run holding the working database's write lock, as a build
  -- does while it stages and compiles.
  local working = assert(Sqlite.open(BuildPaths.directory(tree) .. "/build.db", { writable = true }))
  assert(working:exec("BEGIN IMMEDIATE"))
  local read_ok, failure = pcall(function(): boolean
    local reader = Fixture.call_with_environment("concurrent-reader",
      { program, "docs", "cosmic.child" }, tree, diagnostics, values)
    local err = Fixture.read(reader.err)
    assert(reader.result.code == 0, "reader: exit status was " ..
        tostring(reader.result.code) .. ", want 0; it said:\n" .. err)
    Fixture.contains(reader.out, "step8-docs-marker")
    Fixture.contains(reader.err, "not waiting for it, reading what it last committed")
    assert(Fixture.count_occurrences(err, "; waiting for it") == 0,
      "reader: waited for the run holding the working database; it said:\n" .. err)
    return true
  end)
  local _, _ = working:close()
  if not read_ok then error(failure) end
end

-- A run a reboot entered (COSMIC_REBOOTED) that would refuse as still
-- stale refuses at once, though another run holds the rebuild lock: it
-- neither waits for that run nor, re-entering after it, rebuilds, so
-- runs that cannot settle the tool do not rebuild it by turns for good.
local function test_a_rebooted_run_refuses_without_waiting(tmp: string)
  local fixture_dir = Fixture.required("COSMIC_FIXTURE_RUNTIME")
  local case_root = tmp .. "/case-rebooted"
  local tree = case_root .. "/tree"
  local cache = case_root .. "/cache"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  archive_tree(tree)
  local program = place_runtime(fixture_dir, tree)
  local before_hash = Fixture.hash(program)
  apply_docs_marker_edit(tree)

  -- The rebuild lock's SQLite half, which a tool from before the flock
  -- holds alone and every run still waits for (internal.build.rebuild_lock).
  local lock = assert(Sqlite.open(BuildPaths.directory(tree) .. "/rebuild.lock", { writable = true }))
  assert(lock:exec("BEGIN IMMEDIATE"))
  local held_ok, failure = pcall(function(): boolean
    for _, entered in ipairs({ "1", "2" }) do
      local values = Fixture.environment({ COSMIC_PORTABLE_CACHE = cache,
        COSMIC_REBOOTED = entered })
      local outcome = Fixture.call_with_environment("rebooted-" .. entered,
        { program, "docs", "cosmic.child" }, tree, diagnostics, values)
      assert(outcome.result.code == 3, "rebooted " .. entered ..
          ": exit status was " .. tostring(outcome.result.code) .. ", want 3")
      Fixture.contains(outcome.err, "the tool is still stale after a reboot")
      assert(not Fixture.read(outcome.err):find("waiting for it", 1, true),
        "rebooted " .. entered .. ": waited for the rebuild lock")
    end
    -- A stale tool's refusal of a line is not said: the tree may take what it refuses. `pack` is a `fresh` verb, held to
    -- the tree before its line is read; `docs` is asked about once its line is refused.
    for _, verb in ipairs({ "docs", "pack" }) do
      local refused = Fixture.call_with_environment("rebooted-refused-" .. verb, { program, verb, "--zzqq" }, tree,
        diagnostics, Fixture.environment({ COSMIC_PORTABLE_CACHE = cache, COSMIC_REBOOTED = "1" }))
      assert(refused.result.code == 3, verb .. ": exit status was " .. tostring(refused.result.code) .. ", want 3")
      assert(not Fixture.read(refused.err):find("no such option", 1, true),
        verb .. ": a stale tool said its refusal: " .. Fixture.read(refused.err))
    end
    return true
  end)
  local _, _ = lock:close()
  if not held_ok then error(failure) end
  assert(Fixture.hash(program) == before_hash,
    "rebooted: a refusing run changed the artifact")
end

-- A cosmic that is not the tree's own tool (one outside its build
-- directory, as a release, the bootstrap cache's or one on PATH is) is
-- built from no checkout of this path, so the tree is a project to it: it
-- never rebuilds itself from the tree, which would write the tree's tool
-- over its own file. A verb that compiles the tree refuses, since the tree
-- holds the `cosmic` directory only the tool built from it may read, and
-- says to run bin/cosmic.
local function test_a_cosmic_outside_the_tree_is_a_project_to_it_and_rebuilds_nothing(tmp: string)
  local fixture_dir = Fixture.required("COSMIC_FIXTURE_RUNTIME")
  local case_root = tmp .. "/case-foreign"
  local tree = case_root .. "/tree"
  local cache = case_root .. "/cache"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  archive_tree(tree, { "internal/build/embed_test.tl" })
  local program = case_root .. "/elsewhere/cosmic"
  Fixture.mkdir(case_root .. "/elsewhere")
  Fixture.copy(fixture_dir .. "/runtime.old", program, 0x1ed)
  local before_hash = Fixture.hash(program)
  apply_docs_marker_edit(tree)

  local values = Fixture.environment({ COSMIC_PORTABLE_CACHE = cache })
  for _, verb in ipairs({
      { "docs", "cosmic.child" },
      { "test", "internal/build/embed_test.tl" },
      { "internal/build/embed_test.tl" },
      { "uses", "--an-option-this-tool-lacks" },
  }) do
    local argv = { program }
    for _, word in ipairs(verb) do
      argv[#argv + 1] = word
    end
    local outcome = Fixture.call_with_environment("foreign-" .. (assert(verb[1]):gsub("/", "-")),
      argv, tree, diagnostics, values)
    local err = Fixture.read(outcome.err)
    if verb[1] == "test" or verb[1] == "internal/build/embed_test.tl" then
      assert(outcome.result.code ~= 0, assert(verb[1]) .. ": a tool outside the tree compiled it")
      Fixture.contains(outcome.err, "run bin/cosmic")
    end
    assert(not err:find("rebuilding it from the tree", 1, true),
      assert(verb[1]) .. ": a tool outside the tree rebuilt itself")
    assert(Fixture.hash(program) == before_hash,
      assert(verb[1]) .. ": a tool outside the tree was overwritten")
    assert(assert(Fs.status(BuildPaths.directory(tree) .. "/bin/cosmic")).exists == false,
      assert(verb[1]) .. ": a tool outside the tree wrote one into it")
  end
end

-- A tool in the tree's build directory that records another tree (a
-- copy of the tool of a checkout at another path) or none (a tool from
-- before the record) is the tree's own tool of a tree it was not built
-- from. Every verb that needs to know what the tree is refuses and says to
-- boot, rather than go on as if the tree were a project. The boot it names
-- is `self_driven_test.tl`'s, which holds the tool it writes to the tree.
local function test_a_tool_of_the_trees_build_directory_built_from_another_refuses(tmp: string)
  local fixture_dir = Fixture.required("COSMIC_FIXTURE_RUNTIME")
  local case_root = tmp .. "/case-moved"
  local tree = case_root .. "/tree"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  archive_tree(tree, { "internal/build/embed_test.tl" })
  local program = BuildPaths.directory(tree) .. "/bin/cosmic"
  Fixture.mkdir(BuildPaths.directory(tree) .. "/bin")
  local values = Fixture.environment({ COSMIC_PORTABLE_CACHE = case_root .. "/cache" })
  -- Built from another path, and from none.
  for index = 1, 2 do
    local recorded: string? = nil
    if index == 1 then recorded = "/where/the/checkout/was" end
    Fixture.retargeted(fixture_dir .. "/runtime.old", program, recorded, 0x1ed)
    local before_hash = Fixture.hash(program)
    for _, verb in ipairs({ { "docs", "cosmic.child" }, { "todos", "list" }, { "test", "internal/build/embed_test.tl" } }) do
      local argv = { program }
      for _, word in ipairs(verb) do
        argv[#argv + 1] = word
      end
      local outcome = Fixture.call_with_environment("moved-" .. assert(verb[1]), argv, tree, diagnostics, values)
      assert(outcome.result.code ~= 0, assert(verb[1]) .. ": went on as if the tree were a project")
      Fixture.contains(outcome.err, "run bin/zig build boot")
      assert(Fixture.hash(program) == before_hash, assert(verb[1]) .. ": a refusing tool was overwritten")
    end
  end
end
