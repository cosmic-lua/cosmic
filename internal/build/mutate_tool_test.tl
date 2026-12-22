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
--- accepted, and the one a comment accepts though the test reaches it caught all the same. The run fails, and the
--- file is as it was.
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
    "suite/gate.tl:5 caught", "suite/gate.tl:6 survived", "suite/gate.tl:8 accepted",
    "suite/gate.tl:10 marked but caught" }, "\n"), said)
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
