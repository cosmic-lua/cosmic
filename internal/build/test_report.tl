--- Presentation for the test runner. Inputs are fresh snapshots of strings
--- and counts; no job, verdict, database or cache is handed to this module.
--- The runner decides outcomes and exit codes independently of these strings.

local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local plural = require("lang.plural")

--- A reason some tests gave for passing without checking, and how many gave it.
local record Tally
  reason: string
  count: integer
end

local record test_report
  --- The reason a module's standing hits were dropped in `stale` ([`internal.build.test_hits`]'s `decode_hits`) when
  --- they were numbered against a different text than the run's. Appended after "hits of" a module or "its hits".
  other_text: string

  record Failure
    message: string
    rerun?: string
    printed?: string
  end

  --- The coverage floors given to a run (`--min`, `--min-file`), each a percentage from 0 to 100. A field is nil if
  --- that floor was not requested.
  record Floors
    min?: number
    min_file?: number
  end

  --- The executable lines of one file of the run and how many a test hit.
  record FileLines
    path: string
    hit: integer
    lines: integer
  end

  --- What fell short of the coverage floors: one line per shortfall, and the clause for the run's summary line ("" if
  --- nothing fell short).
  record Shortfall
    lines: {string}
    clause: string
  end

  --- A passing test and what it printed.
  record Shown
    id: string
    printed: string
  end

  record Build
    modules: integer
    --- The number of additional test modules in the tree, when the run left out those it does not run
    --- ([`importer.Result`]'s `apart`).
    apart?: integer
    compiled: integer
    cached: integer
    shared: integer
    parsed: integer
    shared_parses: integer
    files: integer
    read: integer
  end

  --- Timing breakdown of a run ([`test_report.time`]), in nanoseconds. Holds the four phases of the run in order. For
  --- the running phase, it also holds the time this process spent starting and recording each worker (during which it
  --- starts and collects no other worker), and the tests' own time as reported by their workers, summed over `ran`
  --- tests running `workers` at a time.
  record Spent
    mut building_ns: integer
    mut keying_ns: integer
    mut running_ns: integer
    mut settling_ns: integer
    mut starting_ns: integer
    mut recording_ns: integer
    mut tests_ns: integer
    mut ran: integer
    mut workers: integer
  end

  record Passed
    --- Every test, those skipped and `na` too.
    total: integer
    modules: integer
    --- How many ran and passed: a test that this host skipped is in `skipped` alone.
    ran: integer
    cached: integer
    skipped: integer
    --- Of those that ran, how many passed having made no call to `assert`.
    unchecked?: integer
    --- Of the tests chosen, how many are not applicable on this platform,
    --- none of which ran or stood.
    na?: integer
    every: integer
    shared: integer
  end
end

--- Returns `word` quoted as a single POSIX shell word. Returns `word` as is if it holds no shell-special characters;
--- otherwise single-quotes it with each `'` written as `'\''`. A word starting with `-` is prefixed with `./` first
--- so a command does not take it for an option.
local function shell_word(word: string): string
  if word:sub(1, 1) == "-" then word = "./" .. word end
  if word ~= "" and not word:find("[^%w_./:@%%+=,-]") then return word end
  return "'" .. (word:gsub("'", "'\\''")) .. "'"
end

--- The maximum number of trailing bytes shown from a failing test's output.
local printed_most <const> = 4096

--- Formats `printed` as `  | ` lines. If `whole` is true, returns all of it; otherwise returns its last
--- `printed_most` bytes under a line noting the truncation.
local function printed_lines(printed: string, whole?: boolean): {string}
  local lines: mut {string} = {}
  if whole ~= true and #printed > printed_most then
    lines[1] = "  | (cut to its last " .. plural.count(printed_most, "byte") .. ": it printed " .. plural.count(#printed, "byte") .. ")"
    printed = printed:sub(-printed_most)
  end
  for line in String.lines((printed:gsub("\n$", ""))) do
    lines[#lines + 1] = "  | " .. line
  end
  return lines
end

--- Groups `<module> <test>: <why>` entries by module and reason into sorted `<label><module>: N tests, <why>` lines.
--- If `lone` is true, a module and reason given by only one test keeps that test's own line. Entries of any other
--- form stay on their own lines.
local function counted(entries: {string}, label: string, lone: boolean): {string}
  local groups: mut {string: mut {string}} = {}
  local lines: mut {string} = {}
  for _, entry in ipairs(entries) do
    local module, why = entry:match("^(%S+) %S+: (.*)$")
    if module ~= nil and why ~= nil then
      local key = module .. ": " .. why
      local group = groups[key]
      if group == nil then
        groups[key] = { entry }
      else
        group[#group + 1] = entry
      end
    else
      lines[#lines + 1] = label .. entry
    end
  end
  for key, group in pairs(groups) do
    if lone and #group == 1 then
      lines[#lines + 1] = label .. group[1]
    else
      local module, why = key:match("^(%S+): (.*)$")
      lines[#lines + 1] = label .. tostring(module) .. ": " .. plural.count(#group, "test") .. ", " .. tostring(why)
    end
  end
  table.sort(lines)
  return lines
end

--- Replaces each test scratch directory path (under /tmp/cosmic-test-) in `reason` with `<dir>`, so modules that gave
--- the same reason group together.
local function alike(reason: string): string
  return (reason:gsub("/tmp/cosmic%-test%-[^%s:)]*", "<dir>"))
end

--- Formats skipped tests (`<module> <test>: <reason>`) as sorted lines. Tests in the same module that gave the same
--- reason are counted on one line, so a host lacking what a module checks reports it once. A test with a reason no
--- other test in its module gave keeps its own line.
function test_report.skips(skips: {string}): {string}
  -- A reason given by more than one module is collapsed into one line with the module count. The module names are in
  -- the run's records, and listing them does not help a host that lacks what the reason names.
  local modules: mut {string: mut {string: boolean}} = {}
  local tests: mut {string: integer} = {}
  for _, entry in ipairs(skips) do
    local module, said = entry:match("^(%S+) %S+: (.*)$")
    if module ~= nil and said ~= nil then
      local why = alike(said)
      local of = modules[why]
      if of == nil then
        modules[why] = { [module] = true }
      else
        of[module] = true
      end
      tests[why] = (tests[why] or 0) + 1
    end
  end
  local across: mut {string: boolean} = {}
  for why, of in pairs(modules) do
    local n = 0
    for _ in pairs(of) do
      n = n + 1
    end
    if n > 1 then
      across[why] = true
    end
  end
  local kept: mut {string} = {}
  local lines: mut {string} = {}
  for _, entry in ipairs(skips) do
    local said = entry:match("^%S+ %S+: (.*)$")
    if said ~= nil and across[alike(said)] == true then
      -- Counted below, once.
    else
      kept[#kept + 1] = entry
    end
  end
  for _, line in ipairs(counted(kept, "test: SKIP  ", true)) do
    lines[#lines + 1] = line
  end
  for why in pairs(across) do
    local n = 0
    for _ in pairs(modules[why] or {}) do
      n = n + 1
    end
    lines[#lines + 1] = "test: SKIP  " .. plural.count(tests[why] or 0, "test") .. " in " .. plural.count(n, "module") ..
      ", " .. why
  end
  table.sort(lines)
  return lines
end

--- Returns lines for each test that passed without calling `assert`, sorted like skips.
function test_report.unchecked(ids: mut {string}): {string}
  table.sort(ids)
  local lines: mut {string} = {}
  for _, id in ipairs(ids) do
    lines[#lines + 1] = "test: NO ASSERT  " .. id
  end
  if #lines > 0 then
    lines[#lines + 1] = "  hint: a test that cannot check its subject here calls Test.skip(reason) of cosmic.test, and is listed as " ..
      "skipped; one that returns early passes unchecked"
  end
  return lines
end

--- Returns one sorted line for each reason passed to [`Test.passed_unchecked`], with the count of tests that gave it.
--- These tests passed deliberately without checking.
function test_report.deliberate(reasons: {string}): {string}
  local counts: mut {string:integer} = {}
  for _, reason in ipairs(reasons) do
    local seen = counts[reason]
    counts[reason] = if seen == nil then 1 else seen + 1 end
  end
  local order: mut {Tally} = {}
  for reason, count in pairs(counts) do
    order[#order + 1] = { reason = reason, count = count }
  end
  table.sort(order, function(a: Tally, b: Tally): boolean
    return a.reason < b.reason
  end)
  local lines: mut {string} = {}
  for _, row in ipairs(order) do
    lines[#lines + 1] = "test: NOTHING TO CHECK  " .. plural.count(row.count, "test") ..
      " passed deliberately without checking: " .. row.reason
  end
  return lines
end

--- Returns the line prefix a fuzz property prints in worker output when it stops drawing inputs at its time limit
--- (FUZZ_SECONDS, cosmic/fuzz.tl). The rest of the line is "<property> drew N of M inputs in S s ...".
function test_report.stopped_prefix(): string
  return "fuzz stopped: "
end

--- Returns the line prefix a fuzz property prints in worker output under a case (FUZZ_CASE, cosmic/fuzz.tl). The rest
--- of the line is "checked <slug>" if the case names the property, and "skipped <slug>" if it names another.
function test_report.case_prefix(): string
  return "fuzz case: "
end

--- Returns the failure message when a run under `FUZZ_CASE=case` has no property that checked `case`, listing the
--- sorted unique slugs of the properties that skipped it. Returns "" if at least one property checked it.
function test_report.case_unmatched(case: string, checked: integer, skipped: {string}): string
  if checked > 0 then return "" end
  local seen: mut {string: boolean} = {}
  local names: mut {string} = {}
  for _, name in ipairs(skipped) do
    if seen[name] == nil then
      seen[name] = true
      names[#names + 1] = name
    end
  end
  table.sort(names)
  local ran = if #names == 0 then "the selected tests ran no fuzz property" else
    "the selected tests ran " .. table.concat(names, ", ") end
  return "FUZZ_CASE=" .. case .. " names no property that ran: " .. ran ..
    "; a case is <property>:<case seed>, as a failure's reproduce line prints it"
end

--- Returns a one-line summary listing the sorted properties that stopped drawing at their time limit, with what they
--- drew of what was asked. Returns an empty table if none stopped.
function test_report.stopped(entries: mut {string}): {string}
  table.sort(entries)
  if #entries == 0 then return {} end
  local names: mut {string} = {}
  for i, entry in ipairs(entries) do
    names[i] = entry:match("^(.-) in %d+ s") or entry
  end
  return { "test: fuzz: " .. plural.count(#entries, "property", "properties") ..
      " stopped by FUZZ_SECONDS: " .. table.concat(names, ", ") }
end

--- Formats not-applicable tests (`<module> <test>: <why>`), grouped into one sorted line per module and reason; a
--- module requires what this platform never has, and its tests share that. Entries of any other form stay on their
--- own lines. If any tests require the checked core and the running tool belongs to a checkout, a final line explains
--- how to run them. `tool` is the running tool, [`bin/cosmic`] in a build directory (holding `build.db`) if built by
--- a checkout.
function test_report.nas(nas: {string}, tool?: string): {string}
  local lines: mut {string} = {}
  local checked = false
  for _, line in ipairs(counted(nas, "test: N/A  ", false)) do
    lines[#lines + 1] = line
    if line:find("requires checked", 1, true) ~= nil then checked = true end
  end
  if checked then
    local own, _ = Proc.executable()
    local build_dir = Fs.dirname(Fs.dirname(tool or own or ""))
    local database, _ = sys.stat(build_dir .. "/build.db")
    if database ~= nil then
      lines[#lines + 1] = "  hint: the checked core runs what requires checked: cosmic test --checked FILE"
    end
  end
  return lines
end

--- Returns `failures` with each unloadable module's test failures folded into one failure for that module. All of its
--- tests failed for the same top-level cause outside every test. Uses the first test's cause (sorted by name),
--- because the error text can differ between tests (such as a path under each worker's own directory). The folded
--- failure lists the tests, states where the cause ran, and uses the module's file as its rerun selector.
local function unloaded(failures: {test_report.Failure}): {test_report.Failure}
  local record Group
    module: string
    mut first: test_report.Failure
    mut cause: string
    mut first_name: string
    names: mut {string}
  end
  local out: mut {test_report.Failure} = {}
  local groups: mut {string: Group} = {}
  local order: mut {Group} = {}
  for _, failure in ipairs(failures) do
    local module, name, cause = failure.message:match("^(%S+) (%S+): (the module failed to load: .*)$")
    if module ~= nil and name ~= nil and cause ~= nil then
      local group = groups[module]
      if group == nil then
        local made: Group = { module = module, first = failure, cause = cause, first_name = name, names = {} }
        groups[module] = made
        order[#order + 1] = made
        group = made
      elseif name < group.first_name then
        group.first, group.cause, group.first_name = failure, cause, name
      end
      group.names[#group.names + 1] = name
    else
      out[#out + 1] = failure
    end
  end
  for _, group in ipairs(order) do
    local names, first, cause = group.names, group.first, group.cause
    table.sort(names)
    local newline = cause:find("\n", 1, true)
    local head = if newline == nil then cause else cause:sub(1, newline - 1) end
    local rest = if newline == nil then "" else cause:sub(newline) end
    local rerun = first.rerun
    local none = if #names == 1 then "its test did not run (" else "none of its " .. plural.count(#names, "test") .. " ran (" end
    out[#out + 1] = {
      message = group.module .. ": " .. head .. "\n  " .. none .. table.concat(names, ", ") ..
        "): what failed ran as the module loaded, at its top level and outside every test; move it into a test " ..
        "or a function the tests call" .. rest,
      rerun = if rerun ~= nil then (rerun:gsub(":[^:/]*$", "")) else nil end,
      printed = first.printed,
    }
  end
  return out
end

--- Formats each failure with its rerun selector and the tail of its output. A failure line has the form
--- `test: FAIL  <module> <name>: <message>`, which CI reads, or `<module>: <message>` for a module that failed to
--- load (CI reads `test: FAIL` alone).
function test_report.failures(given: {test_report.Failure}, prefix: string): {string}
  local failures: mut {test_report.Failure} = {}
  for _, failure in ipairs(unloaded(given)) do
    failures[#failures + 1] = failure
  end
  table.sort(failures, function(a: test_report.Failure, b: test_report.Failure): boolean
    return a.message < b.message
  end)
  local lines: mut {string} = {}
  for _, failure in ipairs(failures) do
    lines[#lines + 1] = "test: FAIL  " .. failure.message
    local rerun = failure.rerun
    if rerun ~= nil then
      lines[#lines + 1] = "  rerun: " .. prefix .. "cosmic test " ..
        shell_word(rerun)
    end
    local printed = failure.printed
    if printed ~= nil then
      for _, line in ipairs(printed_lines(printed)) do
        lines[#lines + 1] = line
      end
    end
  end
  return lines
end

--- Formats output printed by passing tests (`cosmic test --show-output`), sorted by id. Each test's id appears on its
--- own line with its output beneath it, formatted like a failure's output.
function test_report.shown(shown: mut {test_report.Shown}): {string}
  table.sort(shown, function(a: test_report.Shown, b: test_report.Shown): boolean
    return a.id < b.id
  end)
  local lines: mut {string} = {}
  for _, one in ipairs(shown) do
    lines[#lines + 1] = "test: PASS  " .. one.id
    for _, line in ipairs(printed_lines(one.printed, true)) do
      lines[#lines + 1] = line
    end
  end
  return lines
end

--- Returns the note a run without `--show-output` reports for the `printed` tests that ran, passed and printed
--- something. Their output is shown only for a failure, and a reader who printed to look at a value finds the flag
--- here.
function test_report.unshown_note(printed: integer): string?
  if printed == 0 then return nil end
  return "test: " .. plural.count(printed, "passing test") .. " that ran printed output, which --show-output shows"
end

--- Returns the note `--show-output` reports for the `stood` tests that did not run and printed nothing. A verdict
--- that stands is not run again.
function test_report.shown_note(stood: integer): string?
  if stood == 0 then return nil end
  return "test: show-output: " .. plural.count(stood, "test") .. " stood and so printed nothing; --all runs " ..
    (if stood == 1 then "it" else "them" end)
end

--- Adds the relative `path` to `found` and to `seen`, unless `seen` holds it or a part of it is `..`, which may leave
--- the tree.
local function add_inside(found: mut {string}, seen: mut {string:boolean}, path: string)
  if seen[path] ~= nil then return end
  for part in path:gmatch("[^/]+") do
    if part == ".." then return end
  end
  seen[path] = true
  found[#found + 1] = path
end

--- Returns the unique relative paths in the tree that a failure `message` reports as not found
--- (`path: No such file or directory`), in order. These are paths a sandboxed test may have been denied. Absolute
--- paths, URLs, and paths that leave the tree are excluded.
function test_report.missing_relative_paths(message: string): {string}
  local found: mut {string} = {}
  local seen: mut {string:boolean} = {}
  local not_found = (sys.errno_message(sys.ENOENT):gsub("%p", "%%%0"))
  -- A path starts the message or follows a space, a quote or a parenthesis;
  -- the tail of a longer path or a URL (`//host/x`) never does.
  for path in ("\n" .. message):gmatch("[%s'\"(]([^%s:'\"/(][^%s:'\")]*)['\")]?: " .. not_found) do
    add_inside(found, seen, path)
  end
  return found
end

--- Returns the unique relative paths that a failure `message` says a child could not start without `rx`
--- (cosmic.child's `child: start: Permission denied: running "PATH"`, or "Operation not permitted" under Seatbelt),
--- in order. Excludes absolute paths and paths that leave the tree.
function test_report.unstarted_relative_paths(message: string): {string}
  local found: mut {string} = {}
  local seen: mut {string:boolean} = {}
  -- Landlock refuses with EACCES, Seatbelt with EPERM.
  local denied: mut {string:boolean} = { [sys.errno_message(sys.EACCES)] = true, [sys.errno_message(sys.EPERM)] = true }
  for why, path in message:gmatch("child: start: ([^:\n]+): running \"([^\"]+)\"") do
    if denied[why] == true and path:sub(1, 1) ~= "/" then add_inside(found, seen, path) end
  end
  return found
end

--- Returns a hint for a failed sandboxed test when `message` reports an EPERM refusal. Lists what the worker's filter
--- refuses without a declaration: a socket if the module declares no `loopback` address, and a setuid or setgid bit
--- if it declares no `setid`. Returns "" if it declares both or `message` reports no refusal. Because `message` does
--- not say what was refused, each undeclared feature is listed with the declaration it needs.
function test_report.refusal_hint(message: string, loopback: boolean, setid: boolean): string
  if message:find(sys.errno_message(sys.EPERM), 1, true) == nil then return "" end
  local needs: mut {string} = {}
  if not loopback then
    needs[#needs + 1] = "an inet socket, or a unix socket at a path, loopback = { \"127.0.0.1\" }"
  end
  if not setid then
    needs[#needs + 1] = "a file's setuid or setgid bit, grants = { { calls = \"setid\" } }"
  end
  if #needs == 0 then return "" end
  return "this test's sandbox refuses what its module's Test.policy does not declare: for " ..
    table.concat(needs, "; for ") .. " (see cosmic docs cosmic.test)"
end

--- Returns a hint for `path`, a tree file a test tried to run outside its sandbox permissions, naming the grant that
--- allows running it. If `readable` is true, the test declared `path` for reading (`r`), so the hint says it can read
--- but not run `path`; otherwise it says `path` is not in the sandbox at all.
function test_report.run_hint(path: string, readable: boolean): string
  return path .. (if readable then " is in this test's sandbox to read, not to run" else
    " is not in this test's sandbox, though it is in the tree" end) .. ": grant it in " ..
    "Test.policy { grants = { { path = \"" .. path .. "\", letters = \"rx\" } } } (see cosmic docs cosmic.test)"
end

--- Returns a hint for `path`, a tree file a test read without declaring it, explaining that `path` is in the tree but
--- not in the test's sandbox. If `path` is in a directory, the hint also includes the directory's grant for a test
--- that reads more of that directory.
function test_report.tree_hint(path: string): string
  local dir = path:match("^(.+)/[^/]+$")
  return path .. " is not in this test's sandbox, though it is in the tree: grant it in " ..
    "Test.policy { grants = { { path = \"" .. path .. "\", letters = \"r\" } } }" ..
    (if dir ~= nil then ", or, for a test that reads more of " .. dir .. "/, grant the directory: " ..
        "{ path = \"" .. dir .. "/\", letters = \"r\" }" else "" end) ..
    " (see cosmic docs cosmic.test)"
end

--- Returns a summary of compilation and staging counts, including reuse from another checkout.
function test_report.build(counts: test_report.Build, elapsed: string): string
  local apart = counts.apart
  return "build: " .. plural.count(counts.modules, "module") ..
    (if apart ~= nil then ", without " .. plural.count(apart, "other test module") ..
        ", which cosmic check . compiles" else "" end) .. " (" .. tostring(counts.compiled) ..
    " compiled, " .. tostring(counts.cached) .. " cached" ..
    (if counts.shared > 0 then ", " .. tostring(counts.shared) .. " of them taken from another checkout" else "" end) ..
    (if (counts.parsed > 0 or counts.shared_parses > 0) then "; " ..
        plural.count(counts.parsed, "source") .. " parsed" ..
        (if counts.shared_parses > 0 then ", " .. tostring(counts.shared_parses) .. " taken from another checkout" else "" end) else "" end) ..
    "; " .. plural.count(counts.files, "file") .. " staged, " .. tostring(counts.read) .. " read) in " ..
    elapsed
end

test_report.other_text = "came from runs on other text"

--- Returns the number of modules in `stale`, which maps each module whose standing hits a run dropped to the reason
--- ([`internal.build.test_hits`]'s `decode_hits`).
local function modules_left_out(stale: {string:string}): integer
  local count = 0
  for _ in pairs(stale) do
    count = count + 1
  end
  return count
end

--- The maximum number of modules dropped for a reason other than another text that [`partial_note`] lists.
local named_kept <const> = 3

--- Returns the note appended after "; " to the coverage line and floor failures when a figure is missing hits from
--- the modules in `stale`. Includes the count of dropped modules and, for each dropped for a reason other than
--- [`test_report.other_text`], the module and its reason.
local function partial_note(stale: {string:string}): string
  -- A few named are enough to start on; a mass of them would make one enormous coverage line.
  local partial = modules_left_out(stale)
  local others: mut {string} = {}
  for path, why in pairs(stale) do
    if why ~= test_report.other_text then others[#others + 1] = path end
  end
  if #others == 0 then
    return "partial: hits of " .. plural.count(partial, "module") .. " " .. test_report.other_text ..
      "; `--all` reruns them"
  end
  table.sort(others)
  local parts: mut {string} = {}
  if #others < partial then
    parts[1] = tostring(partial - #others) .. " " .. test_report.other_text
  end
  for index, path in ipairs(others) do
    if index > named_kept then
      parts[#parts + 1] = "and " .. tostring(#others - named_kept) .. " more"
      break
    end
    parts[#parts + 1] = "the hits of " .. path .. " " .. assert(stale[path], "a listed path is in stale")
  end
  return "partial: hits of " .. plural.count(partial, "module") .. " are left out (" ..
    table.concat(parts, "; ") .. "); `--all` reruns them"
end

--- The maximum number of decimal places a floor may have. A figure checked against a floor prints to that many places
--- ([`places`]), and [`under`] compares in millionths of a percent, so both are exact.
local MOST_DECIMALS <const> = 4

--- Parses `text` as a percentage for `flag`, from 0 to 100 with an optional decimal part of at most [`MOST_DECIMALS`]
--- digits. Returns nil and an error message if `text` is invalid. Forms `tonumber` accepts beyond that (hexadecimal,
--- exponents, `inf`, `nan`) are rejected.
function test_report.percent(text: string, flag: string): number?, string
  local number = if text:match("^%d+$") or text:match("^%d+%.%d+$") then tonumber(text) else nil end
  if number == nil or number > 100 then
    return nil, flag .. " must be a percentage from 0 to 100, not " .. text
  end
  local decimals = text:match("%.(%d+)$")
  if decimals ~= nil and #decimals > MOST_DECIMALS then
    return nil, flag .. " takes at most " .. plural.count(MOST_DECIMALS, "decimal") .. ", which a figure prints to " ..
      "and the check compares exactly, not " .. text
  end
  return number + 0.0, ""
end

--- Returns true if `hit` of `lines` is under the floor `least`, in percent. A value at the floor is not under it. A
--- run or file with no lines to cover is not under any floor, because there is nothing to reach. The comparison uses
--- integer millionths of a percent. In floating point, `least * lines` rounds `64.4 * 250` above 16100, which would
--- put a file exactly at the floor under it.
local function under(hit: integer, lines: integer, least: number): boolean
  if lines == 0 then return false end
  return hit * 100000000 < math.floor(least * 1000000 + 0.5) * lines
end

--- Powers of 10 for each decimal place count a figure prints with, from 1 to [`MOST_DECIMALS`].
local SCALES <const>: {integer} = { 10, 100, 1000, 10000 }

--- Returns the number of decimal places to show for a figure held to `floor`. The count matches `floor` and is at
--- least one, so a figure under a floor of 97.35 shows 97.34 and never 97.3. A floor has at most [`MOST_DECIMALS`]
--- decimal places ([`test_report.percent`]).
local function places(floor?: number): integer
  if floor == nil then return 1 end
  for decimals, scale in ipairs(SCALES) do
    local scaled = floor * scale
    if math.abs(scaled - math.floor(scaled + 0.5)) < 1e-6 then return decimals end
  end
  return MOST_DECIMALS
end

--- Formats `hit` of `lines` as a percentage with `decimals` decimal places (1 to [`MOST_DECIMALS`]), rounded down, so
--- a figure below a floor never prints as reaching it (1599/2000 prints as 79.9%, not 80.0%). Uses integer arithmetic
--- so no figure rounds up.
local function shown(hit: integer, lines: integer, decimals: integer): string
  local scale = assert(SCALES[decimals], "a figure prints with 1 to MOST_DECIMALS decimals")
  local scaled = if lines == 0 then 0 else (hit * 100 * scale) // lines end
  return tostring(scaled // scale) .. "." .. string.format("%0" .. tostring(decimals) .. "d", scaled % scale)
end

--- Returns the coverage line. Coverage is informational unless the run asked for a floor (`floors`, `--min` or
--- `--min-file`), which [`test_report.floor`] enforces. The runner separately enforces C-function entry. The figure
--- matches what a failure under `--min` prints ([`shown`]). It is rounded down to as many decimal places as that
--- floor has, with at least one. If the figure omits the standing hits of the modules listed in `stale`, the line
--- says so. That figure is at most what the tests reach.
function test_report.coverage(hit: integer, total: integer, floors?: test_report.Floors,
                              stale?: {string:string}): string
  local note = if floors == nil then "; informational, never a failure" elseif total == 0 then
    "; no lines to cover, so a floor holds vacuously" else "" end
  if stale ~= nil and next(stale) ~= nil then note = note .. "; " .. partial_note(stale) end
  return string.format("test: coverage %s%% (%d/%d %s%s)",
    shown(hit, total, places(if floors ~= nil then floors.min else nil end)), hit, total, plural.noun(total, "line"), note)
end

--- Returns the shortfalls against `floors` for a run that hit `hit` of `total` executable lines across `files`: the
--- total if it is under `--min`, and each file in `files` with lines that is under `--min-file`, by path. Each
--- shortfall produces a failure line and a summary clause.
---
--- `stale` maps each module whose standing hits the run dropped to the reason (most numbered in another text). A
--- figure without those hits is at most the true coverage, so a figure at or above a floor meets it, and one under it
--- still fails. Its failure line and summary clause note that the figure is partial, because only a run of those
--- tests (`--all`) has the figure a floor can pass or fail on.
function test_report.floor(hit: integer, total: integer, files: {test_report.FileLines},
                           floors: test_report.Floors, stale?: {string:string}): test_report.Shortfall
  local lines: mut {string} = {}
  local clauses: mut {string} = {}
  local dropped = stale or {}
  local partial = modules_left_out(dropped)
  local min = floors.min
  if min ~= nil and under(hit, total, min) then
    local note = if partial > 0 then "; " .. partial_note(dropped) else "" end
    lines[#lines + 1] = string.format("test: FAIL  coverage: %s%% (%d/%d %s%s) is under --min %g%%",
      shown(hit, total, places(min)), hit, total, plural.noun(total, "line"), note, min)
    clauses[#clauses + 1] = string.format("%s%% under --min %g%%%s", shown(hit, total, places(min)), min,
      if partial > 0 then " on a partial figure" else "" end)
  end
  local least = floors.min_file
  if least ~= nil then
    local sorted: mut {test_report.FileLines} = {}
    for _, file in ipairs(files) do
      if file.lines > 0 and under(file.hit, file.lines, least) then sorted[#sorted + 1] = file end
    end
    table.sort(sorted, function(a: test_report.FileLines, b: test_report.FileLines): boolean
      return a.path < b.path
    end)
    local partial_files = 0
    for _, file in ipairs(sorted) do
      local note = ""
      local why = dropped[file.path]
      if why ~= nil then
        partial_files = partial_files + 1
        note = "; partial: its hits " .. why .. "; `--all` reruns them"
      end
      lines[#lines + 1] = string.format("test: FAIL  coverage: %s %s%% (%d/%d %s%s) is under --min-file %g%%",
        file.path, shown(file.hit, file.lines, places(least)), file.hit, file.lines, plural.noun(file.lines, "line"), note, least)
    end
    if #sorted > 0 then
      clauses[#clauses + 1] = string.format("%s under --min-file %g%%%s", plural.count(#sorted, "file"), least,
        if partial_files > 0 then " (" .. tostring(partial_files) .. " on a partial figure)" else "" end)
    end
  end
  if #clauses == 0 then return { lines = lines, clause = "" } end
  return { lines = lines, clause = "coverage floor not met: " .. table.concat(clauses, ", ") }
end

--- Returns a [`test_report.Spent`] with nothing spent.
function test_report.unspent(): test_report.Spent
  return { building_ns = 0, keying_ns = 0, running_ns = 0, settling_ns = 0, starting_ns = 0, recording_ns = 0,
    tests_ns = 0, ran = 0, workers = 0 }
end

--- Formats `ns` as seconds to one decimal place, as used in the `time` line.
local function seconds(ns: integer): string
  return string.format("%.1f s", ns / 1e9)
end

--- Returns a run's `time` line (without the `test: ` prefix), showing where time went in phase order so test time is
--- separated from the time around it. Omits worker details if no tests ran.
function test_report.time(spent: test_report.Spent): string
  local running = "running " .. seconds(spent.running_ns)
  if spent.ran > 0 then
    running = running .. " (" .. seconds(spent.tests_ns) .. " in " .. plural.count(spent.ran, "test") .. ", up to " ..
      tostring(spent.workers) .. " at a time; the runner " .. seconds(spent.starting_ns) .. " starting their workers and " ..
      seconds(spent.recording_ns) .. " recording them)"
  end
  return "time: building " .. seconds(spent.building_ns) .. ", keying " .. seconds(spent.keying_ns) .. ", " .. running ..
    ", settling coverage and records " .. seconds(spent.settling_ns)
end

--- Returns a passing run's summary (after `test: `): the outcome first, then the counts. Any new count must go after
--- `stood`, because CI's driver reads the earlier counts by position (internal/ci/suite_output.tl). Tests that this
--- host skipped or cannot check are not passes and are counted separately, not among those that ran. If no tests ran
--- and some stood, the summary ends by saying why and how to run them.
function test_report.passed(counts: test_report.Passed, elapsed: string): string
  local unchecked, na = counts.unchecked or 0, counts.na or 0
  return plural.count(counts.total - counts.skipped - na, "test") .. " passed in " ..
    plural.count(counts.modules, "module") .. "; " ..
    tostring(counts.ran) .. " ran, " .. tostring(counts.cached) .. " stood, " ..
    (if counts.skipped > 0 then (tostring(counts.skipped) .. " skipped (this host could not check " ..
      (if counts.skipped == 1 then "it" else "them" end) .. "), ") else "" end) ..
    (if unchecked > 0 then (tostring(unchecked) .. " made no call to assert, ") else "" end) ..
    (if na > 0 then (tostring(na) .. " n/a (this platform has none of what they check), ") else "" end) ..
    (if counts.every > 0 then (tostring(counts.every) .. " run every time (no key holds them), ") else "" end) ..
    (if counts.shared > 0 then (tostring(counts.shared) .. " of them on another checkout's verdict, ") else "" end) ..
    (if counts.ran == 0 and counts.cached > 0 then (if counts.cached == 1 then
      "none ran, because nothing in the standing test's key changed since its verdict (--all runs it), " else
      "none ran, because nothing in the standing tests' keys changed since their verdicts (--all runs them), " end)
      else "" end) ..
    elapsed
end

--- Returns the single-line summary for a passing `--quiet` run (after `test: `), omitting values that vary between
--- runs such as elapsed time or what stood. Counts passes the same way [`test_report.passed`] does.
function test_report.quiet(counts: test_report.Passed): string
  local unchecked, na = counts.unchecked or 0, counts.na or 0
  return plural.count(counts.total - counts.skipped - na, "test") .. " passed" ..
    (if unchecked > 0 then (" (" .. tostring(unchecked) .. " made no call to assert)") else "" end) ..
    (if counts.skipped > 0 then ("; " .. tostring(counts.skipped) .. " skipped") else "" end) ..
    (if na > 0 then ("; " .. tostring(na) .. " n/a on this platform") else "" end)
end

--- Returns a failing run's summary (after `test: `). The runner has already decided failure before calling this
--- function.
---
--- `not_run` is the number of tests not started because the run bailed (`cosmic test --bail`) or passed its deadline
--- (`--deadline`). `stopped_by` describes what stopped the run (defaults to "the first failure"). Neither is included
--- in the earlier counts, and both appear last so readers that parse the earlier counts by position are unaffected.
function test_report.failed(failures: integer, total: integer, errors: integer,
                            elapsed: string, not_run?: integer, stopped_by?: string): string
  return tostring(failures) .. " of " .. plural.count(total, "test") .. " failed, " ..
    plural.count(errors, "infrastructure error") .. ", " .. elapsed ..
    (if not_run ~= nil and not_run > 0 then ("; " .. tostring(not_run) .. " not run after " ..
      (stopped_by or "the first failure")) else "" end)
end

return test_report
