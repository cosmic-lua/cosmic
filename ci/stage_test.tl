local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")

--- ci/stage.tl, run as bin/cosmic-bootstrap runs it, and the modules of ci/ it stages.
Test.policy{
  profiles = { "cosmic", "system" },
  env = { "PATH" },
  grants = {
    { path = "ci/", letters = "r" },
    { path = "o/bin", letters = "rx" },
  },
  timeout = 60,
}

--- The runner's directory of `tmp`, whose name holds a space and a quote.
local function runner_of(tmp: string): string
  return tmp .. "/run's temp"
end

--- Runs stage.tl with `words` from the ci/ of a checkout made under `tmp`, whose bootstrap prints an entry point that
--- tells what it is run with.
local function staged(tmp: string, words: {string}): Child.Result
  local root, runner = tmp .. "/checkout", runner_of(tmp)
  for _, dir in ipairs({ root .. "/bin", root .. "/ci/o", root .. "/ci/fixtures", runner }) do
    assert(Fs.mkdirs(dir))
  end
  local entry = runner .. "/entry"
  assert(Fs.write(entry, "#!/bin/sh\nprintf '%s\\n' \"$PWD\" \"$@\"\n", 0x1ed))
  assert(Fs.write(root .. "/bin/cosmic-bootstrap", "cat <<'E'\n" .. entry .. "\nE\n"))
  assert(Fs.write(root .. "/ci/o/product", "a build's"))
  assert(Fs.write(root .. "/ci/fixtures/one.tl", "return {}\n"))
  for _, name in ipairs((assert(Fs.list("ci")))) do
    if name:match("%.tl$") ~= nil then
      assert(Fs.write(root .. "/ci/" .. name, (assert(Fs.read("ci/" .. name)))))
    end
  end
  local argv, env, fds = Proc.relaunch_command({ "--standalone", "stage.tl", table.unpack(words) }, {
    PATH = Env.get("PATH") or "", HOME = tmp, RUNNER_TEMP = runner, GITHUB_PATH = tmp .. "/path", GITHUB_ENV = tmp .. "/env",
  })
  if argv == nil then error(tostring(env)) end
  return (assert(Child.run(argv, { cwd = root .. "/ci", env = env, fds = fds, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(50) })))
end

--- What the staged `cosmic-ci` runs, given `word`: the directory, then the words.
local function told(tmp: string, word: string): string
  local ran = assert(Child.run({ runner_of(tmp) .. "/bin/cosmic-ci", word }, {
    env = { PATH = Env.get("PATH") or "" }, stdout = "capture", timeout_ns = Clock.seconds(10) }))
  return ran.stdout or ""
end

--- The driver is staged with all of ci/ but its build products, and both wrappers go on the job's PATH; a second run
--- does not replace the wrappers a job may be using.
local function test_the_driver_is_staged_and_put_on_path(tmp: string)
  local ran = staged(tmp, {})
  assert(ran.ok, ran.stderr)
  assert(told(tmp, "jobs") == runner_of(tmp) .. "/ci-stage\nci/driver.tl\njobs\n", told(tmp, "jobs"))
  local stage = runner_of(tmp) .. "/ci-stage/ci/"
  assert(assert(Fs.status(stage .. "driver.tl")).exists and assert(Fs.status(stage .. "fixtures/one.tl")).exists)
  assert(not assert(Fs.status(stage .. "o")).exists, "a build's products are staged")
  assert((assert(Fs.read(tmp .. "/path"))) == runner_of(tmp) .. "/bin\n")
  assert(not assert(Fs.status(tmp .. "/env")).exists, "the caches are named unasked")
  local again = staged(tmp, {})
  assert(not again.ok and (again.stderr or ""):find("/bin/cosmic-driver exists already", 1, true) ~= nil, again.stderr)
end

local function test_a_leg_s_steps_are_pointed_at_its_caches(tmp: string)
  local ran = staged(tmp, { "zig-cache" })
  assert(ran.ok, ran.stderr)
  local runner = runner_of(tmp)
  assert((assert(Fs.read(tmp .. "/env"))) == "XDG_CACHE_HOME=" .. runner .. "/cache\n" ..
      "COSMIC_ZIG_GLOBAL_CACHE=" .. runner .. "/zig-build/zig-global\nCOSMIC_ZIG_CACHE_SEED=" .. runner .. "/zig-build\n" ..
      "COSMIC_VERDICT_CACHE=" .. runner .. "/verdicts/verdicts.db\nCOSMIC_BUILD_CACHE=" .. runner .. "/build-cache/cache.db\n")
end

--- `stage.tl gate` stages ci/gate.tl with every module of ci/ it comes to require, and not the driver, whose
--- compile the gate would wait for; `cosmic-ci` runs that file.
local function test_the_gate_stages_only_what_its_commands_require(tmp: string)
  local ran = staged(tmp, { "gate" })
  assert(ran.ok, ran.stderr)
  local names: mut {string:boolean} = {}
  local stage = runner_of(tmp) .. "/ci-stage/ci/"
  for _, name in ipairs((assert(Fs.list(stage)))) do
    names[name] = true
  end
  assert(names["gate.tl"] == true and names["driver.tl"] == nil and names["driver_commands.tl"] == nil, "the gate stages the driver")
  for name in pairs(names) do
    for each in (assert(Fs.read(stage .. name))):gmatch('require%("ci%.([%w_.]+)"%)') do
      assert(names[each .. ".tl"] == true, name .. " requires ci." .. each .. ", which is not staged")
    end
  end
  assert(told(tmp, "ref-caches") == runner_of(tmp) .. "/ci-stage\nci/gate.tl\nref-caches\n", told(tmp, "ref-caches"))
end
