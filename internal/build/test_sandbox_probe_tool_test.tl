--- The entry of the program that [`internal.build.test_sandbox_probe`]'s
--- `available` starts once a `cosmic test`
--- (`cosmic test --sandbox-probe <hold>`, cmd/cosmic/main.tl): a hold by a
--- restriction ([`internal.build.test_hold`]), and so a host with Landlock's
--- (`requires`).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")
local test_hold = require("internal.build.test_hold")

--- The program itself, which the entry is of.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
  requires = { "landlock" },
}

--- Starts the program with `words` and returns how it ended.
local function started(tmp: string, words: {string}): Child.Result
  local start = Test.cosmic(words, { cwd = tmp, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(start.argv, start.options))
  return result
end

--- The words `available` starts the program with are an entry of the
--- program: it reads the hold and, refused one the start does not hold,
--- says why and exits 1 -- this test's process shares its worker's pid
--- namespace, which the hold names as the runner's. Were they dispatch's
--- to read, `test` would refuse the option and every run's probe would
--- fail as a defect.
local function test_the_entry_reads_the_hold_and_holds_the_process_to_it(tmp: string)
  local own, _ = require("cosmic.sys").readlink("/proc/self/ns/pid")
  local hold = assert(test_hold.encode({ paths = { { path = tmp, letters = "rwc" } }, promises = { "fork" },
    rlimits = {}, sockets = false, runner_pids = own or "pid:[0]", runner_net = "" }))
  local result = started(tmp, { "test", "--sandbox-probe", hold })
  assert(result.code == 1, tostring(result.code) .. tostring(result.stderr))
  assert(tostring(result.stderr):find("the start does not hold what the restriction leaves to it", 1, true),
    tostring(result.stderr))
  local malformed = started(tmp, { "test", "--sandbox-probe", "promise nest" })
  assert(malformed.code == 1 and tostring(malformed.stderr):find("is not a valid hold line", 1, true) ~= nil,
    tostring(malformed.stderr))
end

--- A probe told no hold, or more than one word, is refused before it
--- holds anything.
local function test_the_entry_refuses_any_other_count_of_words(tmp: string)
  local refused: {{string}} = { { "test", "--sandbox-probe" }, { "test", "--sandbox-probe", "a", "b" } }
  for _, words in ipairs(refused) do
    local result = started(tmp, words)
    assert(result.code == 2, tostring(result.code))
    assert(result.stderr == "usage: cosmic test --sandbox-probe <restriction>\n", tostring(result.stderr))
  end
end
