--- The `test` verb: its command line and the environment's say, read once into [`internal.build.test`]'s `Options`, and the
--- run of them. The harness it runs is [`internal.build.test`], which the store, coverage and the doctests share.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local testing = require("internal.cosmic.testing")
local logger = require("internal.build.logger")
local mutate = require("internal.build.mutate")
local log = logger.log
local plural = require("internal.build.plural")
local test = require("internal.build.test")
local TestSelection = require("internal.build.test_selection")
local test_against = require("internal.build.test_against")
local test_checked = require("internal.build.test_checked")
local test_key = require("internal.build.test_key")
local test_report = require("internal.build.test_report")
local test_sandbox = require("internal.build.test_sandbox")
local type State = require("internal.build.test_state")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
  --- Runs the `cosmic test` line read and returns its exit status.
  run: function(read: verb_spec.Read): integer
end

--- The variable a test deadline's default is read from, in seconds.
local timeout_variable <const>: Env.Name = "COSMIC_TEST_TIMEOUT"
--- The variable that says how many times slower than the reference host
--- this one runs a test ([`State.Limits.slowdown`]).
local slowdown_variable <const>: Env.Name = "COSMIC_TEST_SLOWDOWN"
--- The most a host may say it is slower: more is a mistake, not a host.
local most_slowdown <const> = 20
--- The variable the run's deadline (`--deadline`) is read from, in
--- seconds from the run's start.
local deadline_variable <const>: Env.Name = "COSMIC_TEST_DEADLINE"
--- A test's deadline when neither the command line nor the
--- environment names one, in seconds: the slowest test in this tree
--- takes about a second, so this leaves a loaded CI host ample room
--- while still ending a hung test well inside any whole-run budget. It is
--- the limit CI's suites run under too, so a test that outgrows it fails
--- here before it fails there.
local default_timeout_s = 10
--- The default for a checked run -- `--check-types`, or a run on the checked core -- whose checks make a test
--- slower (the checked core about 3 times over the suite and 5.5 times for a compile-heavy module). It is the limit
--- CI's checked legs run under (ci/orchestration.tl's `checked_suite_test_timeout_s` and
--- `checked_narrowing_test_timeout_s`), so a checked run on a four-core host does not end tests at 10 s that CI's
--- checked legs pass. A `cosmic test` a test starts on the checked core has it too; one a `--check-types` run's
--- test starts on a release core does not ([`Test.environment`] passes neither variable on).
local checked_timeout_s = 120
--- The variable a fuzz property's seconds of drawing are read from
--- (cosmic/fuzz.tl).
local fuzz_seconds_variable <const>: Env.Name = "FUZZ_SECONDS"
--- The variable a fuzz property's count of inputs is read from (cosmic/fuzz.tl).
local fuzz_iters_variable <const>: Env.Name = "FUZZ_ITERS"
--- How many inputs `--fuzz-deep` asks each property for, unless FUZZ_ITERS says, as the weekly fuzz job does.
local fuzz_deep_iters <const> = "10000"
--- How many seconds `--fuzz-deep` lets each property draw inputs for, unless FUZZ_SECONDS says: a property whose
--- inputs cost a tenth of a second or more stops there (cosmic/fuzz.tl).
local fuzz_deep_seconds <const> = "120"
--- How many times FUZZ_SECONDS a test's deadline is where FUZZ_SECONDS is
--- set and no deadline is named: room to draw, shrink what failed (up to
--- 2000 more checks) and report it, as fuzz.yml's 1200 s does for 120.
local fuzz_deadline_factor <const> = 10

--- How many workers run at once where `--jobs` does not say: one more than the processors. The runner is one
--- thread: while it starts a worker or records a finished test, no other worker is started or collected. With
--- one worker for each processor, about one processor in four stands idle, and the extra worker runs on it.
local function default_jobs(): integer
  return Proc.cpu_count() + 1
end

--- The run's bounds: `--timeout SECONDS` and `--jobs N` from the
--- command line's options; the deadline's default from
--- `COSMIC_TEST_TIMEOUT`, else [`checked_timeout_s`] for a `checked` run and [`default_timeout_s`] for another.
--- Nil and why for a value that is not a positive whole number.
local function limits_of(parsed: Flags.Parsed, checked: boolean): State.Limits?, string
  local values = parsed.values
  local limits: State.Limits = {
    timeout_ns = Clock.seconds(if checked then checked_timeout_s else default_timeout_s end),
    slowdown = 1,
    jobs = default_jobs(),
  }
  local function positive(value: string, what: string): integer?, string
    local number = math.tointeger(tonumber(value))
    if number == nil or number < 1 then
      return nil, what .. " must be a positive whole number, not " .. (if value == "" then "\"\"" else value end)
    end
    return number, ""
  end
  -- A deadline is kept in nanoseconds and added to the clock's reading,
  -- so seconds past half what an integer holds would wrap.
  local most_seconds = (math.maxinteger // 2) // Clock.seconds(1)
  local function seconds_of(value: string, what: string): integer?, string
    local seconds, trouble = positive(value, what)
    if seconds == nil then return nil, trouble end
    if seconds > most_seconds then
      return nil, what .. " must be at most " .. plural.count(most_seconds, "second") .. ", not " .. value
    end
    return seconds, ""
  end
  local from_env = Env.read(timeout_variable)
  if from_env ~= nil and from_env ~= "" then
    local seconds, trouble = seconds_of(from_env, timeout_variable)
    if seconds == nil then return nil, trouble end
    limits.timeout_ns = Clock.seconds(seconds)
  end
  local slowdown = Env.read(slowdown_variable)
  if slowdown ~= nil and slowdown ~= "" then
    local times, trouble = positive(slowdown, slowdown_variable)
    if times == nil then return nil, trouble end
    if times > most_slowdown then
      return nil, slowdown_variable .. " must be at most " .. tostring(most_slowdown) .. ", not " .. slowdown
    end
    limits.slowdown = times
  end
  local timeout_flag = values["--timeout"]
  if timeout_flag ~= nil then
    local seconds, trouble = seconds_of(timeout_flag, "--timeout")
    if seconds == nil then return nil, trouble end
    limits.timeout_ns = Clock.seconds(seconds)
  end
  local deadline_given = values["--deadline"]
  local deadline_flag = deadline_given or Env.read(deadline_variable)
  if deadline_flag ~= nil and (deadline_flag ~= "" or deadline_given ~= nil) then
    local seconds, trouble = seconds_of(deadline_flag, if deadline_given ~= nil then "--deadline" else deadline_variable end)
    if seconds == nil then return nil, trouble end
    limits.deadline_s = seconds
  end
  -- Flags.parse held --jobs to the spec's bounds.
  local jobs = parsed.integers["--jobs"]
  if jobs ~= nil then limits.jobs = jobs end
  -- A fuzz property may draw for FUZZ_SECONDS, then shrink what failed
  -- and report it (cosmic/fuzz.tl): a deadline under that ends the
  -- test before it says what it found.
  local read_seconds = math.tointeger(tonumber(test_key.worker_view()[fuzz_seconds_variable] or ""))
  if read_seconds ~= nil and read_seconds > 0 then
    local fuzz_seconds = math.min(read_seconds, most_seconds // fuzz_deadline_factor)
    local wanted = math.max(fuzz_seconds * fuzz_deadline_factor, default_timeout_s)
    local given = if timeout_flag ~= nil then "--timeout " .. timeout_flag
      elseif from_env ~= nil and from_env ~= "" then timeout_variable .. "=" .. from_env
      else nil end
    if given == nil then
      limits.timeout_ns = math.max(limits.timeout_ns, Clock.seconds(wanted))
    elseif limits.timeout_ns <= Clock.seconds(fuzz_seconds) then
      return nil, ("%s is no longer than %s=%d: a fuzz property may draw inputs for that long, and its test " ..
        "would time out before it shrinks and reports what failed; give --timeout %d (ten times %s, as " ..
        "fuzz.yml gives 1200 for 120), or name no deadline and it is that"):format(given,
          fuzz_seconds_variable, read_seconds, wanted, fuzz_seconds_variable)
    end
  end
  return limits, ""
end

--- How long one run of the tests of a mutant may take, in seconds: a hung run is told as timed out, not waited out.
local mutant_seconds <const> = 1800

--- The `--jobs` and `--timeout` the command line gave, as words for another run of tests.
local function limit_words(parsed: Flags.Parsed): {string}
  local words: mut {string} = {}
  for _, flag in ipairs({ "--jobs", "--timeout" }) do
    local value = parsed.values[flag]
    if parsed.all[flag] ~= nil and value ~= nil then
      words[#words + 1] = flag
      words[#words + 1] = value
    end
  end
  return words
end

--- `cosmic test --mutate <file>[:<line>,...]` ([`internal.build.mutate`]): the file relative to the tree's root, the
--- lines it names, and the selectors and the options it passes on to each run of the tests.
local function mutation_run(argv: {string}, root: string, asked: string, parsed: Flags.Parsed): integer
  local file, listed = asked:match("^(.-):([%d,]+)$")
  if file == nil then file = asked end
  local lines: {integer}? = nil
  if listed ~= nil then
    local read: mut {integer} = {}
    for digits in listed:gmatch("%d+") do
      read[#read + 1] = math.tointeger(tonumber(digits)) or 0
    end
    if #read == 0 then
      log:complain("test: --mutate: " .. asked .. " names no line; name them as `file:12,40`")
      return 2
    end
    lines = read
  end
  local absolute, absolute_trouble = Fs.absolute(file)
  if absolute == nil then
    log:complain("test: --mutate: " .. tostring(absolute_trouble))
    return 5
  end
  if absolute:sub(1, #root + 1) ~= root .. "/" then
    log:complain("test: --mutate: " .. file .. " is not in the tree at " .. root)
    return 2
  end
  local relative = absolute:sub(#root + 2)
  local status, _ = Fs.status(absolute)
  if status == nil or not status.exists or relative:sub(-3) ~= ".tl" then
    log:complain("test: --mutate: " .. file .. " is no Teal file of the tree; name one, as `--mutate cosmic/acme.tl`")
    return 2
  end
  local old, new = parsed.values["--old"], parsed.values["--new"]
  local edit: mutate.Edit? = nil
  if old ~= nil or new ~= nil then
    if old == nil or new == nil or lines ~= nil then
      log:complain("test: --mutate: an edit takes both --old and --new, and a file with no line")
      return 2
    end
    if old == new then
      log:complain("test: --mutate: --old and --new are the same text, which changes nothing")
      return 2
    end
    edit = { old = old, new = new }
  end
  local selectors: mut {string} = {}
  for _, word in ipairs(parsed.words) do
    selectors[#selectors + 1] = TestSelection.selector(word, root)
  end
  return mutate.run({ argv = argv, root = root, file = relative, lines = lines, edit = edit, selectors = selectors,
    passed = limit_words(parsed), seconds = mutant_seconds })
end

--- What [`options_of`] read: the options to run, or the exit code to stop with and none.
local record Read
  options?: test.Options
  code: integer
end

--- The command line read: where the run is, what it is told to do and
--- which tests it is told to choose, or the exit code to stop with where the run goes no further: a command
--- line it refuses, or a `--bench --against` run, which this answers itself.
local function options_of(read: verb_spec.Read): Read
  local parsed, argv = read.line, read.argv
  local root, root_trouble = Fs.absolute(".")
  if root == nil then
    log:complain("test: " .. tostring(root_trouble))
    return { code = 5 }
  end
  for _, word in ipairs(parsed.words) do
    if word == "" then
      log:complain("test: an empty word names no test; name a file, a directory, a module or a test (test_x)")
      return { code = 2 }
    end
  end
  local mutated = parsed.values["--mutate"]
  if mutated == "" then
    log:complain("test: --mutate: an empty file name")
    return { code = 2 }
  end
  -- A quiet run's one line is of a run of tests that says no more: these ask it to print something.
  if parsed.set["--quiet"] == true then
    for _, flag in ipairs({ "--bench", "--census", "--check-types", "--list", "--mutate", "--show-output" }) do
      if parsed.set[flag] == true or parsed.values[flag] ~= nil or
          (flag == "--check-types" and Env.read("COSMIC_TEST_CHECK_TYPES") == "1") then
        local asked = if parsed.set[flag] == true or parsed.values[flag] ~= nil then flag else "COSMIC_TEST_CHECK_TYPES=1" end
        log:complain("test: " .. asked .. " asks for output that --quiet leaves out: ask for one")
        return { code = 2 }
      end
    end
  end
  if mutated == nil and (parsed.values["--old"] ~= nil or parsed.values["--new"] ~= nil) then
    log:complain("test: --old and --new are the edit of a --mutate run: name its file with --mutate")
    return { code = 2 }
  end
  if mutated ~= nil and parsed.set["--checked"] == true then
    log:complain("test: --mutate rebuilds the tool for each edit, which the checked tool does not: leave out --checked")
    return { code = 2 }
  end
  if mutated ~= nil then return { code = mutation_run(argv, root, mutated, parsed) } end
  local fuzz_deep = false
  local floors: test_report.Floors? = nil
  local shard: TestSelection.Shard? = nil
  local profile: string? = nil
  local bench: test.BenchAsk? = nil
  -- A deep fuzz run asks each property for many inputs, for a while each, unless the environment says how many
  -- and how long; its workers are given them as if they were set by hand, before the limits read FUZZ_SECONDS.
  if parsed.set["--fuzz-deep"] == true then
    if parsed.set["--bench"] == true then
      log:complain("test: --fuzz-deep and --bench are runs of their own: ask for one")
      return { code = 2 }
    end
    test_key.set_worker_variables({
      FUZZ_ITERS = Env.read(fuzz_iters_variable) or fuzz_deep_iters,
      FUZZ_SECONDS = Env.read(fuzz_seconds_variable) or fuzz_deep_seconds,
    })
    fuzz_deep = true
  end
  local checks = parsed.set["--check-types"] == true or Env.read("COSMIC_TEST_CHECK_TYPES") == "1"
  local limits, limits_trouble = limits_of(parsed, checks or testing.configuration == "sanitized")
  if limits == nil then
    log:complain("test: " .. limits_trouble)
    return { code = 2 }
  end
  local floor_values: mut {string: number} = {}
  for _, flag in ipairs({ "--min", "--min-file" }) do
    local given = parsed.values[flag]
    if given ~= nil then
      local percent, percent_trouble = test_report.percent(given, flag)
      if percent == nil then
        log:complain("test: " .. percent_trouble)
        return { code = 2 }
      end
      floor_values[flag] = percent
    end
  end
  if next(floor_values) ~= nil then
    -- The floors are over every line of the tree, as the check of C functions
    -- is, which only a run of every test settles.
    if #parsed.words > 0 or parsed.values["--shard"] ~= nil then
      log:complain("test: --min and --min-file need a whole run: a floor is over every line of the " ..
          "tree, and a run of chosen tests (selectors, --shard) reaches only some of them")
      return { code = 2 }
    end
    floors = { min = floor_values["--min"], min_file = floor_values["--min-file"] }
  end
  local shard_flag = parsed.values["--shard"]
  if shard_flag ~= nil then
    local chosen, shard_trouble = TestSelection.shard(shard_flag)
    if chosen == nil then
      log:complain("test: " .. shard_trouble)
      return { code = 2 }
    end
    shard = chosen
  end
  local sandbox_mode, sandbox_trouble = test_sandbox.mode()
  if sandbox_mode == nil then
    log:complain("test: " .. sandbox_trouble)
    return { code = 2 }
  end
  local selectors: mut {string} = {}
  for _, word in ipairs(parsed.words) do
    selectors[#selectors + 1] = TestSelection.selector(word, root)
  end
  local absent = TestSelection.absent(selectors, root)
  if #absent > 0 then
    log:complain(TestSelection.unmatched(absent, root))
    return { code = 5 }
  end
  local list = parsed.set["--list"] == true
  if list then
    for _, flag in ipairs({ "--against", "--json", "--min", "--min-file", "--profile" }) do
      if parsed.values[flag] ~= nil or parsed.set[flag] == true then
        log:complain("test: " .. flag .. " is about a run, and --list runs no test: ask for one")
        return { code = 2 }
      end
    end
  end
  if parsed.set["--bench"] ~= true and not fuzz_deep then
    for _, flag in ipairs({ "--rounds", "--target-ms", "--json", "--against" }) do
      -- `all` holds what the line gave; `values` holds --target-ms's default too.
      if parsed.all[flag] ~= nil or parsed.set[flag] == true then
        log:complain("test: " .. flag .. " is an option of a bench run, which --bench asks for")
        return { code = 2 }
      end
    end
  end
  -- The checked tool runs the line itself; one that is it already has nothing to build.
  if parsed.set["--checked"] == true and testing.configuration ~= "sanitized" then
    return { code = test_checked.all(root, argv) }
  end
  -- The names or the JSON are for a program to read, so stdout holds nothing else.
  if list or parsed.set["--json"] == true then logger.said_to = Fs.stderr end
  local forced = parsed.set["--all"] == true or Env.read("COSMIC_TEST_ALL") == "1"
  -- A run under a case reproduces one input, and must see a property check it: a verdict that stood would print
  -- nothing of the case, so every test it selects runs.
  local fuzz_case = Env.read("FUZZ_CASE")
  if fuzz_case == "" then fuzz_case = nil end
  if fuzz_case ~= nil then forced = true end
  -- A run that stands on nothing another checkout reached, though it
  -- still shares what it reaches: what settles every test is this
  -- checkout's own evidence, or a run.
  local consult = not (parsed.set["--no-shared"] == true or
    Env.read("COSMIC_TEST_NO_SHARED") == "1")
  -- Only the CI gathering run asks this (ci/orchestration.tl's
  -- `checked_suite`); it reads verdicts the shares of the same run kept.
  local accept_foreign = Env.read("COSMIC_TEST_FOREIGN_KERNEL") == "1"
  local census = parsed.set["--census"] == true
  -- TODO: run a checked run's three tests that compare the bytecode of a
  -- module with the binary's (internal/build/harness_epoch_test.tl,
  -- cosmic/store_seal_test.tl, internal/build/rebuild_lock_tool_test.tl), which skip
  -- there. A checked worker is given the checked projection (the run's `database`
  -- below) where they read the tree's, so their bytecode is not the one they
  -- compare it with: it waits on a way for a test to read the tree's
  -- projection and the binary's own modules in a checked run.
  local bail = parsed.set["--bail"] == true or Env.read("COSMIC_TEST_BAIL") == "1"
  local show_output = parsed.set["--show-output"] == true
  -- A test that stands prints nothing, so a run that names its tests' files and asks for their output runs them.
  if show_output and TestSelection.names_files(selectors, root) then forced = true end
  -- A run asked to profile runs what it selects, since a test that stands writes no profile.
  local profile_dir = parsed.values["--profile"]
  if profile_dir ~= nil then
    if profile_dir == "" then
      log:complain("test: --profile needs a directory")
      return { code = 2 }
    end
    forced = true
  else
    profile_dir = Env.get("COSMIC_PROFILE")
  end
  if profile_dir ~= nil and profile_dir ~= "" then
    -- Made with its parents, for the workers to write into: the core makes only the last name of the run's own.
    local made, made_why = Fs.mkdirs(profile_dir, 0x1c0)
    if not made and parsed.values["--profile"] ~= nil then
      log:complain("test: --profile: " .. tostring(made_why))
      return { code = 5 }
    end
    local absolute, _ = Fs.absolute(profile_dir)
    profile = absolute
  end
  -- A bench run times what it selects, whatever verdict stands, one worker at a time: two at once time each other.
  if parsed.set["--bench"] == true then
    local target_ms = assert(parsed.integers["--target-ms"], "--target-ms has a default")
    local old = parsed.values["--against"]
    if old == "" then
      log:complain("test: --against: an empty name of a cosmic, a round or a commit")
      return { code = 2 }
    end
    if old ~= nil then
      return { code = test_against.run({ root = root, selectors = selectors, old = old,
        rounds = parsed.integers["--rounds"], target_ms = target_ms,
        target_given = parsed.all["--target-ms"] ~= nil, json = parsed.set["--json"] == true }) }
    end
    -- At least the rounds a band needs, so the round this run keeps can be an `--against bench-<ns>` baseline.
    local rounds = parsed.integers["--rounds"] or test_against.MIN_ROUNDS
    bench = { target_ns = target_ms * 1000000, rounds = rounds, json = parsed.set["--json"] == true }
    forced = true
    limits.jobs = 1
  elseif fuzz_deep then
    -- A deep fuzz run checks what it selects whatever verdict stands: its verdicts are of other inputs.
    forced = true
  end
  return { code = 0, options = {
    argv = argv, root = root, limits = limits, limit_words = limit_words(parsed), sandbox_mode = sandbox_mode, selectors = selectors, forced = forced,
    consult = consult, accept_foreign = accept_foreign, census = census, checks = checks, bail = bail,
    show_output = show_output, shard = shard, floors = floors, profile = profile, bench = bench,
    fuzz_deep = fuzz_deep, fuzz_case = fuzz_case, list = list, quiet = parsed.set["--quiet"] == true,
  } }
end

--- Runs what the line `read` asks ([`test.run`]).
function verb.run(read: verb_spec.Read): integer
  local asked = options_of(read)
  local options = asked.options
  if options == nil then return asked.code end
  return test.run(options)
end

--- The `test` verb as [`cmd/cosmic/verb_list.tl`] lists it.
verb.spec = {
  name = "test",
  guide = "none: the verb is for the tree's own checks and is described by `cosmic help test`; the quickstart is about reading data and writing programs, not running a tree's suite",
  tests = { "internal.build.test_test", "internal.build.test_selection_test", "internal.build.test_selection_tool_test" },
  parsed = function(read: verb_spec.Read): integer return verb.run(read) end,
  bare = false,
}

return verb
