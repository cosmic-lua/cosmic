--- End to end: an unsandboxed worker runs on a sealed database too, but only where its program is a portable artifact,
--- which this requires: a run that is none counts it not applicable. COSMIC_TEST_SANDBOX=0 unsandboxes the run, so every
--- host runs this.

local Fs = require("cosmic.fs")
local fixture = require("internal.build.declared_unenforced_fixture")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")
local nested = require("internal.build.nested_test_fixture")

--- What a run of `cosmic test` needs of the host, and the program it runs, a portable artifact.
Test.policy{
  profiles = { "cosmic" },
  requires = { "portable" },
  grants = { { path = "o/bin", letters = "rx" } },
}

--- An unsandboxed worker of a module that is neither `store`, `tool` nor
--- `nests` runs the core on the sealed database of its closure.
local function test_an_unsandboxed_worker_runs_on_a_sealed_database(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/database_test.tl", [[
local Proc = require("cosmic.proc")

local function test_the_core_runs_on_a_database()
  local relaunch = assert(Proc.relaunch())
  assert(relaunch.database ~= nil, tostring(relaunch.argv[2]))
end
]]))
  -- The second run writes its own: no run leaves one for the next.
  for _ = 1, 2 do
    local ran = nested.run({ "--all" }, { cwd = root, env = fixture.environment(tmp .. "/cache/verdicts.db"),
      timeout_ns = Clock.seconds(60) })
    assert(ran.result.code == 0, ran.text)
    assert(ran.text:find("test: %d+ tests? passed in ") and ran.text:find("1 ran, 0 stood", 1, true), ran.text)
    assert(ran.text:find("1 sealed database written", 1, true) ~= nil, ran.text)
  end
end
