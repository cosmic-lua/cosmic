--- Runs the part of `cosmic test` that requires the checked core: tests whose modules require `checked`
--- ([`internal.build.host_names`]), which the release core treats as not applicable. A manual run builds the checked
--- core (seconds if its C code is already built, minutes if nothing is built yet) and runs those tests on it.
--- `cosmic test --checked` does the same for every test it selects.

local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local logger = require("internal.build.logger")
local build_paths = require("internal.build.paths")
local reboot = require("internal.build.reboot")
local TestSelection = require("internal.build.test_selection")

local log <const> = logger.log

local record test_checked
  record Asked
    --- Absolute path to the tree's root.
    root: string
    --- The run's selectors, as [`internal.build.test_selection`]'s `selector` spells them.
    selectors: {string}
    limit_words: {string}
    forced: boolean
    consult: boolean
    bail: boolean
    show_output: boolean
    --- True if the run cannot be followed by a second run (such as a list, bench, share, deadline, or quiet run).
    alone: boolean
  end

  --- Environment variable that disables running on the checked core when set to "0". `cosmic test --mutate` sets this
  --- for its child runs because each judges a mutant by the tests it names, and building the checked core for each
  --- would take minutes.
  VARIABLE: Env.Name
end

test_checked.VARIABLE = "COSMIC_TEST_ON_CHECKED"

--- Returns the command-line arguments (after the tool name) to run `tests` (each formatted as `FILE:TEST`) with the
--- options in `asked`.
function test_checked.words(asked: test_checked.Asked, tests: {string}): {string}
  local words: mut {string} = { "test" }
  if asked.forced then words[#words + 1] = "--all" end
  if not asked.consult then words[#words + 1] = "--no-shared" end
  if asked.bail then words[#words + 1] = "--bail" end
  if asked.show_output then words[#words + 1] = "--show-output" end
  for _, more in ipairs({ asked.limit_words, tests }) do
    for _, word in ipairs(more) do
      words[#words + 1] = word
    end
  end
  return words
end

--- Returns true if the run described by `asked` should continue on the checked core. This holds when the run names
--- test files in a tree that builds its own core and auto-boot is enabled (`COSMIC_AUTO_BOOT`, which CI disables
--- because a separate CI leg runs these tests).
function test_checked.wanted(asked: test_checked.Asked, environment?: {string:string}): boolean
  local set: string? = if environment ~= nil then environment[test_checked.VARIABLE] else Env.read(test_checked.VARIABLE) end
  if set == "0" or asked.alone or not reboot.auto_boot(environment) then return false end
  return TestSelection.names_files(asked.selectors, asked.root)
end

--- Builds the checked core of the tree at `root` for `what` and runs `words` on the resulting tool. Returns the run's
--- exit code, or 3 if the build did not produce the tool.
local function built_and_run(root: string, words: {string}, what: string): integer
  local command = table.concat(reboot.sanitized_command("bin/zig"), " ")
  log:complain("test: " .. what .. " on the checked core; running " .. command ..
      " (seconds, or minutes where little of it is built)")
  local built, trouble = Child.run(reboot.sanitized_command(root .. "/bin/zig"),
    { timeout_ns = Child.FOREVER, cwd = root, stdout = 2 })
  if built == nil or not built.ok then
    log:complain("test: " .. command .. (if built == nil then ": " .. tostring(trouble) else " failed" end) ..
        "; no test ran on the checked core")
    return 3
  end
  local tool = build_paths.under(build_paths.resolve(root).sanitized).tool
  local argv: mut {string} = { tool }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local ran, why = Child.run(argv, { timeout_ns = Child.FOREVER, cwd = root })
  if ran == nil then
    log:complain("test: " .. tool .. ": " .. tostring(why))
    return 5
  end
  -- `ran.code` is nil if a signal ended the run, so its tests produced no complete result.
  local code = ran.code
  return if code ~= nil then code else 5 end
end

--- Builds the checked core of `asked.root`, runs `tests` on it, and returns that run's exit code, or 3 if the build
--- did not produce the checked tool. The caller must release the rebuild lock first because the build acquires it.
function test_checked.run(asked: test_checked.Asked, tests: {string}): integer
  return built_and_run(asked.root, test_checked.words(asked, tests), "the tests that require it run")
end

--- Runs `cosmic test --checked` in the tree at `root` with `argv` (starting with the verb name) on the checked core,
--- and returns its exit code. Returns 2 if `root` is not cosmic's own tree (which builds no core), and 3 if auto-boot
--- is disabled (`COSMIC_AUTO_BOOT=0`) or the build fails.
function test_checked.all(root: string, argv: {string}, environment?: {string:string}): integer
  local there, _ = Fs.status(root .. "/core/bridge.lua")
  if there == nil or not there.exists then
    log:complain("test: --checked: only cosmic's own tree builds a checked core, and " .. root .. " is not it")
    return 2
  end
  if not reboot.auto_boot(environment) then
    log:complain("test: --checked builds the checked core, which COSMIC_AUTO_BOOT=0 forbids: run " ..
        table.concat(reboot.sanitized_command("bin/zig"), " "))
    return 3
  end
  local words: mut {string} = {}
  for _, word in ipairs(argv) do
    if word ~= "--checked" then words[#words + 1] = word end
  end
  return built_and_run(root, words, "the tests chosen run")
end

return test_checked
