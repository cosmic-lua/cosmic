--- core/startup.c's adoption of a portable launch: the core the
--- launcher executes checks what it was handed before any Lua runs. A
--- test runs its own launches, in processes of its own, past the
--- launcher; a host program has no launcher, so there is nothing here
--- for it to check. The launcher's own cache is
--- core/launcher_cache_test.tl's, and a script that names the core in
--- its `#!` line is core/startup_script_test.tl's.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local startup_fixture = require("internal.build.startup_fixture")
local Test = require("cosmic.test")
local Clock = require("cosmic.clock")

--- The program itself, which its tests start past its launcher.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local environment = startup_fixture.environment
local artifact_relaunch = startup_fixture.artifact_relaunch
local argv_at = startup_fixture.argv_at
local run_relaunched = startup_fixture.run_relaunched

--- The core refuses an artifact it cannot name absolutely, before it
--- reads anything from it, and says why.
local function test_a_relative_artifact_path_is_refused()
  local relaunch = artifact_relaunch()
  local r = run_relaunched(relaunch, { argv_at(relaunch, 1), argv_at(relaunch, 2), "relative/artifact" })
  assert(r.code == 2, "exit " .. tostring(r.code))
  assert((assert(r.stderr)):find("cosmic: portable artifact path is not absolute",
    1, true), tostring(r.stderr))
end

local SHOW_EXECUTABLE <const> = "print((assert(require('cosmic.proc').executable())), ...)"

--- `--artifact=<path>`, one argument, starts the runtime as `--artifact
--- <path>` does: the runtime's own arguments follow, and the program
--- names itself by the same path.
local function test_the_joined_artifact_argument_starts_as_the_two_argument_form()
  local relaunch = artifact_relaunch()
  local core, artifact = argv_at(relaunch, 1), argv_at(relaunch, 3)
  local joined = run_relaunched(relaunch,
    { core, "--artifact=" .. artifact, "-e", SHOW_EXECUTABLE, "a", "b c" })
  assert(joined.ok, "exit " .. tostring(joined.code) .. ": " .. tostring(joined.stderr))
  local split = run_relaunched(relaunch,
    { core, "--artifact", artifact, "-e", SHOW_EXECUTABLE, "a", "b c" })
  assert(split.ok, "exit " .. tostring(split.code) .. ": " .. tostring(split.stderr))
  local stdout = joined.stdout
  assert(stdout == artifact .. "\ta\tb c\n", tostring(stdout))
  assert(stdout == split.stdout, tostring(split.stdout))
end

--- `--artifact=` naming no path is refused as `--artifact` with no path
--- after it is, before anything runs.
local function test_the_joined_artifact_argument_without_a_path_is_refused()
  local relaunch = artifact_relaunch()
  local core = argv_at(relaunch, 1)
  for _, argv in ipairs({ { core, "--artifact=", "-e", "print(1)" }, { core, "--artifact" } }) do
    local flag = assert(argv[2], "each argv names the flag")
    local r = run_relaunched(relaunch, argv)
    assert(r.code == 2, flag .. ": exit " .. tostring(r.code))
    assert(r.stdout == "", flag .. ": " .. tostring(r.stdout))
    assert((assert(r.stderr)):find("cosmic: portable startup names no artifact", 1, true),
      flag .. ": " .. tostring(r.stderr))
  end
end

--- Without the private contract a bare core takes neither form of
--- `--artifact` as a start, yet still refuses it after it finds no host
--- trailer of its own, saying which field of the contract is missing; only
--- a host program keeps the argument for itself (cmd/cosmic/embed_tool_test.tl).
local function test_a_bare_core_refuses_an_artifact_argument_without_the_contract()
  local relaunch = artifact_relaunch()
  local core, artifact = argv_at(relaunch, 1), argv_at(relaunch, 3)
  local r = assert(Child.run({ core, "--artifact", artifact, "-e", "print(1)" }, {
    env = startup_fixture.environment(), stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) }))
  assert(r.code == 2, "exit " .. tostring(r.code))
  assert(r.stdout == "", tostring(r.stdout))
  assert((assert(r.stderr)):find("cosmic: portable launcher target field is invalid", 1, true), tostring(r.stderr))
end

--- The joined form's path must name the artifact its descriptor holds:
--- the kernel cuts a `#!` line past what it reads without a word, and the
--- program would then run under a name that is not its own.
local function test_a_joined_artifact_path_naming_another_file_is_refused(tmp: string)
  local relaunch = artifact_relaunch()
  local artifact = argv_at(relaunch, 3)
  assert(Fs.write(tmp .. "/other", "not the artifact\n"))
  for _, path in ipairs({ artifact:sub(1, #artifact - 1), tmp .. "/other" }) do
    local r = run_relaunched(relaunch,
      { argv_at(relaunch, 1), "--artifact=" .. path, "-e", "print(1)" })
    assert(r.code == 2, path .. ": exit " .. tostring(r.code))
    assert(r.stdout == "", path .. ": " .. tostring(r.stdout))
    assert((assert(r.stderr)):find(
      "cosmic: portable artifact path does not name the retained artifact", 1, true),
      path .. ": " .. tostring(r.stderr))
  end
end

--- Runs `argv` with `relaunch`'s contract but for the two descriptors, which
--- it names to nobody and hands on to no one: a start into a root of its
--- own, which is refused any file open for reading alone.
local function run_by_path(relaunch: Proc.Relaunch, argv: {string}, keep?: string): Child.Result
  local env = environment()
  for name, value in pairs(relaunch.env) do env[name] = value end
  for _, name in ipairs({ "COSMIC_PORTABLE_ARTIFACT_FD", "COSMIC_PORTABLE_CORE_FD" }) do
    if name ~= keep then env[name] = nil end
  end
  return (assert(Child.run(argv, { env = env, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(30) })))
end

--- Told of no descriptor, the core opens the artifact by the path it is
--- given and its own executable, adopts them as it does the descriptors a
--- launcher hands it, and runs as the artifact's program. A start into a
--- root of its own is such a start: no read-only descriptor may be handed to
--- it.
local function test_a_start_told_of_no_descriptor_opens_its_artifact_by_path()
  local relaunch = artifact_relaunch()
  local r = run_by_path(relaunch, { argv_at(relaunch, 1), "--artifact", argv_at(relaunch, 3), "-e",
    SHOW_EXECUTABLE, "a" })
  assert(r.ok, "exit " .. tostring(r.code) .. ": " .. tostring(r.stderr))
  assert(r.stdout == argv_at(relaunch, 3) .. "\ta\n", tostring(r.stdout))
end

--- By path, the artifact must be there to open, and it is still checked
--- against what the contract says of its core: the core's own digest.
local function test_a_start_by_path_names_an_artifact_it_can_open(tmp: string)
  local relaunch = artifact_relaunch()
  local missing = run_by_path(relaunch, { argv_at(relaunch, 1), "--artifact", tmp .. "/none", "-e",
    "print(1)" })
  assert(missing.code == 2 and missing.stdout == "", tostring(missing.code))
  assert((assert(missing.stderr)):find("cosmic: portable artifact path cannot be opened", 1, true),
    tostring(missing.stderr))
  assert(Fs.write(tmp .. "/other", "not the artifact\n"))
  local other = run_by_path(relaunch, { argv_at(relaunch, 1), "--artifact", tmp .. "/other", "-e",
    "print(1)" })
  assert(other.code == 2 and other.stdout == "", tostring(other.code))
end

--- One of the two descriptors named and not the other is no contract:
--- only neither, which says nothing was handed, is by path.
local function test_a_start_naming_one_descriptor_alone_is_refused()
  local relaunch = artifact_relaunch()
  for _, keep in ipairs({ "COSMIC_PORTABLE_ARTIFACT_FD", "COSMIC_PORTABLE_CORE_FD" }) do
    local r = run_by_path(relaunch, { argv_at(relaunch, 1), "--artifact", argv_at(relaunch, 3), "-e",
      "print(1)" }, keep)
    assert(r.code == 2 and r.stdout == "", keep .. ": exit " .. tostring(r.code))
    assert((assert(r.stderr)):find("descriptor field is invalid", 1, true), tostring(r.stderr))
  end
end
