--- The part of a `cosmic test` run that only the checked core can do: the tests it names whose modules require
--- `checked` ([`internal.build.host_names`]), which the release core finds not applicable. A run by hand builds the
--- checked core, which takes seconds where its C stands and minutes where nothing is built yet, and runs them on it.

local Child = require("cosmic.child")
local Env = require("cosmic.env")
local logger = require("internal.build.logger")
local build_paths = require("internal.build.paths")
local reboot = require("internal.build.reboot")
local TestSelection = require("internal.build.test_selection")

local log <const> = logger.log

local record test_checked
  record Asked
    --- The tree's root, absolute.
    root: string
    --- The run's selectors, as [`internal.build.test_selection`]'s `selector` spells them.
    selectors: {string}
    limit_words: {string}
    forced: boolean
    consult: boolean
    bail: boolean
    show_output: boolean
    --- Whether the run is one a second run cannot carry on: a list, a bench, a share, one with a
    --- deadline, a quiet one and the like.
    alone: boolean
  end

  --- The variable that keeps a run off the checked core where it is "0", as `cosmic test --mutate` sets it for the runs
  --- it starts: each judges a mutant by the tests it names, and a checked build of each would take minutes.
  VARIABLE: Env.Name
end

test_checked.VARIABLE = "COSMIC_TEST_ON_CHECKED"

--- The command line, after the tool, that runs `tests`, each `FILE:TEST`, as `asked` asks for them.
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

--- Whether a run as `asked` goes on to the checked core: one that names files of tests, of a tree that builds its own
--- core, where a tool may boot by itself (`COSMIC_AUTO_BOOT`, which CI's runs turn off: a leg of theirs runs these).
function test_checked.wanted(asked: test_checked.Asked, environment?: {string:string}): boolean
  local set: string? = if environment ~= nil then environment[test_checked.VARIABLE] else Env.read(test_checked.VARIABLE) end
  if set == "0" or asked.alone or not reboot.auto_boot(environment) then return false end
  return TestSelection.names_files(asked.selectors, asked.root)
end

--- Builds the checked core of `asked.root` and runs `tests` on it, and returns that run's exit code, or 3 where no build
--- made the checked tool. The caller has let go of the rebuild lock, which the build takes.
function test_checked.run(asked: test_checked.Asked, tests: {string}): integer
  local command = table.concat(reboot.sanitized_command("bin/zig"), " ")
  log:complain("test: the tests that require the checked core run on it; running " .. command ..
      " (seconds, or minutes where little of it is built)")
  local built, trouble = Child.run(reboot.sanitized_command(asked.root .. "/bin/zig"),
    { timeout_ns = Child.FOREVER, cwd = asked.root, stdout = 2 })
  if built == nil or not built.ok then
    log:complain("test: " .. command .. (if built == nil then ": " .. tostring(trouble) else " failed" end) ..
        "; the tests that require the checked core did not run")
    return 3
  end
  local tool = build_paths.under(build_paths.resolve(asked.root).sanitized).tool
  local argv: mut {string} = { tool }
  for _, word in ipairs(test_checked.words(asked, tests)) do
    argv[#argv + 1] = word
  end
  local ran, why = Child.run(argv, { timeout_ns = Child.FOREVER, cwd = asked.root })
  if ran == nil then
    log:complain("test: " .. tool .. ": " .. tostring(why))
    return 5
  end
  -- None for a run that a signal ended, whose tests said nothing whole.
  local code = ran.code
  return if code ~= nil then code else 5 end
end

return test_checked
