--- `cosmic test --mutate` on a project of one module and its test: which refusals the test catches, which survive,
--- the comments that accept a survivor, and the file put back after the run and after a run that was killed.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Test = require("cosmic.test")
local build_paths = require("internal.build.paths")

--- The program itself, which the tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, timeout = 120 }

local GATE <const> = [[
local record gate
end

function gate.check(n: integer): boolean, string
  if n < 0 then return false, "negative" end
  if n > 100 then return false, "too big" end
  -- mutation: redundant: n > 100 refuses it first
  if n > 1000 then return false, "huge" end
  -- mutation: race: no test reaches it
  if n == 7 then
    return false, "seven"
  end
  return true, ""
end

return gate
]]

local GATE_TEST <const> = [[
local gate = require("suite.gate")

local function test_check()
  local ok, why = gate.check(-1)
  assert(not ok and why == "negative")
  local seven, _ = gate.check(7)
  assert(not seven)
  local fine, _ = gate.check(5)
  assert(fine)
end
]]

local function project(tmp: string): string
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/gate.tl", GATE))
  assert(Fs.write(root .. "/suite/gate_test.tl", GATE_TEST))
  return root
end

--- What a run of `cosmic test` with `words` in `root` printed on stdout and on stderr.
local record Ran
  result: Child.Result
  out: string
  err: string
end

--- Runs `cosmic test` with `words` in `root`, unsandboxed whatever this run's switch (a sandbox nested in this test's
--- own may be refused where the host nests only two deep).
local function invoke(root: string, tmp: string, words: {string}): Ran
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["TMPDIR"] = tmp
  local argv: mut {string} = { "test" }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local started = Test.cosmic(argv, {
    cwd = root, env = env, stdout = "capture", stderr = "capture",
    process_group = true, timeout_ns = Clock.seconds(110),
  })
  local result, trouble = Child.run(started.argv, started.options)
  local got = assert(result, trouble)
  return { result = got, out = got.stdout or "", err = got.stderr or "" }
end

--- Each refusal is told: the one the test reaches caught, the one it does not survived, the one a comment accepts
--- accepted, and the one a comment accepts though the test reaches it caught all the same. A caught one is told as it is
--- caught, and the rest at the end. The run fails, and the file is as it was.
local function test_each_refusal_is_told_and_the_file_put_back(tmp: string)
  local root = project(tmp)
  local ran = invoke(root, tmp, { "--mutate", "suite/gate.tl" })
  local said = ran.out .. ran.err
  assert(ran.result.code == 1, said)
  local lines: mut {string} = {}
  for line in ran.out:gmatch("[^\n]+") do
    lines[#lines + 1] = line:match("^(suite/gate.tl:%d+ [%a ]+):") or line
  end
  assert(table.concat(lines, "\n") == table.concat({
    "suite/gate.tl:5 caught", "suite/gate.tl:10 marked but caught", "suite/gate.tl:6 survived",
    "suite/gate.tl:8 accepted" }, "\n"), said)
  assert(ran.out:find("suite/gate.tl:6 survived: if n > 100 then return false, \"too big\" end", 1, true), said)
  assert(ran.out:find("suite/gate.tl:8 accepted: redundant: n > 100 refuses it first", 1, true), said)
  assert(ran.out:find("suite/gate.tl:5 caught: test: FAIL  suite.gate_test test_check", 1, true), said)
  assert(assert(Fs.read(root .. "/suite/gate.tl")) == GATE, "the run left the file changed")
end

--- Lines named after the file are the only ones mutated, and a refusal a comment accepts that a test catches fails the
--- run; a line that is no refusal is refused.
local function test_named_lines_alone_are_mutated(tmp: string)
  local root = project(tmp)
  local ran = invoke(root, tmp, { "--mutate", "suite/gate.tl:5" })
  assert(ran.result.ok, ran.out .. ran.err)
  assert(ran.out:match("^suite/gate.tl:5 caught: [^\n]*\n$") ~= nil, ran.out)
  local wrong = invoke(root, tmp, { "--mutate", "suite/gate.tl:10" })
  assert(wrong.result.code == 1, wrong.out .. wrong.err)
  assert(wrong.out:match("^suite/gate.tl:10 marked but caught: [^\n]*\n$") ~= nil, wrong.out)
  local refused = invoke(root, tmp, { "--mutate", "suite/gate.tl:4" })
  assert(refused.result.code == 2, refused.out .. refused.err)
  assert(refused.err:find("suite/gate.tl:4 is no refusal; 4 refusals there", 1, true), refused.err)
  assert(assert(Fs.read(root .. "/suite/gate.tl")) == GATE, "the run left the file changed")
end

--- One edit is tried in place of the refusals, whichever line the tests reached, and one whose text is not in the file
--- once is refused before a test runs; the file, with what it holds that is not committed, stays as it was.
local function test_one_edit_is_tried(tmp: string)
  local root = project(tmp)
  local function tried(words: {string}): Ran
    local line: mut {string} = { "--mutate", "suite/gate.tl" }
    for _, word in ipairs(words) do
      line[#line + 1] = word
    end
    local ran = invoke(root, tmp, line)
    assert(assert(Fs.read(root .. "/suite/gate.tl")) == GATE, "the run left the file changed")
    return ran
  end
  local caught = tried({ "--old", "\"negative\"", "--new", "\"low\"" })
  assert(caught.result.ok and caught.out:match("^suite/gate.tl:5 caught: [^\n]*test_check[^\n]*\n$") ~= nil,
    caught.out .. caught.err)
  local kept = tried({ "--old", "\"huge\"", "--new", "\"vast\"" })
  assert(kept.result.code == 1 and kept.out:match("^suite/gate.tl:8 survived: [^\n]*\n$") ~= nil, kept.out .. kept.err)
  local broken = tried({ "--old", "n < 0", "--new", "n <" })
  assert(broken.result.code == 1 and broken.out:find("suite/gate.tl:5 not compiled: [^\n]*:5:%d+: ") == 1, broken.out)
  local many = tried({ "--old", "return false", "--new", "return true" })
  assert(many.result.code == 2 and many.out == "" and
      many.err:find("suite/gate.tl holds the text of --old 4 times", 1, true) ~= nil, many.err)
  assert(tried({ "--old", "x" }).result.code == 2)
end

--- A file a killed run left mutated is put back before the next run starts.
local function test_a_killed_runs_mutant_is_put_back(tmp: string)
  local root = project(tmp)
  local mutant = GATE:gsub("if n < 0 then", "if (n < 0) and false then")
  assert(Fs.write(root .. "/suite/gate.tl", mutant))
  local directory = assert(build_paths.prepare(root, Test.environment()))
  local kept: {string: Json.Value} = { path = "suite/gate.tl", original = GATE, mutants = Json.array({ "x", mutant }) }
  assert(Fs.write(directory .. "/mutate-pending.json", Json.encode(kept)!))
  local ran = invoke(root, tmp, { "--mutate", "suite/gate.tl:5" })
  assert(ran.result.ok, ran.out .. ran.err)
  assert(ran.err:find("put back suite/gate.tl, which a run that was ended left mutated", 1, true), ran.err)
  assert(assert(Fs.read(root .. "/suite/gate.tl")) == GATE, "the mutant was not put back")
  local gone, _ = Fs.read(directory .. "/mutate-pending.json")
  assert(gone == nil, "the record of the killed run was kept")
end

--- A file edited since a killed run mutated it is left as it is, and the run stops, saying so, until it is put right.
local function test_a_file_changed_since_a_killed_run_is_left_alone(tmp: string)
  local root = project(tmp)
  local edited = GATE:gsub("if n < 0 then", "if (n < 0) and false then") .. "-- an edit\n"
  assert(Fs.write(root .. "/suite/gate.tl", edited))
  local directory = assert(build_paths.prepare(root, Test.environment()))
  local mutant = GATE:gsub("if n < 0 then", "if (n < 0) and false then")
  local kept: {string: Json.Value} = { path = "suite/gate.tl", original = GATE, mutants = Json.array({ mutant }) }
  assert(Fs.write(directory .. "/mutate-pending.json", Json.encode(kept)!))
  local ran = invoke(root, tmp, { "--mutate", "suite/gate.tl:5" })
  assert(ran.result.code == 5, ran.out .. ran.err)
  assert(ran.err:find("suite/gate.tl changed while it was mutated; left as it is", 1, true), ran.err)
  assert(assert(Fs.read(root .. "/suite/gate.tl")) == edited, "an edit was written over")
end

--- A module reached only by the tests of the module that imports it is judged by those, after its own let the mutant
--- through; a chosen test module that fails on the file as it is judges nothing, and is said to be left out.
local function test_a_later_stage_judges_what_the_first_lets_through(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/suite/door.tl", "local gate = require(\"suite.gate\")\n\nlocal record door\nend\n\n" ..
      "function door.open(n: integer): boolean\n  local open, _ = gate.check(n)\n  return open\nend\n\n" ..
      "return door\n"))
  assert(Fs.write(root .. "/suite/door_test.tl", "local door = require(\"suite.door\")\n\n" ..
      "local function test_open()\n  assert(not door.open(500))\nend\n"))
  assert(Fs.write(root .. "/suite/gate_bad_test.tl", "local gate = require(\"suite.gate\")\n\n" ..
      "local function test_bad()\n  assert(not gate.check(5))\nend\n"))
  -- One that does not load, and one a guide holds, are left out as one whose test fails is.
  assert(Fs.write(root .. "/suite/gate_load_test.tl", "local _ = require(\"suite.gate\")\n\n" ..
      "local function test_load()\n  assert(true)\nend\n\nerror(\"no\")\n"))
  assert(Fs.mkdirs(root .. "/doc/guides"))
  assert(Fs.write(root .. "/doc/guides/gate.md", "# gate\n\n```teal\nlocal gate = require(\"suite.gate\")\n" ..
      "local open, _ = gate.check(5)\nprint(open)\n```\n\n```output\nfalse\n```\n"))
  local ran = invoke(root, tmp, { "--mutate", "suite/gate.tl:6" })
  assert(ran.result.ok, ran.out .. ran.err)
  assert(ran.out:find("suite/gate.tl:6 caught: test: FAIL  suite.door_test test_open", 1, true), ran.out .. ran.err)
  for _, bad in ipairs({ "suite/gate_bad_test.tl", "suite/gate_load_test.tl", "doc/guides/gate.md" }) do
    assert(ran.err:find(bad .. " fails on suite/gate.tl as it is", 1, true), bad .. " was not left out: " .. ran.err)
  end
  assert(assert(Fs.read(root .. "/suite/gate.tl")) == GATE, "the run left the file changed")
  local named = invoke(root, tmp, { "--mutate", "suite/gate.tl:6", "suite/gate_bad_test.tl" })
  assert(named.result.code == 1 and named.err:find("the tests fail on suite/gate.tl as it is", 1, true) ~= nil,
    named.out .. named.err)
end

--- A stage runs once on the file as it is and once with every refusal that reached it off; after that only a test that
--- failed there runs, on half of the refusals, then on half of the half it fails for.
local function test_a_stage_runs_once_for_all_the_refusals_it_lets_through(tmp: string)
  local root = project(tmp)
  local function door_test(name: string, claim: string): string
    return "local Fs = require(\"cosmic.fs\")\nlocal door = require(\"suite.door\")\n\n" ..
      "local function test_" .. name .. "()\n" ..
      "  local told, _ = Fs.read([[" .. tmp .. "/" .. name .. "]])\n" ..
      "  assert(Fs.write([[" .. tmp .. "/" .. name .. "]], (told or \"\") .. \"x\"))\n" ..
      "  assert(" .. claim .. ")\nend\n"
  end
  local more: mut {string} = {}
  for n = 11, 14 do
    more[#more + 1] = "  if n == " .. tostring(n) .. " then return false, \"" .. tostring(n) .. "\" end\n"
  end
  local gate = GATE:gsub("  return true, \"\"\n", function(last: string): string
    return table.concat(more) .. last
  end)
  assert(Fs.write(root .. "/suite/gate.tl", gate))
  assert(Fs.write(root .. "/suite/gate_test.tl", "local gate = require(\"suite.gate\")\n\n" ..
      "local function test_fine()\n  assert(gate.check(5))\nend\n"))
  assert(Fs.write(root .. "/suite/door.tl", "local gate = require(\"suite.gate\")\n\nlocal record door\nend\n\n" ..
      "function door.open(n: integer): boolean\n  local open, _ = gate.check(n)\n  return open\nend\n\n" ..
      "return door\n"))
  assert(Fs.write(root .. "/suite/door_fine_test.tl", door_test("fine", "door.open(5)")))
  assert(Fs.write(root .. "/suite/door_low_test.tl", door_test("low", "not door.open(-1)")))
  local ran = invoke(root, tmp, { "--mutate", "suite/gate.tl" })
  local said = ran.out .. ran.err
  assert(ran.out:find("suite/gate.tl:5 caught: test: FAIL  suite.door_low_test test_low", 1, true) == 1, said)
  assert(ran.out:find("suite/gate.tl:6 survived", 1, true) ~= nil and
      ran.out:find("suite/gate.tl:10 accepted", 1, true) ~= nil, said)
  assert(assert(Fs.read(tmp .. "/fine")) == "xx", "the test no refusal turns on ran " .. assert(Fs.read(tmp .. "/fine")))
  -- Of the eight: four, two and one that hold the first, and what is beside each.
  assert(assert(Fs.read(tmp .. "/low")) == ("x"):rep(2 + 6), "the test that failed ran " .. assert(Fs.read(tmp .. "/low")))
  assert(assert(Fs.read(root .. "/suite/gate.tl")) == gate, "the run left the file changed")
end

--- An edit made to the file while a run goes is never written over: the run stops, and leaves the edit. The test makes
--- it once, on the file as it is, so that a mutant written after it would show.
local function test_an_edit_made_during_a_run_is_kept(tmp: string)
  local root = project(tmp)
  local edited = GATE .. "-- an edit\n"
  assert(Fs.write(root .. "/suite/gate_edit_test.tl", "local Fs = require(\"cosmic.fs\")\n" ..
      "local _ = require(\"suite.gate\")\n\nlocal function test_edit()\n" ..
      "  if Fs.read([[" .. root .. "/edited]]) ~= nil then return end\n" ..
      "  assert(Fs.write([[" .. root .. "/edited]], \"\"))\n" ..
      "  assert(Fs.write([[" .. root .. "/suite/gate.tl]], [==[\n" .. edited .. "]==]))\nend\n"))
  local ran = invoke(root, tmp, { "--mutate", "suite/gate.tl:6" })
  assert(ran.result.code == 5, ran.out .. ran.err)
  local _, told = ran.err:gsub("suite/gate%.tl changed while it was mutated; left as it is", "")
  assert(told == 1, ran.err)
  assert(assert(Fs.read(root .. "/suite/gate.tl")) == edited, "the edit was written over")
  assert(ran.out == "", "a verdict was told: " .. ran.out)
  -- No mutant was written, so nothing is left for the next run to put back.
  assert(Fs.write(root .. "/suite/gate.tl", GATE .. "-- another\n"))
  local next_run = invoke(root, tmp, { "--mutate", "suite/gate.tl:5" })
  assert(next_run.result.ok, next_run.out .. next_run.err)
end

--- A mutant put back as it was while its tests run (a checkout, an undo) is judged by no test: the run stops.
local function test_a_mutant_undone_during_its_run_gets_no_verdict(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/suite/gate_undo_test.tl", "local Fs = require(\"cosmic.fs\")\n" ..
      "local gate = require(\"suite.gate\")\n\nlocal function test_undo()\n  local _, _ = gate.check(5)\n" ..
      "  assert(Fs.write([[" .. root .. "/suite/gate.tl]], [==[\n" .. GATE .. "]==]))\nend\n"))
  local ran = invoke(root, tmp, { "--mutate", "suite/gate.tl:6" })
  assert(ran.result.code == 5 and ran.out == "", ran.out .. ran.err)
  assert(ran.err:find("suite/gate.tl changed while it was mutated", 1, true) ~= nil, ran.err)
  assert(assert(Fs.read(root .. "/suite/gate.tl")) == GATE)
end

--- An edit made over a mutant is kept, and the run says where the file as it was before it is.
local function test_an_edit_over_a_mutant_is_kept_with_the_original(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/suite/gate_over_test.tl", "local Fs = require(\"cosmic.fs\")\n" ..
      "local gate = require(\"suite.gate\")\n\nlocal function test_over()\n  local _, _ = gate.check(5)\n" ..
      "  local text = assert(Fs.read([[" .. root .. "/suite/gate.tl]]))\n" ..
      "  if text:find(\") and \" .. \"false\", 1, true) == nil then return end\n" ..
      "  assert(Fs.write([[" .. root .. "/suite/gate.tl]], text .. \"-- an edit\\n\"))\nend\n"))
  local ran = invoke(root, tmp, { "--mutate", "suite/gate.tl:6" })
  assert(ran.result.code == 5 and ran.out == "", ran.out .. ran.err)
  assert(assert(Fs.read(root .. "/suite/gate.tl")):find("-- an edit\n", 1, true) ~= nil, "the edit was written over")
  local record = assert(ran.err:match("; (%S+/mutate%-pending%.json) holds it as it was before the run"), ran.err)
  local fields = Json.read_object(record)!
  assert(Json.string_of(fields["original"]) == GATE, "the record does not hold the original")
end

--- Where every test chosen fails on the file as it is, no test can judge a mutant, and the run fails as where the tests
--- named by hand do.
local function test_a_run_with_no_test_left_fails(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/suite/gate_test.tl", (GATE_TEST:gsub("assert%(fine%)", "assert(not fine)"))))
  local ran = invoke(root, tmp, { "--mutate", "suite/gate.tl:6" })
  assert(ran.result.code == 1 and ran.err:find("no test is left to judge suite/gate.tl", 1, true) ~= nil,
    ran.out .. ran.err)
end
