local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

--- cosmic-driver.sh, and the modules it stages for the gate.
Test.policy{
  profiles = { "system" },
  env = { "PATH" },
  grants = {
    { path = ".github/scripts/cosmic-driver.sh", letters = "r" },
    { path = "ci/", letters = "r" },
  },
}

--- `cosmic-driver.sh gate` stages ci/gate.tl with every module of ci/ it comes to require, and not the driver, whose
--- compile the gate would wait for; `cosmic-ci` runs that file.
local function test_the_gate_stages_only_what_its_commands_require(tmp: string)
  local root, runner = tmp .. "/checkout", tmp .. "/runner"
  for _, dir in ipairs({ root .. "/bin", root .. "/ci", runner }) do
    assert(Fs.mkdirs(dir))
  end
  -- A bootstrap that prints an entry point which tells what it is run with.
  local entry = tmp .. "/entry"
  assert(Fs.write(entry, "#!/bin/sh\nprintf '%s\\n' \"$PWD\" \"$@\"\n", 0x1ed))
  assert(Fs.write(root .. "/bin/cosmic-bootstrap", "printf '%s\\n' '" .. entry .. "'\n"))
  for _, name in ipairs((assert(Fs.list("ci")))) do
    if name:match("%.tl$") ~= nil then
      assert(Fs.write(root .. "/ci/" .. name, (assert(Fs.read("ci/" .. name)))))
    end
  end
  local script = assert(Fs.absolute(".github/scripts/cosmic-driver.sh"))
  local ran = assert(Child.run({ "/bin/sh", script, "gate" }, {
    cwd = root .. "/ci",
    env = { PATH = Env.get("PATH") or "", RUNNER_TEMP = runner, GITHUB_PATH = tmp .. "/path" }, timeout_ns = Child.FOREVER,
  }))
  assert(ran.code == 0, "the script failed; what it said is above")
  local staged: mut {string:boolean} = {}
  local stage = runner .. "/ci-stage/ci/"
  for _, name in ipairs((assert(Fs.list(stage)))) do
    staged[name] = true
  end
  assert(staged["gate.tl"] == true and staged["driver.tl"] == nil and staged["driver_commands.tl"] == nil, "the gate stages the driver")
  for name in pairs(staged) do
    for each in (assert(Fs.read(stage .. name))):gmatch('require%("ci%.([%w_.]+)"%)') do
      assert(staged[each .. ".tl"] == true, name .. " requires ci." .. each .. ", which is not staged")
    end
  end
  local told = assert(Child.run({ runner .. "/bin/cosmic-ci", "ref-caches" }, {
    env = { PATH = Env.get("PATH") or "" }, stdout = "capture", timeout_ns = Child.FOREVER,
  }))
  assert(told.stdout!:find("/ci-stage\nci/gate.tl\nref-caches\n", 1, true) ~= nil, told.stdout)
end
