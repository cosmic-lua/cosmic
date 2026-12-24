local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local ArtifactRow = require("ci.artifact_row")
local Fixture = require("ci.fixture")
local Test = require("cosmic.test")

Test.policy{ profiles = { "system" } }

-- The bound, 2 s, leaves the shell time to print on a slow or loaded
-- runner, and the test, which waits it out, well inside its own 10 s
-- (macos-aarch64 ran a 5 s bound past them, loaded); the elapsed check,
-- well short of the `sleep`, shows the bound is what ended the child.
local function test_child_timeout_retains_diagnostics(tmp: string)
  local diagnostics = tmp .. "/timeout-logs"
  local started = Clock.monotonic_ns()
  local called, failure = pcall(Fixture.run, "timeout",
    { "/bin/sh", "-c", "printf 'before timeout\\n'; exec sleep 60" },
    tmp, diagnostics, nil, Clock.seconds(2))
  local elapsed = Clock.monotonic_ns() - started
  assert(not called and elapsed < Clock.seconds(25),
    "fixture timeout did not remain bounded")
  local diagnostic = tostring(failure)
  assert(diagnostic:find("timed_out=true", 1, true),
    "fixture timeout diagnostic omitted its verdict")
  assert(diagnostic:find("stdout=" .. diagnostics .. "/timeout.out", 1, true) and
      diagnostic:find("stderr=" .. diagnostics .. "/timeout.err", 1, true),
    "fixture timeout diagnostic omitted its retained log paths")
  assert(Fixture.small(diagnostics .. "/timeout.out", 1024) ==
      "before timeout\n", "fixture timeout output was not retained")
  assert(assert(Fs.stat(diagnostics .. "/timeout.err")).kind == "file",
    "fixture timeout stderr was not retained")
end

local function test_target_records_are_exact(tmp: string)
  local valid = "1\t1\trelease\tone\tLinux\tx86_64\n" ..
    "1\t2\tsanitized\ttwo\tLinux\tx86_64\n"
  local path = tmp .. "/valid.tsv"
  Fixture.write(path, valid)
  local targets = Fixture.targets(path)
  assert(#targets == 2 and assert(targets[1]).id == 1 and assert(targets[2]).id == 1 and
      assert(targets[1]).configuration == 1 and assert(targets[2]).configuration == 2)
  local invalid: {string:string} = {
    extra = "1\t1\trelease\tone\tLinux\tx86_64\textra\n",
    unterminated = "1\t1\trelease\tone\tLinux\tx86_64",
    empty = "1\t1\trelease\tone\tLinux\tx86_64\n\n",
    pair = valid .. "1\t1\trelease\tthree\tDarwin\tarm64\n",
    name = valid .. "2\t1\trelease\tone\tDarwin\tarm64\n",
    numeric = "999999999999999999999999\t1\trelease\tone\tLinux\tx86_64\n",
  }
  for name, contents in pairs(invalid) do
    local invalid_path = tmp .. "/" .. name .. ".tsv"
    Fixture.write(invalid_path, contents)
    local accepted, _ = pcall(Fixture.targets, invalid_path)
    assert(not accepted,
      "invalid target records were accepted: " .. name)
  end
end

local function test_call_with_descriptors_opens_each_path(tmp: string)
  Fixture.write(tmp .. "/eight", "eight;")
  Fixture.write(tmp .. "/nine", "nine")
  local outcome = Fixture.call_with_descriptors("descriptors",
    { "/bin/sh", "-c", "cat <&8; cat <&9" }, tmp, tmp .. "/logs",
    Fixture.environment(), { [8] = tmp .. "/eight", [9] = tmp .. "/nine" })
  assert(outcome.result.ok and Fixture.read(outcome.out) == "eight;nine",
    "the child did not read the files on its descriptors")
end

local function test_call_with_descriptors_refuses_a_missing_path(tmp: string)
  Fixture.write(tmp .. "/eight", "eight")
  local called, failure = pcall(Fixture.call_with_descriptors, "missing",
    { "/bin/sh", "-c", "exit 0" }, tmp, tmp .. "/logs", Fixture.environment(),
    { [8] = tmp .. "/eight", [9] = tmp .. "/absent" })
  assert(not called and tostring(failure):find("absent", 1, true) ~= nil,
    tostring(failure))
  assert(assert(Fs.status(tmp .. "/logs/missing.out")).exists ~= true, "a child started anyway")
end

--- The driver's project holds its namespace but the namespace's own
--- tests: the fixtures and testdata beneath are copied whole.
local function test_a_driver_project_leaves_out_the_namespaces_tests(tmp: string)
  local source = tmp .. "/ci"
  Fixture.mkdir(source .. "/fixtures")
  Fixture.mkdir(source .. "/testdata/sub")
  Fixture.write(source .. "/driver.tl", "return 0\n")
  Fixture.write(source .. "/driver_test.tl", "\n")
  Fixture.write(source .. "/data.json", "{}\n")
  Fixture.write(source .. "/run-local", "#!/bin/sh\n", 0x1ed)
  Fixture.write(source .. "/fixtures/product_test.tl", "\n")
  Fixture.write(source .. "/testdata/sub/case_test.tl", "\n")
  local script = Fixture.driver_project(tmp .. "/project", source)
  assert(script == tmp .. "/project/ci/driver.tl", script)
  for _, kept in ipairs({ "driver.tl", "data.json", "run-local", "fixtures/product_test.tl",
      "testdata/sub/case_test.tl" }) do
    assert(assert(Fs.status(tmp .. "/project/ci/" .. kept)).exists, kept .. " was not copied")
  end
  assert((assert(Fs.stat(tmp .. "/project/ci/run-local")).mode & 0x40) ~= 0, "run-local lost its mode")
  assert(assert(Fs.status(tmp .. "/project/ci/driver_test.tl")).exists ~= true, "the namespace's test was copied")
end

--- A child a fixture starts compiles cold, whatever cache the fixture's
--- own run shares, unless the fixture says otherwise.
local function test_a_fixtures_children_take_no_shared_compiles()
  assert(Fixture.environment()["COSMIC_BUILD_CACHE"] == "0",
    "a fixture's child takes the fixture's shared compiles")
  assert(Fixture.environment({ COSMIC_BUILD_CACHE = "/elsewhere.db" })["COSMIC_BUILD_CACHE"] ==
      "/elsewhere.db", "a fixture cannot give its child a cache")
end

--- A `cosmic test` a fixture's child runs does not sandbox its workers,
--- whatever the fixture's own worker is given (COSMIC_TEST_SANDBOX=1
--- where the leg sandboxes it), unless the fixture says otherwise.
local function test_a_fixtures_children_run_cosmic_test_unsandboxed()
  local sandboxed = { COSMIC_TEST_SANDBOX = "1" }
  local child = Fixture.environment_of(sandboxed)
  assert(child["COSMIC_TEST_SANDBOX"] == "0",
    "a fixture's child sandboxes the workers of a cosmic test it runs")
  assert(sandboxed["COSMIC_TEST_SANDBOX"] == "1")
  assert(Fixture.environment_of(sandboxed, { COSMIC_TEST_SANDBOX = "1" })["COSMIC_TEST_SANDBOX"] ==
      "1", "a fixture cannot choose its child's sandbox")
  assert(Fixture.environment()["COSMIC_TEST_SANDBOX"] == "0")
end

--- A figure a fixture left is read back as the lines of its `.figure` files,
--- in file-name order, and a second of the same name replaces the first.
--- The test cannot set `COSMIC_FIXTURE_FIGURES` in its own process (`Env` has
--- no setter), so it writes the files [`Fixture.figure`] writes, by its own
--- layout, and checks that [`Fixture.figure`] with the variable unset (a test
--- sees only the variables it declares) writes nothing and says so.
local function test_figure_lines_read_back_what_a_fixture_left(tmp: string)
  local directory = tmp .. "/figures"
  Fixture.mkdir(directory)
  assert(#Fixture.figure_lines(directory) == 0 and #Fixture.figure_lines(tmp .. "/absent") == 0)
  Fixture.write(directory .. "/b.figure", "second: 2 ms\n")
  Fixture.write(directory .. "/a.figure", "first: 1 ms\n")
  Fixture.write(directory .. "/notes.txt", "not a figure\n")
  local lines = Fixture.figure_lines(directory)
  assert(#lines == 2 and lines[1] == "first: 1 ms" and lines[2] == "second: 2 ms")
  Fixture.write(directory .. "/a.figure", "first: 5 ms\n")
  assert(Fixture.figure_lines(directory)[1] == "first: 5 ms", "a rewritten figure kept its old line")
  assert(Env.get(Fixture.figures_variable) == nil, "the test is given a figures directory")
  assert(not Fixture.figure("unset", "no directory: 1 ms"), "a figure was written with no directory")
  assert(#Fixture.figure_lines(directory) == 2, "a figure without a directory reached another")
end

--- A fixture that puts a tool in a copy of its tree says which tree the tool is built from, and nothing else of the
--- tool moves.
local function test_a_tool_is_retargeted_to_the_tree_it_is_said_to_be_built_from(tmp: string)
  local bytes = Fixture.synthetic(tmp .. "/scratch.db", "/where/it/was/booted")
  local head = bytes:sub(1, #"the launcher and the manifest")
  Fixture.write(tmp .. "/tool", bytes)
  Fixture.retargeted(tmp .. "/tool", tmp .. "/moved", "/where/it/is/now")
  local meta = Fixture.meta(tmp .. "/moved", tmp .. "/read.db")
  assert(meta["built_from"] == "/where/it/is/now" and meta["boot_hash"] == "kept")
  assert(Fixture.read(tmp .. "/moved"):sub(1, #head) == head, "the head moved")
  Fixture.retargeted(tmp .. "/moved", tmp .. "/old", nil)
  local old = Fixture.meta(tmp .. "/old", tmp .. "/read.db")
  assert(old["built_from"] == nil and old["boot_hash"] == "kept", "a tool older than the row has none")
end

--- Two tools that differ only in the path they were built from are the same bytes once that row is removed, so a
--- fixture can hold a boot at another path to the product with nothing but that row set aside.
local function test_tools_built_from_other_paths_are_one_tool_without_the_row(tmp: string)
  Fixture.write(tmp .. "/near", Fixture.synthetic(tmp .. "/a.db", "/a"))
  Fixture.write(tmp .. "/far", Fixture.synthetic(tmp .. "/b.db", "/home/runner/work/cosmic/cosmic/a/much/longer/path"))
  assert(Fixture.read(tmp .. "/near") ~= Fixture.read(tmp .. "/far"))
  assert(Fixture.stripped(tmp .. "/near", tmp .. "/s.db") == Fixture.stripped(tmp .. "/far", tmp .. "/s.db"),
    "the paths left more than the row")
end

--- A tool rewritten twice is the same bytes as one rewritten once, once the row is removed: the attestation of a
--- portable artifact that was retargeted compares it with the product that was not.
local function test_a_tool_rewritten_twice_is_the_tool_rewritten_once(tmp: string)
  Fixture.write(tmp .. "/tool", Fixture.synthetic(tmp .. "/a.db", "/a"))
  Fixture.retargeted(tmp .. "/tool", tmp .. "/moved", "/elsewhere")
  Fixture.write(tmp .. "/twice", Fixture.stripped(tmp .. "/moved", tmp .. "/s.db"))
  assert(Fixture.read(tmp .. "/twice") == Fixture.stripped(tmp .. "/tool", tmp .. "/s.db"),
    "a second rewrite left its mark")
  assert(Fixture.meta(tmp .. "/twice", tmp .. "/m.db")["boot_hash"] == "kept", "the zeroed header unreads the database")
end

--- The row is read and rewritten in an artifact of any version, and carries
--- the trailer's version through unchanged: a version 3 artifact (what the
--- writer makes) is still version 3 afterwards, whichever cores it stores.
local function test_a_version_3_trailer_is_carried_through_a_rewrite(tmp: string)
  local bytes = Fixture.synthetic(tmp .. "/a.db", "/a")
  assert(ArtifactRow.apart(bytes).version == 3, "the synthetic artifact is version 3")
  local rewritten = ArtifactRow.with(bytes, tmp .. "/b.db", "/elsewhere")
  local parts = ArtifactRow.apart(rewritten)
  assert(parts.version == 3 and parts.magic == "CosmicT1" and parts.head == ArtifactRow.apart(bytes).head,
    "a rewrite changed the trailer's version or the head")
  assert(ArtifactRow.meta(rewritten, tmp .. "/c.db")["built_from"] == "/elsewhere")
end

--- A digest written anew over damaged bytes would hide the damage, so the rewrite refuses them.
local function test_a_damaged_artifact_is_not_rewritten(tmp: string)
  local bytes = Fixture.synthetic(tmp .. "/a.db", "/a")
  local ok, why = pcall(ArtifactRow.with, "T" .. bytes:sub(2), tmp .. "/b.db", nil)
  assert(not ok and tostring(why):find("do not match the digest", 1, true) ~= nil, tostring(why))
end

--- What a child wrote as it ended is seen; one that ends without writing is told, and not waited for.
local function test_a_wait_for_a_childs_file_ends_with_the_child(tmp: string)
  for _, writes in ipairs({ true, false }) do
    local path = tmp .. "/" .. tostring(writes)
    local child <close> = assert(Child.start({ "/bin/sh", "-c", if writes then "echo up > " .. path else "exit 0" end },
      { timeout_ns = Child.FOREVER }))
    assert(Fixture.appears(path, child) == writes)
  end
end

--- A call that exited 0 but whose settle left remains did not succeed,
--- as the runner judges it, and the refusal names the remains.
local function test_a_call_that_left_remains_did_not_succeed(tmp: string)
  assert(Fs.write(tmp .. "/out", ""))
  assert(Fs.write(tmp .. "/err", ""))
  local remains = "child: process group 7 still has members after SIGKILL"
  local ok, raised = pcall(Fixture.succeeded, "left", {
    result = { ok = true, code = 0, stdout = "", stderr = "", truncated = false,
      timed_out = false, captured = {}, remains = remains },
    out = tmp .. "/out", err = tmp .. "/err" })
  assert(not ok, "a call that left remains succeeded")
  assert(tostring(raised):find(remains, 1, true), tostring(raised))
end
