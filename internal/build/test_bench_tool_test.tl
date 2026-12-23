--- End to end: a `bench_*` function of a test file is a test in a plain `cosmic test`, called once, and
--- `cosmic test --bench` times it and prints its line, or its JSON object with `--json`. Each run here is
--- unsandboxed (COSMIC_TEST_SANDBOX=0), so it means the same on every host.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local GitFixture = require("internal.build.git_fixture")
local Json = require("cosmic.json")
local results = require("internal.build.results")
local sys = require("cosmic.sys")
local TestSandboxFixture = require("internal.build.test_sandbox_fixture")
local Test = require("cosmic.test")
-- Required, so the fake's main is of each test's closure.
local _ = require("internal.build.test_against_fake")

--- The program itself, which its tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- A project of one module whose test file holds a test and a bench, and one module with only a test.
local function project(tmp: string): string
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/tally_test.tl", [[
local Bench = require("cosmic.bench")

local function test_adds()
  assert(1 + 1 == 2)
end

local function bench_sum(b: Bench.B)
  b.bytes = 8
  b.reset()
  local total = 0
  for i = 1, b.n do total = total + i end
end
]]))
  assert(Fs.write(root .. "/plain_test.tl", [[
local function test_plain()
  assert(true)
end
]]))
  return root
end

--- The samples of `arm` in the round the output `out` says it kept.
local function kept(out: string, arm: string): {results.Sample}
  local id, path = out:match("kept round (bench%-%d+) in ([^\n]+)")
  assert(id ~= nil and path ~= nil, out)
  local db = assert(results.open(path))
  local samples = assert(results.bench_samples(db, id, arm))
  local _, _ = db:close()
  return samples
end

local function run(root: string, args?: {string}): string, integer?
  local ran = TestSandboxFixture.unsandboxed(root, {}, args)
  return ran.text, ran.code
end

local function test_a_plain_run_calls_a_bench_once_as_a_test(tmp: string)
  local root = project(tmp)
  local out, code = run(root)
  assert(code == 0, out)
  assert(not out:find("NO ASSERT", 1, true), out)
  assert(not out:find("ns/op", 1, true), out)
  assert(out:find("3 tests", 1, true), out)
  -- The run kept each test's time: a bench run, which keeps none, names the store.
  local timed, _ = run(root, { "--bench", "--rounds", "1", "--target-ms", "1" })
  local path = assert(timed:match("kept round bench%-%d+ in ([^\n]+)"), timed)
  local db: results.Store = assert(results.open(path))
  local times = assert(results.test_times(db, "tally_test.tl", "test_adds"))
  local _, _ = db:close()
  assert(#times == 1 and times[1]!.arm == "this" and times[1]!.ns > 0 and times[1]!.outcome == "pass", timed)
  -- A run in which every verdict stands keeps no round.
  local again, again_code = run(root)
  assert(again_code == 0 and again:find("3 stood", 1, true) ~= nil, again)
  db = assert(results.open(path))
  local rounds = assert(db:rows("SELECT count(*) FROM rounds WHERE id LIKE 'tests-%'"))
  local _, _ = db:close()
  assert(rounds[1]!:integer(1) == 1, again)
end

local function test_a_bench_run_prints_each_bench_line_and_no_test(tmp: string)
  local root = project(tmp)
  local out, code = run(root, { "--bench", "--rounds", "2", "--target-ms", "1" })
  assert(code == 0, out)
  local _, lines = out:gsub("ns/op", "")
  assert(lines == 1, out)
  assert(out:find("tally_test.tl:bench_sum ", 1, true) and out:find(" GB/s", 1, true), out)
  local samples = kept(out, "this")
  assert(#samples == 2 and samples[2]!.bench == "tally_test.tl:bench_sum" and samples[2]!.rep == 2, out)
  assert(samples[1]!.bytes == 8 and samples[1]!.n >= 1 and samples[1]!.ns_per_op > 0, out)
end

local function test_a_bench_run_with_json_prints_one_object_per_bench(tmp: string)
  local root = project(tmp)
  local out, code = run(root, { "--bench", "--json", "--rounds", "3", "--target-ms", "1" })
  assert(code == 0, out)
  local line = assert(out:match('({"[^\n]*})'), out)
  local value = assert(Json.decode_object(line))
  assert(value["name"] == "tally_test.tl:bench_sum" and value["rounds"] == 3 and value["bytes"] == 8, line)
end

local function test_a_bench_run_with_json_writes_nothing_but_the_objects_on_stdout(tmp: string)
  local root = project(tmp)
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  local started = Test.cosmic({ "test", "--bench", "--json", "--rounds", "1", "--target-ms", "1" }, { cwd = root,
    env = env, stdout = "capture", stderr = "capture", process_group = true, timeout_ns = Clock.seconds(60) })
  local ran = assert(Child.run(started.argv, started.options))
  local out, err = ran.stdout or "", ran.stderr or ""
  assert(ran.code == 0, out .. err)
  assert(out:find("^{[^\n]*}\n$"), out)
  assert(err:find("kept round bench-", 1, true) and err:find("1 test passed", 1, true), err)
end

local function test_a_bench_option_without_bench_is_refused(tmp: string)
  local root = project(tmp)
  for _, flag in ipairs({ { "--rounds", "2" }, { "--target-ms", "1" }, { "--json" } }) do
    local out, code = run(root, flag)
    assert(code == 2, out)
    assert(out:find(flag[1]! .. " is an option of a bench run", 1, true), out)
  end
end

local function test_a_bench_run_of_a_module_with_no_bench_is_refused(tmp: string)
  local root = project(tmp)
  local out, code = run(root, { "--bench", "plain_test.tl" })
  assert(code ~= 0, out)
  assert(out:find("--bench: no bench in", 1, true), out)
end

local function test_a_bench_that_raises_fails_the_plain_run(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/broken_test.tl", [[
local Bench = require("cosmic.bench")

local function bench_raises(b: Bench.B)
  b.reset()
  error("renamed away")
end
]]))
  local out, code = run(root)
  assert(code ~= 0, out)
  assert(out:find("broken_test bench_raises: ", 1, true) and out:find("renamed away", 1, true), out)
end

local function test_each_timed_batch_is_handed_an_empty_directory(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/files_test.tl", [[
local Bench = require("cosmic.bench")
local Fs = require("cosmic.fs")

local function bench_writes_one_file(b: Bench.B)
  assert(#assert(Fs.list(b.dir)) == 0, "the last batch's file is still in " .. b.dir)
  assert(Fs.write(b.dir .. "/one", "x"))
  b.reset()
  for _ = 1, b.n do local _ = assert(Fs.read(b.dir .. "/one")) end
end
]]))
  local out, code = run(root, { "--bench", "files_test.tl", "--rounds", "2", "--target-ms", "1" })
  assert(code == 0, out)
  assert(out:find("files_test.tl:bench_writes_one_file ", 1, true), out)
end

--- An old cosmic that times `tally_test.tl:bench_sum` at a second an operation ([`internal.build.test_against_fake`]).
local function old_cosmic(tmp: string): string
  local path = tmp .. "/old-cosmic"
  assert(Fake.place(assert(Fake.build(tmp .. "/fake", "internal.build.test_against_fake")), path))
  return path
end

local function test_against_compares_each_bench_on_two_binaries(tmp: string)
  local root = project(tmp)
  local out, code = run(root, { "--bench", "--against", old_cosmic(tmp), "--rounds", "6", "--target-ms", "1",
    "tally_test.tl" })
  assert(code == 0, out)
  assert(out:find("best of 6", 1, true), out)
  local line = assert(out:match("\n(tally_test%.tl:bench_sum [^\n]*)"), out)
  assert(line:find(" 1000000000 ", 1, true) and line:sub(-6) == "faster", line)
  local old, new = kept(out, "old"), kept(out, "new")
  assert(#old == 6 and #new == 6 and old[6]!.rep == 6 and old[1]!.bench == "tally_test.tl:bench_sum", out)
  assert(old[1]!.ns_per_op == 1e9 and new[1]!.ns_per_op < 1e9, out)
end

local function test_against_with_json_prints_one_comparison_per_bench(tmp: string)
  local root = project(tmp)
  local old = old_cosmic(tmp)
  local out, code = run(root, { "--bench", "--json", "--against", old, "--rounds", "6", "--target-ms", "1" })
  assert(code == 0, out)
  local value = assert(Json.decode_object((assert(out:match('({"[^\n]*})'), out))))
  assert(value["name"] == "tally_test.tl:bench_sum" and value["rounds"] == 6 and value["verdict"] == "faster", out)
  local binary = Json.string_of(Json.object_of(value["old"])!["binary"])!
  assert(binary:sub(-11) == "/old-cosmic", out)
end

local function test_against_refuses_too_few_rounds_and_a_binary_alone(tmp: string)
  local root = project(tmp)
  local old = old_cosmic(tmp)
  local out, code = run(root, { "--bench", "--against", old, "--rounds", "5" })
  assert(code == 2, out)
  assert(out:find("at least 6 rounds", 1, true), out)
  out, code = run(root, { "--bench", "--binary", old })
  assert(code == 2, out)
  assert(out:find("no such option: --binary; the new side is the cosmic that runs the command", 1, true), out)
  out, code = run(root, { "--against", old })
  assert(code == 2, out)
  assert(out:find("--against is an option of a bench run", 1, true), out)
  out, code = run(root, { "--bench", "--against", tmp .. "/absent" })
  assert(code == 2, out)
  assert(out:find("--against " .. tmp .. "/absent", 1, true), out)
end

local function test_against_copies_what_a_bench_requires_and_the_testdata_it_names(tmp: string)
  local root = project(tmp)
  assert(Fs.mkdirs(root .. "/testdata/words"))
  assert(Fs.write(root .. "/testdata/words/one.txt", "one"))
  assert(Fs.write(root .. "/helper.tl", "local record helper\n  word: string\nend\nhelper.word = 'one'\nreturn helper\n"))
  -- The bench is tally_test.tl's, which the fake times; its body raises unless both reached the copy.
  assert(Fs.write(root .. "/tally_test.tl", [[
local Bench = require("cosmic.bench")
local Fs = require("cosmic.fs")
local helper = require("helper")

local function bench_sum(b: Bench.B)
  assert(Fs.read("testdata/words/one.txt")! == helper.word)
  b.reset()
  for _ = 1, b.n do local _ = helper.word end
end
]]))
  local out, code = run(root, { "--bench", "--against", old_cosmic(tmp), "--rounds", "6", "--target-ms", "1",
    "tally_test.tl" })
  assert(code == 0, out)
  assert(out:find("tally_test.tl:bench_sum ", 1, true), out)
end

--- The directories of `dir` a compare keeps its copies in.
local function copies(dir: string): {string}
  local out: mut {string} = {}
  for _, name in ipairs(assert(Fs.list(dir))) do
    if name:sub(1, 15) == "cosmic-against-" then out[#out + 1] = name end
  end
  return out
end

--- A bench one side has alone, and a run whose every bench is skipped, end the compare before its rounds: 5, as nothing was compared.
local function test_against_refuses_what_one_side_did_not_time(tmp: string)
  local root = project(tmp)
  local text = assert(Fs.read(root .. "/tally_test.tl"))
  assert(Fs.write(root .. "/tally_test.tl", text .. "\nlocal function bench_new(b: Bench.B)\n  for _ = 1, b.n do end\nend\n"))
  local args: mut {string} = { "--bench", "--against", old_cosmic(tmp), "--rounds", "6", "--target-ms", "1", "tally_test.tl" }
  local ran = TestSandboxFixture.unsandboxed(root, { TEST_AGAINST_FAKE_ONCE = tmp .. "/once" }, args)
  local out, code = ran.text, ran.code
  assert(code == 5 and out:find("did not time tally_test.tl:bench_new; name benches that both sides have", 1, true) ~= nil, out)
  local lacking = 'local Test = require("cosmic.test")\nTest.policy{ requires = { "path:/nowhere/at/all" }, grants = { { path = "/nowhere/at/all", letters = "r" } } }\n'
  assert(Fs.write(root .. "/tally_test.tl", lacking .. text))
  out, code = run(root, args)
  assert(code == 5 and out:find("the new cosmic [^\n]* timed no bench of tally_test%.tl; ") ~= nil, out)
  -- A file named beside one that is timed is not left out in silence; one a directory holds is.
  assert(Fs.write(root .. "/tally_test.tl", text))
  assert(Fs.mkdirs(root .. "/other"))
  assert(Fs.write(root .. "/other/skipped_test.tl", lacking .. "local Bench = require(\"cosmic.bench\")\n" ..
      "local function bench_none(b: Bench.B)\n  for _ = 1, b.n do end\nend\n"))
  args[#args + 1] = "other/skipped_test.tl"
  out, code = run(root, args)
  assert(code == 5 and out:find("the new cosmic [^\n]* did not time other/skipped_test%.tl; ") ~= nil, out)
  table.remove(args)
  -- A bench in the text of a string is none of the file's.
  assert(Fs.write(root .. "/plain_test.tl", "local text = [[\nlocal function bench_held() end\n]]\n\n" ..
      "local function test_plain()\n  assert(#text > 0)\nend\n"))
  args[#args + 1] = "plain_test.tl"
  args[#args + 1] = "other"
  out, code = run(root, args)
  assert(code == 0 and out:find("bench_none", 1, true) == nil, out)
  -- A bench only the old side has is not dropped in silence.
  local renamed, count = text:gsub("bench_sum", "bench_total")
  assert(count > 0)
  assert(Fs.write(root .. "/tally_test.tl", renamed))
  out, code = run(root, args)
  assert(code == 5 and out:find("the new cosmic [^\n]* did not time tally_test%.tl:bench_sum; ") ~= nil, out)
end

--- A checkout of cosmic at `tmp`/old whose bin/cosmic is the old cosmic of [`old_cosmic`].
local function old_checkout(tmp: string): string
  local checkout = tmp .. "/old"
  assert(Fs.mkdirs(checkout .. "/bin"))
  assert(Fake.place(assert(Fake.build(tmp .. "/fake", "internal.build.test_against_fake")), checkout .. "/bin/cosmic"))
  return checkout
end

-- A checkout is run in its place with its own bin/cosmic, and so is the new side in this one: nothing is copied,
-- and each bench is named as the checkout names it.
local function test_against_a_checkout_runs_each_side_in_its_own_checkout(tmp: string)
  local root = project(tmp)
  local checkout = old_checkout(tmp)
  assert(Fs.write(checkout .. "/tally_test.tl", assert(Fs.read(root .. "/tally_test.tl"))))
  local own_tmp = tmp .. "/t"
  assert(Fs.mkdirs(own_tmp))
  local ran = TestSandboxFixture.unsandboxed(root, { TMPDIR = own_tmp, TEST_AGAINST_FAKE_CWD = tmp .. "/cwd" },
    { "--bench", "--json", "--against", checkout, "--rounds", "6", "--target-ms", "1", "tally_test.tl" })
  local out, code = ran.text, ran.code
  assert(code == 0, out)
  local cwd = Fs.read(tmp .. "/cwd") or "(none)"
  assert(cwd:match("/old%s*$") ~= nil, cwd .. "\n" .. out)
  assert(#copies(own_tmp) == 0, out)
  local value = assert(Json.decode_object((assert(out:match('({"[^\n]*})'), out))))
  assert(value["name"] == "tally_test.tl:bench_sum" and value["verdict"] == "faster", out)
  local binary = Json.string_of(Json.object_of(value["old"])!["binary"])!
  assert(binary:sub(-15) == "/old/bin/cosmic", out)
  local old, new = kept(out, "old"), kept(out, "new")
  assert(#old == 6 and #new == 6 and old[1]!.ns_per_op == 1e9 and new[1]!.bench == "tally_test.tl:bench_sum", out)
  local empty = tmp .. "/empty"
  assert(Fs.mkdirs(empty))
  out, code = run(root, { "--bench", "--against", empty })
  assert(code == 2, out)
  assert(out:find("/empty is a directory but no checkout of cosmic: it has no bin/cosmic", 1, true), out)
  out, code = run(root, { "--bench", "--against", checkout, "plain_test.tl" })
  assert(code == 2, out)
  assert(out:find("plain_test.tl is not in the old side", 1, true), out)
end

local WHO <const>: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "+0000" }

-- A commit of the checkout's repository is written into the build directory and run there as a checkout; a second
-- compare against the same commit writes nothing.
local function test_against_a_commit_runs_it_written_into_the_build_directory(tmp: string)
  local root = project(tmp)
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"))
  local checkout = old_checkout(tmp)
  assert(Fs.mkdirs(root .. "/bin"))
  assert(Fs.write(root .. "/bin/cosmic", assert(Fs.read(checkout .. "/bin/cosmic")), 0x1ed))
  local repo = assert(Git.open(root))
  assert(repo:add({ "bin/cosmic", "tally_test.tl" }))
  local oid = assert(repo:commit({ message = "old", author = WHO, committer = WHO }))
  -- The new side is this checkout as it is now, without the old cosmic.
  assert(Fs.remove(root .. "/bin/cosmic"))
  local out, code = run(root, { "--bench", "--against", "main", "--rounds", "6", "--target-ms", "1", "tally_test.tl" })
  assert(code == 0, out)
  assert(out:find("writing " .. oid .. " into ", 1, true), out)
  local line = assert(out:match("\n(tally_test%.tl:bench_sum [^\n]*)"), out)
  assert(line:sub(-6) == "faster", line)
  local path = assert(out:match("kept round bench%-%d+ in ([^\n]+)"), out)
  local dir = Fs.dirname(path)
  assert(Fs.read(dir .. "/against.commit")! == oid .. "\n", out)
  assert(Fs.read(dir .. "/against/tally_test.tl")! == Fs.read(root .. "/tally_test.tl")!, out)
  out, code = run(root, { "--bench", "--against", "main", "--rounds", "6", "--target-ms", "1", "tally_test.tl" })
  assert(code == 0, out)
  assert(not out:find("writing ", 1, true), out)
  -- Another commit is written over the first.
  assert(Fs.write(root .. "/tally_test.tl", assert(Fs.read(root .. "/tally_test.tl")) .. "\n-- changed\n"))
  assert(repo:add({ "tally_test.tl" }))
  local second = assert(repo:commit({ message = "second", author = WHO, committer = WHO }))
  out, code = run(root, { "--bench", "--against", "main", "--rounds", "6", "--target-ms", "1", "tally_test.tl" })
  assert(code == 0, out)
  assert(out:find("writing " .. second .. " into ", 1, true), out)
  assert(Fs.read(dir .. "/against.commit")! == second .. "\n", out)
  assert(Fs.read(dir .. "/against/tally_test.tl")!:find("-- changed", 1, true), out)
  out, code = run(root, { "--bench", "--against", "nosuch" })
  assert(code == 2, out)
  assert(out:find("--against nosuch is not on PATH", 1, true) and out:find("as a commit, it names no commit", 1, true), out)
  -- A commit with no bin/cosmic to run is no checkout of cosmic.
  assert(repo:add({ "plain_test.tl" }))
  assert(Fs.mkdirs(root .. "/bin"))
  assert(Fs.write(root .. "/bin/cosmic", "#!/bin/sh\n", 0x1a4))
  assert(repo:add({ "bin/cosmic" }))
  local bare = assert(repo:commit({ message = "not runnable", author = WHO, committer = WHO }))
  out, code = run(root, { "--bench", "--against", bare })
  assert(code == 2, out)
  assert(out:find(bare .. " is no checkout of cosmic: it has no bin/cosmic to run", 1, true), out)
end

-- A commit's link is written as a link, after every file, and its submodule is left out: a submodule's commit is
-- no object of this repository.
local function test_against_a_commit_writes_its_links_and_leaves_out_its_submodules(tmp: string)
  local root = project(tmp)
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"))
  local checkout = old_checkout(tmp)
  local cosmic = GitFixture.loose(root, "blob", assert(Fs.read(checkout .. "/bin/cosmic")))
  local bin = GitFixture.loose(root, "tree", "100755 cosmic\0" .. Codec.unhex(cosmic)!)
  local tally = GitFixture.loose(root, "blob", assert(Fs.read(root .. "/tally_test.tl")))
  local link = GitFixture.loose(root, "blob", "tally_test.tl")
  local oid = GitFixture.loose_commit(root, { { "40000", "bin", bin }, { "120000", "linked.tl", link },
    { "160000", "sub", string.rep("ab", 20) }, { "100644", "tally_test.tl", tally } })
  local out, code = run(root, { "--bench", "--against", oid, "--rounds", "6", "--target-ms", "1", "tally_test.tl" })
  assert(code == 0, out)
  assert(out:find("writing " .. oid .. " into ", 1, true), out)
  local dir = Fs.dirname((assert(out:match("kept round bench%-%d+ in ([^\n]+)"), out))) .. "/against"
  -- readlink fails on anything but a link.
  assert(assert(Fs.readlink(dir .. "/linked.tl")) == "tally_test.tl", out)
  assert(not assert(Fs.status(dir .. "/sub")).exists, out)
end

--- Starts `--against old` on `root` with the old side held asleep, waits for it, ends the compare by SIGTERM and
--- checks it ended the held child, removed its copies, and died of the signal.
local function ended_by_a_signal(tmp: string, root: string, old: string)
  local own_tmp = tmp .. "/t"
  assert(Fs.mkdirs(own_tmp))
  local held = tmp .. "/held"
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["TMPDIR"] = own_tmp
  env["TEST_AGAINST_FAKE_HOLD"] = held
  local started = Test.cosmic({ "test", "--bench", "--against", old, "--rounds", "6", "--target-ms", "1",
    "tally_test.tl" }, { cwd = root, env = env, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local h <close> = assert(Child.start(started.argv, started.options))
  local deadline = Clock.monotonic_ns() + Clock.seconds(50)
  local pid: integer? = nil
  while pid == nil do
    assert(Clock.monotonic_ns() < deadline, "the old side never started")
    local text, _ = Fs.read(held)
    pid = math.tointeger(tonumber(text or ""))
    if pid == nil then assert(Clock.sleep(Clock.ms(10))) end
  end
  assert(h:stop(sys.SIGTERM))
  local result = assert(h:wait())
  assert(result.signal == sys.SIGTERM, (result.stdout or "") .. (result.stderr or ""))
  local alive, _ = sys.kill(pid!, 0)
  assert(not alive, "the held old side, pid " .. tostring(pid) .. ", outlived the compare")
  local left = copies(own_tmp)
  assert(#left == 0, table.concat(left, ", "))
end

-- A SIGTERM while a child runs ends it, removes the copies and ends the compare by the signal.
local function test_against_ended_by_a_signal_removes_its_copies(tmp: string)
  ended_by_a_signal(tmp, project(tmp), old_cosmic(tmp))
end

-- So it does against a checkout, which has no copies.
local function test_against_a_checkout_ended_by_a_signal_ends_its_child(tmp: string)
  local root = project(tmp)
  local checkout = old_checkout(tmp)
  assert(Fs.write(checkout .. "/tally_test.tl", assert(Fs.read(root .. "/tally_test.tl"))))
  ended_by_a_signal(tmp, root, checkout)
end

--- How the round the output `out` says it kept timed.
local function timing_of(out: string): results.Timing
  local id, path = out:match("kept round (bench%-%d+) in ([^\n]+)")
  assert(id ~= nil and path ~= nil, out)
  local db = assert(results.open(path))
  local timing = assert(results.bench_timing(db, id))
  local _, _ = db:close()
  return timing
end

--- The id of a round of six samples of this cosmic's bench that `root`'s
--- store keeps, and what the run that made it printed.
local function stored_round(root: string): string, string
  local out, code = run(root, { "--bench", "--rounds", "6", "--target-ms", "1", "tally_test.tl" })
  assert(code == 0, out)
  return assert(out:match("kept round (bench%-%d+) in"), out), out
end

-- A round the results store keeps is the old side: this cosmic runs as that round timed, with its batch length,
-- and its binary runs no more.
local function test_against_a_stored_round_runs_only_this_cosmic(tmp: string)
  local root = project(tmp)
  local id, stored = stored_round(root)
  local plain = timing_of(stored)
  assert(plain.target_ms == 1 and plain.best_of == 0, stored)
  local out, code = run(root, { "--bench", "--json", "--against", id })
  assert(code == 0, out)
  assert(out:find("compared with " .. id .. " (arm this", 1, true), out)
  assert(out:find("each side is one child", 1, true), out)
  local value = assert(Json.decode_object((assert(out:match('({"[^\n]*})'), out))))
  assert(value["name"] == "tally_test.tl:bench_sum" and value["rounds"] == 6, out)
  local old_side = assert(Json.object_of(value["old"]), out)
  assert(old_side["binary"] == id .. ":this", out)
  assert(out:find("the same binary as this", 1, true), out)
  local new = kept(out, "new")
  assert(#new == 6 and new[1]!.bench == "tally_test.tl:bench_sum", out)
  -- The round this compare kept is timed as its old side was, so a compare with it is like for like too.
  local again = timing_of(out)
  assert(again.target_ms == 1 and again.best_of == 0, out)
  local newer = assert(out:match("kept round (bench%-%d+) in"), out)
  out, code = run(root, { "--bench", "--against", newer })
  assert(code == 0 and out:find("(arm new, ", 1, true) ~= nil and out:find("each side is one child", 1, true) ~= nil, out)
end

--- What a round sets is not the command line's to change; the same --target-ms is no change.
local function test_against_a_stored_round_refuses_to_change_what_it_sets(tmp: string)
  local root = project(tmp)
  local id = stored_round(root)
  local out, code = run(root, { "--bench", "--against", id, "--target-ms", "1" })
  assert(code == 0, out)
  out, code = run(root, { "--bench", "--against", id, "--target-ms", "5" })
  assert(code == 2 and out:find("timed batches of at least 1 ms", 1, true) ~= nil, out)
  out, code = run(root, { "--bench", "--against", id, "--rounds", "8" })
  assert(code == 2 and out:find("the round's samples set the rounds", 1, true) ~= nil, out)
end

--- A compare's round has two arms: "new" unless one is named, and its samples are a child each.
local function test_against_a_stored_compare_takes_one_of_its_two_arms(tmp: string)
  local root = project(tmp)
  local out, code = run(root, { "--bench", "--against", old_cosmic(tmp), "--rounds", "6", "--target-ms", "1",
    "tally_test.tl" })
  assert(code == 0, out)
  local compared = assert(out:match("kept round (bench%-%d+) in"), out)
  local paired = timing_of(out)
  assert(paired.target_ms == 1 and paired.best_of == 3, out)
  out, code = run(root, { "--bench", "--against", compared })
  assert(code == 0 and out:find("(arm new, ", 1, true) ~= nil, out)
  assert(not out:find("each side is one child", 1, true), out)
  out, code = run(root, { "--bench", "--against", compared .. ":nosuch" })
  assert(code == 2 and out:find("the round has the arms new, old; name one", 1, true) ~= nil, out)
  out, code = run(root, { "--bench", "--against", compared .. ":old" })
  assert(code == 0 and not out:find("the same binary as this", 1, true), out)
  local line = assert(out:match("\n(tally_test%.tl:bench_sum [^\n]*)"), out)
  assert(line:sub(-6) == "faster", line)
end

-- A bench round keeps the sha256 of each source file its benches' modules load, so a compare with it says when the
-- code is the same (with the same binary, an A/A) and names each file changed since.
local function test_against_a_stored_round_names_the_files_changed_since(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/adder.tl", "local function add(a: integer, b: integer): integer return a + b end\n" ..
      "return add\n"))
  assert(Fs.write(root .. "/adding_test.tl", [[
local Bench = require("cosmic.bench")
local add = require("adder")

local function bench_add(b: Bench.B)
  b.reset()
  local total = 0
  for i = 1, b.n do total = add(total, i) end
end
]]))
  local out, code = run(root, { "--bench", "--rounds", "6", "--target-ms", "1", "adding_test.tl" })
  assert(code == 0, out)
  local id, path = out:match("kept round (bench%-%d+) in ([^\n]+)")
  assert(id ~= nil and path ~= nil, out)
  local db = assert(results.open(path))
  local files = assert(results.bench_files(db, id))
  local _, _ = db:close()
  assert(files["adder.tl"] ~= nil and files["adding_test.tl"] ~= nil and files["tally_test.tl"] == nil, out)
  out, code = run(root, { "--bench", "--against", id })
  assert(code == 0, out)
  assert(out:find("none of the 2 source files its benches load changed since, and the binary is the same: an A/A", 1,
    true), out)
  assert(Fs.write(root .. "/adder.tl", "local function add(a: integer, b: integer): integer return b + a end\n" ..
      "return add\n"))
  out, code = run(root, { "--bench", "--against", id })
  assert(code == 0, out)
  assert(out:find("1 source file of the 2 its benches load changed since: adder.tl\n", 1, true), out)
  -- A round of two test files' benches names, for a compare of one of them, only the files that one loads.
  out, code = run(root, { "--bench", "--rounds", "6", "--target-ms", "1", "adding_test.tl", "tally_test.tl" })
  assert(code == 0, out)
  local both = assert(out:match("kept round (bench%-%d+) in"), out)
  assert(Fs.write(root .. "/adder.tl", "local function add(a: integer, b: integer): integer return a + b end\n" ..
      "return add\n"))
  out, code = run(root, { "--bench", "--against", both, "tally_test.tl" })
  assert(code == 0 and out:find(" its benches load changed since", 1, true) ~= nil and
      out:find("adder.tl", 1, true) == nil, out)
  out, code = run(root, { "--bench", "--against", both, "adding_test.tl" })
  assert(code == 0 and out:find("1 source file of the 2 its benches load changed since: adder.tl\n", 1, true) ~= nil, out)
  -- A compare's round keeps none: what changed since it is not known.
  local newer = assert(out:match("kept round (bench%-%d+) in"), out)
  out, code = run(root, { "--bench", "--against", newer })
  assert(code == 0 and out:find("names none of its source files", 1, true) ~= nil, out)
end

local function test_against_a_stored_round_refuses_what_it_cannot_compare(tmp: string)
  local root = project(tmp)
  local out, code = run(root, { "--bench", "--rounds", "2", "--target-ms", "1", "tally_test.tl" })
  assert(code == 0, out)
  local id = assert(out:match("kept round (bench%-%d+) in"), out)
  out, code = run(root, { "--bench", "--against", id })
  assert(code == 2 and out:find("a band needs 6 samples, which these benches of the round lack", 1, true) ~= nil and
      out:find("has no bench this checkout can compare with", 1, true) ~= nil, out)
  -- A word shaped as a round's id that the store does not keep is a commit or a binary, as any word is.
  out, code = run(root, { "--bench", "--against", "bench-1" })
  assert(code == 2 and out:find("; and the results store keeps no round bench-1", 1, true) ~= nil, out)
end

--- How many bench rounds the store at `root`'s build directory keeps.
local function rounds_kept(out: string): integer
  local path = assert(out:match("kept round bench%-%d+ in ([^\n]+)"), out)
  local db = assert(results.open(path))
  local rows = assert(db:rows("SELECT count(*) FROM rounds WHERE id LIKE 'bench-%'"))
  local _, _ = db:close()
  return rows[1]!:integer(1)
end

-- A compare with a round keeps one round, its own: the children it times keep none. A bench only this side
-- timed is named and the run exits 1, after it compares the rest.
local function test_against_a_stored_round_keeps_one_round_and_names_a_new_bench(tmp: string)
  local root = project(tmp)
  local out, code = run(root, { "--bench", "--rounds", "6", "--target-ms", "1", "tally_test.tl" })
  assert(code == 0, out)
  local id = assert(out:match("kept round (bench%-%d+) in"), out)
  local before = rounds_kept(out)
  out, code = run(root, { "--bench", "--against", id })
  assert(code == 0, out)
  assert(rounds_kept(out) == before + 1, out)
  assert(Fs.write(root .. "/tally_test.tl", assert(Fs.read(root .. "/tally_test.tl")) .. [[

local function bench_more(b: Bench.B)
  local total = 0
  for i = 1, b.n do total = total + i end
end
]]))
  out, code = run(root, { "--bench", "--against", id, "tally_test.tl" })
  assert(code == 1, out)
  assert(out:find("the round has no samples of: tally_test.tl:bench_more", 1, true), out)
  assert(out:find("\ntally_test.tl:bench_sum ", 1, true) ~= nil, out)
end

-- A round kept before rounds said how they timed is refused: what this side would time like is not known.
local function test_against_a_round_that_does_not_say_how_it_timed_is_refused(tmp: string)
  local root = project(tmp)
  local out, code = run(root, { "--bench", "--rounds", "6", "--target-ms", "1", "tally_test.tl" })
  assert(code == 0, out)
  local id, path = out:match("kept round (bench%-%d+) in ([^\n]+)")
  assert(id ~= nil and path ~= nil, out)
  local db = assert(results.open(path))
  assert(db:run("DELETE FROM bench_rounds WHERE round = ?1", { { text = id } }))
  local _, _ = db:close()
  out, code = run(root, { "--bench", "--against", id })
  assert(code == 2 and out:find("does not say how it timed its benches; keep a new round", 1, true) ~= nil, out)
end

-- A bench whose file the checkout no longer has is left out, said, and the rest are compared.
local function test_against_a_stored_round_leaves_out_a_file_gone(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/other_test.tl", [[
local Bench = require("cosmic.bench")

local function bench_count(b: Bench.B)
  local total = 0
  for i = 1, b.n do total = total + i end
end
]]))
  local out, code = run(root, { "--bench", "--rounds", "6", "--target-ms", "1", "tally_test.tl", "other_test.tl" })
  assert(code == 0, out)
  local id = assert(out:match("kept round (bench%-%d+) in"), out)
  assert(Fs.remove(root .. "/tally_test.tl"))
  out, code = run(root, { "--bench", "--against", id })
  assert(code == 0, out)
  assert(out:find("no longer has the files of these benches of the round: tally_test.tl:bench_sum", 1, true), out)
  assert(out:find("\nother_test.tl:bench_count ", 1, true) ~= nil and not out:find("\ntally_test.tl:bench_sum ", 1, true), out)
end
