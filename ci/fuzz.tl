-- fuzz.yml's run: the properties it names, or every one, fuzzed on the checked core, from the
-- checkout's root, its output kept in `$RUNNER_TEMP/fuzz.out`, then written to the
-- job's log and summed up on the run's page, which says what failed.
-- FUZZ_SEED and FUZZ_ITERS come from the job, and so do the tests to fuzz.
--
-- The run is `test --fuzz-deep` of the sanitized tool in GITHUB_WORKSPACE. It
-- ends by itself before the job's own limit would cut it off with nothing said.
local BuildPaths = require("ci.build_paths")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Context = require("ci.context")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Descriptor = require("ci.descriptor")
local Seams = require("ci.seams")
local State = require("ci.state")

local record Fuzz
  --- One fuzz run: the checkout it runs in, the runner's scratch, the
  --- environment the test starts from, the selectors of the tests to
  --- fuzz (all where none), where its output goes once it
  --- ended, and where the run's summary goes.
  record Run
    root: string
    selectors?: {string}
    temp: string
    env: {string:string}
    log: integer
    summarize: function(string)
  end

  --- What a run's output says of how it went, besides its end.
  record Scanned
  --- The line `cosmic test` ends a run with when properties stopped drawing
  --- inputs at FUZZ_SECONDS ("test: fuzz: 3 properties stopped by ..."), which
  --- names them even when their tests passed; nil when none did.
  mut stopped?: string
    --- The last line that said how far the run was, which names the
    --- tests that had run longest; nil when none did.
    mut running?: string
    --- Every line that ended a slow test ("slow: <test> took <time>"),
    --- without its "test: ", the first `slow_lines`.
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
--- Seconds a property may spend drawing inputs (cosmic/fuzz.tl's
--- `FUZZ_SECONDS`), unless the job's environment says another number. A
--- property whose inputs cost 0.1 s to 0.5 s on the checked core (the
--- checker's, the relation's, the R*Tree's) would otherwise spend hours
--- on FUZZ_ITERS=10000, past the 1200 seconds a test may run and the
--- hour the job may: the first 64 inputs and as many more as fit are
--- drawn, and the run says how many.
local property_seconds <const> = "120"
--- Seconds after which no property starts (COSMIC_TEST_DEADLINE): a whole run took 52 min.
local deadline_seconds <const> = "3600"
--- When the run is ended whatever it does. fuzz.yml's job has 90 min, of which the build takes 6 to 18.
local limit_ns <const> = Clock.minutes(70)
--- What the run then has to end its workers and say what failed until there.
local grace_ns <const> = Clock.minutes(1)

--- Up to `limit` of `from`, a line each.
local function joined(from: {string}, limit: integer): string
  local out: mut {string} = {}
  for i, line in ipairs(from) do
    if i > limit then break end
    out[#out + 1] = line .. "\n"
  end
  return table.concat(out)
end

--- How many bytes of the line being read [`each_line`] has kept.
local record Taken
  mut length: integer
end

--- Calls `each` with every line `next_chunk` returns, as grep reads them
--- (a last line without a newline is a line too), each cut to
--- bytes (`limit`, `cut` by default) so that a line of any length takes
--- no more than that. Stops when `next_chunk` returns "" or `each`
--- returns true.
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

--- The summary's first lines, before the run.
function Fuzz.header(seed: string, iters: string): string
  return "FUZZ_SEED=" .. seed .. " FUZZ_ITERS=" .. iters .. "\n\n" ..
    "A failure's report names the FUZZ_CASE that checks its input again," ..
    " and its iteration under this seed.\n"
end

--- What a failed run's summary adds, from its output, read a chunk at a
--- time from `next_chunk` until it returns "": every failing test's
--- line first, then the reports beneath them, bounded.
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

--- The chunks of the file `path` holds, as [`Fuzz.failure`] reads them,
--- until the end, and a function that closes it.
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

--- The line that ends a test that ran slow
--- (internal/build/test.tl's `slow_ns`), as `cosmic test` says it.
local slow_prefix <const> = "test: slow: "
local stopped_prefix <const> = "test: fuzz: "
local slow_lines <const> = 60
local running_prefix <const> = "test: running "
--- The longest a line is read here: one that names what stopped drawing is long.
local scan_cut <const> = 1000

--- The slow tests' lines, the one that names what stopped drawing and the last that said
--- how far the run was, of the output that
--- `next_chunk` returns a chunk at a time until it returns "".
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

--- What a summary adds for the tests that ran long, or nothing when none did.
function Fuzz.slow_summary(scanned: Fuzz.Scanned): string
  local out = ""
  local stopped = scanned.stopped
  if stopped ~= nil then
    out = "\nProperties that stopped drawing inputs at FUZZ_SECONDS, each having drawn fewer than" ..
      " asked:\n\n~~~~\n" .. stopped .. "\n~~~~\n"
  end
  if #scanned.slow == 0 then return out end
  return out .. "\nTests that ran five minutes or more, each said as it ended:\n\n~~~~\n" ..
    joined(scanned.slow, slow_lines) .. "~~~~\n"
end

--- What `use` makes of the chunks of the file at `path`, which is closed however that ends.
local function reading(path: string, use: function(Next))
  local next_chunk, close = chunks(path)
  local called, raised = pcall(use, next_chunk)
  close()
  if not called then error(raised, 0) end
end

--- Fuzzes the properties of `r.selectors`, or every one `r.root` holds, on its checked core, writing
--- the output to `$temp/fuzz.out`, then to `r.log`, and returns the
--- status: 124 where the run was ended at its limit.
function Fuzz.execute(r: Fuzz.Run): integer
  local seed, iters = r.env["FUZZ_SEED"] or "", r.env["FUZZ_ITERS"] or ""
  r.summarize(Fuzz.header(seed, iters))
  -- A failing test's directory is left under TMPDIR, holding the
  -- shrunk input it kept (internal/build/test.tl's sweep).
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
  -- A deep run checks each fuzz property of the tree (each `fuzz_*` function) at the job's FUZZ_ITERS, whatever
  -- verdict stands for it.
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
    r.summarize("\nEnded at its limit of " .. tostring(limit_ns // Clock.minutes(1)) .. " min. How far it was:\n\n~~~~\n" .. running .. "\n~~~~\n")
  end
  reading(out, function(next_chunk: Next) r.summarize(Fuzz.failure(next_chunk, seed)) end)
  return if result.timed_out then 124 else Child.shell_status(result) end
end

--- `driver.tl fuzz [selector...]`: the run, from the checkout GITHUB_WORKSPACE names,
--- with RUNNER_TEMP's scratch, and this process's environment.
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
