local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")

--- internal/ci/stage.tl, run as bin/cosmic-bootstrap runs it, and the modules of internal/ci/ it stages.
Test.policy{
  profiles = { "cosmic", "system" },
  env = { "PATH" },
  grants = {
    { path = "internal/ci/", letters = "r" },
    { path = "cmd/ci/", letters = "r" },
    { path = "o/bin", letters = "rx" },
  },
  timeout = 60,
}

--- The runner's directory of `tmp`, whose name holds a space and a quote.
local function runner_of(tmp: string): string
  return tmp .. "/run's temp"
end

--- Runs stage.tl with `words` from the root of a checkout made under `tmp`, whose bootstrap prints an entry point that
--- tells what it is run with, and for a build writes a program that tells the same.
local function staged(tmp: string, words: {string}): Child.Result
  local root, runner = tmp .. "/checkout", runner_of(tmp)
  for _, dir in ipairs({ root .. "/bin", root .. "/cmd/ci", root .. "/internal/ci/fixtures", runner }) do
    assert(Fs.mkdirs(dir))
  end
  local entry = runner .. "/entry"
  assert(Fs.write(entry, [[#!/bin/sh
if [ "$1" = build ]; then
  echo "built: $*" | tee -a built
  printf '#!/bin/sh\nprintf "%%s\\n" "$PWD" "$0" "$@"\n' > cmd/ci/ci
  chmod +x cmd/ci/ci
  exit 4 # as where a file the program does not need was refused
else
  printf '%s\n' "$PWD" "$@"
fi
]], 0x1ed))
  assert(Fs.write(root .. "/bin/cosmic-bootstrap", "cat <<'E'\n" .. entry .. "\nE\n"))
  assert(Fs.write(root .. "/cmd/ci/main.tl", (assert(Fs.read("cmd/ci/main.tl")))))
  assert(Fs.write(root .. "/internal/ci/fixtures/one.tl", "return {}\n"))
  for _, name in ipairs((assert(Fs.list("internal/ci")))) do
    if name:match("%.tl$") ~= nil then
      assert(Fs.write(root .. "/internal/ci/" .. name, (assert(Fs.read("internal/ci/" .. name)))))
    end
  end
  local argv, env, fds = Proc.relaunch_command({ "--standalone", "internal/ci/stage.tl", table.unpack(words) }, {
    PATH = Env.get("PATH") or "", HOME = tmp, RUNNER_TEMP = runner, GITHUB_PATH = tmp .. "/path", GITHUB_ENV = tmp .. "/env",
  })
  if argv == nil then error(tostring(env)) end
  return (assert(Child.run(argv, { cwd = root, env = env, fds = fds, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(50) })))
end

--- What the staged `cosmic-ci` runs, given `word`: the directory, then the words.
local function told(tmp: string, word: string): string
  local ran = assert(Child.run({ runner_of(tmp) .. "/bin/cosmic-ci", word }, {
    env = { PATH = Env.get("PATH") or "" }, stdout = "capture", timeout_ns = Clock.seconds(10) }))
  return ran.stdout or ""
end

--- The driver is staged with all of cmd/ci/ and internal/ci/, and its wrapper goes on the job's PATH. The wrapper builds
--- the driver's program once, says nothing of that on standard output, and runs it. A second run does not replace the
--- wrapper a job may be using.
local function test_the_driver_is_staged_and_put_on_path(tmp: string)
  local ran = staged(tmp, {})
  assert(ran.ok, ran.stderr)
  for _, word in ipairs({ "jobs", "find-jobs" }) do
    local said = told(tmp, word)
    assert(said == runner_of(tmp) .. "/ci-stage\ncmd/ci/ci\n" .. word .. "\n", said)
  end
  local built = assert(Fs.read(runner_of(tmp) .. "/ci-stage/built"))
  assert(built == "built: build --host -o cmd/ci cmd/ci\n", built)
  assert((assert(Fs.read(runner_of(tmp) .. "/ci-stage/cmd/ci/ci.do"))) == runner_of(tmp) .. "/entry")
  local stage = runner_of(tmp) .. "/ci-stage/"
  assert(assert(Fs.status(stage .. "cmd/ci/main.tl")).exists and assert(Fs.status(stage .. "internal/ci/fixtures/one.tl")).exists)
  assert((assert(Fs.read(tmp .. "/path"))) == runner_of(tmp) .. "/bin\n")
  assert(not assert(Fs.status(tmp .. "/env")).exists, "the caches are named unasked")
  local again = staged(tmp, {})
  assert(not again.ok and (again.stderr or ""):find("/bin/cosmic-ci exists already", 1, true) ~= nil, again.stderr)
end

local function test_a_leg_s_steps_are_pointed_at_its_caches(tmp: string)
  local ran = staged(tmp, { "zig-cache" })
  assert(ran.ok, ran.stderr)
  local runner = runner_of(tmp)
  assert((assert(Fs.read(tmp .. "/env"))) == "XDG_CACHE_HOME=" .. runner .. "/cache\n" ..
      "COSMIC_ZIG_GLOBAL_CACHE=" .. runner .. "/zig-build/zig-global\nCOSMIC_ZIG_CACHE_SEED=" .. runner .. "/zig-build\n" ..
      "COSMIC_VERDICT_CACHE=" .. runner .. "/verdicts/verdicts.db\nCOSMIC_BUILD_CACHE=" .. runner .. "/build-cache/cache.db\n")
end

--- `stage.tl gate` stages internal/ci/gate.tl with every module of internal/ci/ it comes to require, and not the driver, whose
--- compile the gate would wait for; `cosmic-ci` runs that file.
local function test_the_gate_stages_only_what_its_commands_require(tmp: string)
  local ran = staged(tmp, { "gate" })
  assert(ran.ok, ran.stderr)
  local names: mut {string:boolean} = {}
  local stage = runner_of(tmp) .. "/ci-stage/internal/ci/"
  for _, name in ipairs((assert(Fs.list(stage)))) do
    names[name] = true
  end
  assert(names["gate.tl"] == true and not assert(Fs.status(runner_of(tmp) .. "/ci-stage/cmd")).exists and names["driver_commands.tl"] == nil, "the gate stages the driver")
  for name in pairs(names) do
    for each in (assert(Fs.read(stage .. name))):gmatch('require%("internal%.ci%.([%w_.]+)"%)') do
      assert(names[each .. ".tl"] == true, name .. " requires internal.ci." .. each .. ", which is not staged")
    end
  end
  assert(told(tmp, "ref-caches") == runner_of(tmp) .. "/ci-stage\ninternal/ci/gate.tl\nref-caches\n", told(tmp, "ref-caches"))
end
