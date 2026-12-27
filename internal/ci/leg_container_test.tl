local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local DriverFixture = require("internal.ci.driver_fixture")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local LegContainer = require("internal.ci.leg_container")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")

Test.policy{
  profiles = { "cosmic", "system" },
  grants = {
    { path = ".github/seccomp/default.json", letters = "r" },
    { path = "cmd/ci/", letters = "r" },
    { path = "internal/ci/", letters = "r" },
    { path = "o/bin", letters = "rx" },
  },
}

--- The profile is Docker's default with one rule more, first, which allows the seven calls a sandbox makes.
local function test_the_default_profile_is_narrowed_by_one_rule()
  local record Profile
    syscalls: {any}
  end
  local PROFILE <const> = Shape.record_of("Profile")
  local default = assert(Fs.read(".github/seccomp/default.json"))
  local before, after = PROFILE:decode_into(default), PROFILE:decode_into(LegContainer.narrowed(default))
  assert(before ~= nil and after ~= nil)
  local was, now = before.syscalls, after.syscalls
  assert(#now == #was + 1)
  local rule = Json.encode_any(now[1])!
  assert(rule:find('["unshare","mount","umount2","mount_setattr","open_tree","move_mount","pivot_root"]', 1, true) ~= nil and
      rule:find('"SCMP_ACT_ALLOW"', 1, true) ~= nil, rule)
  for i = 1, #was do
    assert(Json.encode_any(now[i + 1])! == Json.encode_any(was[i])!, "rule " .. tostring(i) .. " changed")
  end
  Test.raises(function() LegContainer.narrowed("{}") end, "has 0 lists of rules")
end

--- The host's PATH is what follows the directories the container has too, which a job put first.
local function test_the_driver_s_directory_is_no_part_of_the_host_s_path()
  assert(LegContainer.host_path("/w/_temp/bin:/w/_temp/leg/bin:/usr/bin:/w/_temp/late", "/w/_temp") == "/usr/bin:/w/_temp/late")
  assert(LegContainer.host_path("/usr/bin", "/w/_temp") == "/usr/bin")
  assert(LegContainer.host_path("/w/_temporary/bin:/bin", "/w/_temp") == "/w/_temporary/bin:/bin")
end

--- The words after `docker` of the `exec` a step's shell makes, one string.
local function exec(user: string, env: {string:string}): string
  return table.concat(LegContainer.exec(user, "/t/step.sh", "/w/the tree/ci", env, "/usr/bin", "/image/bin"), " ", 2)
end

--- A step's variables go by name, so no value is on a command line, but for PATH, whose end is the image's in place of the
--- host's; one whose name is not passed on stays.
local function test_a_step_s_variables_and_path_reach_the_container()
  local got = exec("runner", { PATH = "/t/bin:/usr/bin", GITHUB_TOKEN = "secret", COSMIC_WORKER = "x", CI = "true",
    HOME = "/home/host", TARGETS = "no", XDG_CACHE_HOME = "/t/cache" })
  assert(got == "exec -u runner -w /w/the tree/ci -e CI -e COSMIC_WORKER -e GITHUB_TOKEN -e PATH=/t/bin:/image/bin " ..
      "-e XDG_CACHE_HOME cosmic-leg sh -e /t/step.sh", got)
  local ok, why = pcall(exec, "runner", { PATH = "/other" })
  assert(not ok and tostring(why):find("does not end with the job's first", 1, true) ~= nil, tostring(why))
end

--- Root has a cache of its own, since cosmic refuses one another user owns, and copies the pinned release from the
--- runner's.
local function test_root_has_a_cache_of_its_own()
  local got = exec("root", { PATH = "/usr/bin", XDG_CACHE_HOME = "/t/cache" })
  assert(got == "exec -u root -w /w/the tree/ci -e COSMIC_CACHE_SEED=/t/cache/cosmic -e PATH=/image/bin " ..
      "-e XDG_CACHE_HOME=/root/.cache cosmic-leg sh -e /t/step.sh", got)
  assert(exec("root", { PATH = "/usr/bin" }) == "exec -u root -w /w/the tree/ci -e PATH=/image/bin cosmic-leg sh -e /t/step.sh")
end

--- `leg-shell` hands the driver its words, an option among them, and runs in the directory the step does.
local function test_leg_shell_runs_the_script_where_the_step_does(tmp: string)
  local stage, bin, at = tmp .. "/ci-stage", tmp .. "/leg/bin", tmp .. "/a step"
  local program = DriverFixture.placed(stage)
  assert(Fs.symlink(Fs.basename(program), Fs.dirname(program) .. "/ci"))
  for _, directory in ipairs({ bin, at }) do
    assert(Fs.mkdirs(directory))
  end
  assert(Fs.write(bin .. "/leg-shell", LegContainer.LEG_SHELL, 0x1ed))
  assert(Fs.write(bin .. "/docker", "#!/bin/sh\necho \"$*\"\n", 0x1ed))
  assert(Fs.write(tmp .. "/leg/host-path", "/usr/bin:/bin"))
  assert(Fs.write(tmp .. "/leg/container-path", "/image/bin"))
  for user, words in pairs({ runner = { "/t/step.sh" }, root = { "--root", "/t/step.sh" } }) do
    local ran = assert(Child.run({ bin .. "/leg-shell", table.unpack(words) }, { cwd = at, stdout = "capture", stderr = "capture",
      env = { PATH = bin .. ":/usr/bin:/bin", RUNNER_TEMP = tmp, PWD = at }, timeout_ns = Clock.seconds(20) }))
    assert(ran.ok and ran.stdout == "exec -u " .. user .. " -w " .. at .. " -e PATH=" .. bin .. ":/image/bin -e RUNNER_TEMP " ..
        "cosmic-leg sh -e /t/step.sh\n", (ran.stdout or "") .. (ran.stderr or ""))
  end
end
