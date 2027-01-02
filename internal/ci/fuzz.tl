-- Runs fuzz.yml's fuzz job from the checkout root on the checked core. It fuzzes the properties named by the job, or
-- all properties if none are named. Output is saved to `$RUNNER_TEMP/fuzz.out`, then written to the job log and
-- summarized on the run page with any failures. FUZZ_SEED, FUZZ_ITERS and the tests to fuzz come from the job.
--
-- The run executes `test --fuzz-deep` using the sanitized tool in GITHUB_WORKSPACE. It stops on its own before the
-- job's own limit can cut it off with nothing reported.
local BuildPaths = require("internal.ci.build_paths")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Context = require("internal.ci.context")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Descriptor = require("internal.ci.descriptor")
local Seams = require("internal.ci.seams")
local State = require("internal.ci.state")

local record Fuzz
  --- Parameters for one fuzz run: the checkout directory, the runner's scratch directory, the environment the test
  --- starts from, the selectors of tests to fuzz (all if none are given), where its output goes after it ends, and
  --- where the run's summary goes.
  record Run
    root: string
    selectors?: {string}
    temp: string
    env: {string:string}
    log: integer
    summarize: function(string)
  end

  --- Details scanned from a run's output, apart from how it ended.
  record Scanned
  --- The summary line `cosmic test` prints at the end of a run when properties stop drawing inputs at FUZZ_SECONDS
  --- ("test: fuzz: 3 properties stopped by ..."). It names those properties even when their tests pass. Nil if none
  --- stopped.
  mut stopped?: string
    --- The last line reporting run progress, which names the tests that have run longest. Nil if none appeared.
    mut running?: string
    --- Lines reporting slow tests ("slow: <test> took <time>"), stripped of the leading "test: ", up to `slow_lines`
    --- entries.
    mut slow: mut {string}
  end
end

--- The checked core, relative to the checkout's root: `bin/zig build
--- sanitized` builds it.
local executable <const> = "/sanitized/bin/cosmic"
local cut <const> = 300
local failing_lines <const> = 30
local report_lines <const> = 60
local chunk <const> = 65536
--- Default seconds a property may spend drawing inputs (cosmic/fuzz.tl's `FUZZ_SECONDS`), unless overridden by the
--- job environment. A property draws as many inputs as fit in that time, at least 64, and the run reports the count.
--- A test may run up to 1200 seconds and holds at most six properties.
local property_seconds <const> = "120"
--- Seconds after which no property starts (COSMIC_TEST_DEADLINE): 334 properties of 120 seconds, four or
--- five at a time, take about two and a half hours.
local deadline_seconds <const> = "9900"
--- Hard time limit for the run. The fuzz.yml job has 210 min, of which the build takes 6 to 18.
local limit_ns <const> = Clock.minutes(180)
--- Grace period after the limit for the run to stop its workers and report any failures so far.
local grace_ns <const> = Clock.minutes(1)

--- Returns up to `limit` elements of `from`, each terminated by a newline.
local function joined(from: {string}, limit: integer): string
  local out: mut {string} = {}
  for i, line in ipairs(from) do
    if i > limit then break end
    out[#out + 1] = line .. "\n"
  end
  return table.concat(out)
end

--- Number of bytes kept from the current line in [`each_line`].
local record Taken
  mut length: integer
end

--- Calls `each` with each line returned by `next_chunk`, including a final line without a trailing newline (as grep
--- reads lines). Truncates each line to `limit` bytes (defaults to `cut`) so a line of any length takes no more than
--- that. Stops when `next_chunk` returns "" or `each` returns true.
local function each_line(next_chunk: function(): string,
                         each: function(string): boolean, limit?: integer)
  local line: mut {string} = {}
  local taken: Taken = { length = 0 }
  local longest = limit or cut
  local function add(piece: string)
    if taken.length < longest and #piece > 0 then
      local kept = piece:sub(1, longest - taken.length)
      line[#line + 1] = kept
      taken.length = taken.length + #kept
    end
  end
  while true do
    local bytes = next_chunk()
    if bytes == "" then break end
    local at = 1
    while true do
      local newline = bytes:find("\n", at, true)
      if newline == nil then
        add(bytes:sub(at))
        break
      end
      add(bytes:sub(at, newline - 1))
      local whole = table.concat(line)
      line, taken.length = {}, 0
      if each(whole) then return end
      at = newline + 1
    end
  end
  if taken.length > 0 then each(table.concat(line)) end
end

--- Returns the opening lines of the summary, shown before the run.
function Fuzz.header(seed: string, iters: string): string
  return "FUZZ_SEED=" .. seed .. " FUZZ_ITERS=" .. iters .. "\n\n" ..
    "A failure's report names the FUZZ_CASE that checks its input again," ..
    " and its iteration under this seed.\n"
end

--- Returns the failure section added to a failed run's summary. Reads output chunks from `next_chunk` until it
--- returns "", listing each failing test's line first, followed by the failure reports beneath them, both bounded.
function Fuzz.failure(next_chunk: function(): string, seed: string): string
  local failing: mut {string} = {}
  local reports: mut {string} = {}
  each_line(next_chunk, function(line: string): boolean
    if (line:sub(1, 10) == "test: FAIL" or line:match("^test: %d+ of %d+ tests? failed, ") ~= nil) and
        #failing < failing_lines then
      failing[#failing + 1] = line
    end
    if line:sub(1, 6) ~= "build:" and line:sub(1, 6) ~= "test: " and
        #reports < report_lines then
      reports[#reports + 1] = line
    end
    return #failing == failing_lines and #reports == report_lines
  end)
  return "\nThe inputs are in the run's artifact whose name begins fuzz-inputs-" .. seed ..
    "; once fixed, keep each in testdata/fuzz/<property>/ as its" ..
    " report says.\n\n~~~~\n" .. joined(failing, failing_lines) .. "\n" ..
    joined(reports, report_lines) .. "~~~~\n"
end

--- Opens `path` and returns a chunk reader (as [`Fuzz.failure`] expects) that reads until EOF, and a function that
--- closes the file.
local type Next = function(): string
local type Close = function()
local function chunks(path: string): Next, Close
  local fd = assert(Descriptor.open_read(path))
  return function(): string
    return (assert(Descriptor.take(fd, chunk)))
  end, function()
    assert(Descriptor.close(fd))
  end
end

--- Prefix of the line `cosmic test` prints at the end of a slow test (internal/build/test_finish.tl's `slow_ns`).
local slow_prefix <const> = "test: slow: "
local stopped_prefix <const> = "test: fuzz: "
local slow_lines <const> = 60
local running_prefix <const> = "test: running "
--- Maximum line length read during scanning: the line listing what each property drew names over 300 properties.
local scan_cut <const> = 65536

--- Scans output chunks from `next_chunk` until it returns "", returning the slow-test lines, the line naming
--- properties that stopped drawing, and the last progress line.
function Fuzz.scan(next_chunk: function(): string): Fuzz.Scanned
  local scanned: Fuzz.Scanned = { slow = {} }
  each_line(next_chunk, function(line: string): boolean
    if line:sub(1, #slow_prefix) == slow_prefix then
      if #scanned.slow < slow_lines then
        local said = line:sub(#"test: " + 1)
        scanned.slow[#scanned.slow + 1] = said
      end
    elseif line:sub(1, #stopped_prefix) == stopped_prefix then
      scanned.stopped = line
    elseif line:sub(1, #running_prefix) == running_prefix then
      scanned.running = line
    end
    return false
  end, scan_cut)
  return scanned
end

--- Returns the summary sections for the properties that stopped drawing inputs and for the tests that ran long, or ""
--- if there are none.
function Fuzz.slow_summary(scanned: Fuzz.Scanned): string
  local out = ""
  local stopped = scanned.stopped
  if stopped ~= nil then
    out = "\nProperties that stopped drawing inputs at FUZZ_SECONDS, each having drawn fewer than" ..
      " asked:\n\n~~~~\n" .. stopped .. "\n~~~~\n"
  end
  if #scanned.slow == 0 then return out end
  return out .. "\nTests that ran five minutes or more, as each ended:\n\n~~~~\n" ..
    joined(scanned.slow, slow_lines) .. "~~~~\n"
end

--- Opens `path`, calls `use` with its chunk reader, and closes the file even if `use` raises.
local function reading(path: string, use: function(Next))
  local next_chunk, close = chunks(path)
  local called, raised = pcall(use, next_chunk)
  close()
  if not called then error(raised, 0) end
end

--- Fuzzes the properties matching `r.selectors` (or all properties in `r.root` if none are given) on the checked
--- core. Writes output to `$temp/fuzz.out` and then to `r.log`, and returns the exit status (124 if the run ended at
--- its time limit).
function Fuzz.execute(r: Fuzz.Run): integer
  local seed, iters = r.env["FUZZ_SEED"] or "", r.env["FUZZ_ITERS"] or ""
  r.summarize(Fuzz.header(seed, iters))
  -- A failing test's directory is left under TMPDIR, holding the
  -- shrunk input it kept (internal/build/test_pool.tl's sweep).
  local scratch = r.temp .. "/fuzz"
  assert(Fs.mkdirs(scratch))
  local env: mut {string:string} = {}
  for name, value in pairs(r.env) do
    env[name] = value
  end
  env["TMPDIR"] = scratch
  env["COSMIC_AUTO_BOOT"] = "0"
  env["COSMIC_TEST_TIMEOUT"] = "1200"
  env["COSMIC_TEST_DEADLINE"] = deadline_seconds
  env["FUZZ_SECONDS"] = r.env["FUZZ_SECONDS"] or property_seconds
  -- A deep run checks every fuzz property in the tree (each `fuzz_*` function) at the job's FUZZ_ITERS, regardless of
  -- any existing verdict.
  local argv: mut {string} = { BuildPaths.directory(r.root, env) .. executable, "test", "--fuzz-deep" }
  for _, selector in ipairs(r.selectors or {}) do
    argv[#argv + 1] = selector
  end
  local out = r.temp .. "/fuzz.out"
  local fd = assert(Descriptor.open_write(out))
  local result, trouble = Seams.calls().child_run(argv, { timeout_ns = limit_ns, grace_ns = grace_ns, process_group = true, cwd = r.root, env = env,
    stdout = fd, stderr = "stdout" })
  assert(Descriptor.close(fd))
  reading(out, function(next_chunk: Next)
    while true do
      local bytes = next_chunk()
      if bytes == "" then break end
      assert(Descriptor.put(r.log, bytes))
    end
  end)
  assert(result ~= nil, trouble)
  local running = ""
  reading(out, function(next_chunk: Next)
    local scanned = Fuzz.scan(next_chunk)
    running = scanned.running or ""
    local slow = Fuzz.slow_summary(scanned)
    if slow ~= "" then r.summarize(slow) end
  end)
  if result.ok then return 0 end
  if result.timed_out then
    r.summarize("\nEnded at its limit of " .. tostring(limit_ns // Clock.minutes(1)) .. " min. Progress when stopped:\n\n~~~~\n" .. running .. "\n~~~~\n")
  end
  reading(out, function(next_chunk: Next) r.summarize(Fuzz.failure(next_chunk, seed)) end)
  return if result.timed_out then 124 else Child.shell_status(result) end
end

--- Runs `cosmic-ci fuzz [selector...]` in the GITHUB_WORKSPACE checkout, using RUNNER_TEMP for scratch and this
--- process's environment.
function Fuzz.fuzz(argv: {string}): integer
  return Fuzz.execute({
    root = State.canonical_directory(Context.required("GITHUB_WORKSPACE")),
    temp = Context.required("RUNNER_TEMP"),
    selectors = argv,
    env = Env.all(),
    log = Descriptor.stdout,
    summarize = function(text: string) local _ = Context.summarize(text) end,
  })
end

return Fuzz
