--- What a program that measures itself, as `COSMIC_MEASURE` has it, leaves when it ends.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- A program that simply returns writes what it did since its last write, whether the file was opened by then or not.
local function test_a_program_that_returns_loses_nothing(tmp: string)
  Fs.write(tmp .. "/app.tl", 'local Clock, Measure = require("cosmic.clock"), require("cosmic.measure")\nMeasure.event("one")\n' ..
      'assert(Clock.sleep(Clock.ms(1100)))\nMeasure.event("two")\nMeasure.event("three")\n')!
  local relaunch = Test.relaunch()
  local env: mut {string: string} = {}
  for name, value in pairs(Env.all()) do
    env[name] = value
  end
  for name, value in pairs(relaunch.env) do
    env[name] = value
  end
  env["COSMIC_MEASURE"] = tmp .. "/m.db"
  local argv: mut {string} = { table.unpack(relaunch.argv) }
  argv[#argv + 1] = "--standalone"
  argv[#argv + 1] = tmp .. "/app.tl"
  local ran = Child.run(argv, { env = env, fds = relaunch.fds, cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })!
  assert(ran.code == 0 and ran.stderr == "", ran.stderr)
  local db <close> = Sqlite.open(tmp .. "/m.db")!
  local names = db:rows("SELECT group_concat(name) FROM (SELECT name FROM event WHERE kind = 'event' ORDER BY id)")![1]!:text(1)
  assert(names == "one,two,three", names)
end
