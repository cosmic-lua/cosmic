--- A sandboxed worker relays its profile on a descriptor the runner reads (COSMIC_PROFILE_FD), and so does each
--- cosmic it starts: the start hands the relay on at its number ([`internal.build.test_worker`], core/profile.c).

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local fixture = require("internal.build.test_isolation_fixture")

Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "COSMIC_SANDBOX", "COSMIC_TEST_SANDBOX" },
  requires = { "sandbox" },
  timeout = 120,
}

--- The command lines of the profiles in `dir`, a line each.
local function commands(dir: string): string
  local lines: mut {string} = {}
  for _, name in ipairs(assert(Fs.list(dir))) do
    local text = assert(Fs.read(dir .. "/" .. name))
    lines[#lines + 1] = text:match("\ncommand ([^\n]*)") or ("(none in " .. name .. ")")
  end
  return table.concat(lines, "\n")
end

--- A cosmic a sandboxed test starts relays its profile on its worker's relay, unless it is given a profile directory.
local function test_a_cosmic_a_sandboxed_test_starts_relays_its_profile(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/starts_test.tl", [[
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")

Test.policy { profiles = { "cosmic", "proc" }, grants = { { calls = "nest" } } }

-- Runs `cosmic sql "select 'WORD'"`, whose profile's command line would name `word`, under `policy` where one is given.
local function selects(word: string, policy?: Sandbox.Policy)
  local started = Test.cosmic({ "sql", "select '" .. word .. "'", "-", "--as", "csv" },
    { policy = policy, input = "a\n1\n", stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(60) })
  local result, trouble = Child.run(started.argv, started.options)
  assert(result ~= nil, trouble)
  assert(result.code == 0, result.stdout)
end

-- A cosmic started under a policy is not handed the relay; the same one under none is.
local function test_a_held_cosmic_relays_no_profile()
  selects("free-start")
  selects("held-start", {})
end

-- A profile directory the start names wins over the relay.
local function test_a_cosmic_given_a_directory_profiles_into_it(tmp: string)
  local env: mut {string:string} = {}
  for name, value in pairs(Env.all()) do
    env[name] = value
  end
  env["COSMIC_PROFILE"] = tmp .. "/own"
  local started = Test.cosmic({ "--version", "--own-directory" },
    { env = env, stdout = "capture", stderr = "stdout", timeout_ns = 60000000000 })
  local result, trouble = Child.run(started.argv, started.options)
  assert(result ~= nil, trouble)
  local names = assert(Fs.list(tmp .. "/own"))
  assert(#names >= 1, result.stdout)
end

local function test_starts_a_cosmic()
  local started = Test.cosmic({ "--version" }, { stdout = "capture", stderr = "stdout", timeout_ns = 60000000000 })
  local result, trouble = Child.run(started.argv, started.options)
  assert(result ~= nil, trouble)
  assert(result.code == 0, result.stdout)
end
]]))
  local output = tmp .. "/run.out"
  local env = fixture.environment()
  env["TMPDIR"] = tmp .. "/temp"
  env["COSMIC_TEST_SANDBOX"] = "1"
  env["COSMIC_PROFILE_HZ"] = "2000"
  assert(Fs.mkdirs(tmp .. "/temp"))
  local result = fixture.invoke(root, output, { "--profile", tmp .. "/prof", "--timeout", "60" }, env)
  local text = assert(Fs.read(output))
  if text:find("; sandboxed", 1, true) == nil then
    Test.skip("its run's workers ran unsandboxed, where none relays: this host nests no sandbox in this test's", "nest")
  end
  assert(result.ok, text)
  local said = commands(tmp .. "/prof")
  -- The worker's own profile is `cosmic test --worker ...`'s; the one it started is `cosmic --version`'s.
  assert(said:find(" --version\n", 1, true) ~= nil or said:sub(-10) == " --version", said)
  -- The one given a directory of its own wrote there, not to the relay.
  assert(said:find("--own-directory", 1, true) == nil, said)
  -- Of the two that ran the same query, the one under a policy was handed no relay to write to.
  assert(said:find("free-start", 1, true) ~= nil, said)
  assert(said:find("held-start", 1, true) == nil, said)
  assert(text:find("3 tests passed", 1, true) ~= nil, text)
end
