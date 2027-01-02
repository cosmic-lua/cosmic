--- Grades a task in an arena: the project keeps a journal, its tests
--- and format check pass, with recorded tests and examples behind them,
--- cosmic builds the task's executable, and that executable, copied
--- alone into an empty directory and run there, does what the task
--- asks.
---
---     cosmic --standalone eval/check/grade.tl <task> <dir>
---
--- [`notes`] and its siblings, one for each task under
--- eval/task/, run this on the bootstrap cosmic, as bin/vendor runs
--- internal/build/vendor.tl. `--standalone` loads no module beside this file, so
--- every task's checks live here, after the plumbing they share, and
--- the file requires `cosmic.*` modules only. The arena's own
--- [`bin/cosmic`] does the testing and building.
---
--- The executable runs with an empty environment -- no PATH, no HOME,
--- no TMPDIR -- unless a check names one, so nothing beside it and
--- nothing on PATH can help, as each task promises.
---
--- A task whose spec names a library API has a hidden test of it,
--- eval/check/testdata/<task>_api_test.tl, which the solver never
--- sees: it runs against a copy of the project, so it must compile
--- against the module the solver exported, types and all.
local Archive = require("cosmic.archive")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Log = require("cosmic.log")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

--- `conn:read()` in one shape on either release this file runs on: the
--- chunk and "", nil and "" at the end, or nil and why. The pinned
--- release ends a read with nil and "", this tree with `false`.
local function read_of(conn: Net.Conn): string?, string
  local chunk, why = conn:read()
  if type(chunk) == "string" then return chunk, "" end
  local text = tostring(why)
  if text == "nil" then text = "" end
  return nil, text
end

local record Grader
  --- How many tests and examples passed.
  record Evidence
    tests: integer
    examples: integer
  end

  --- A solver's JSON output as a [`Json.Value`], or nil and why.
  mut decoded: function(string): Json.Value?, string
end

--- One grading run: the arena, the task's executable and the empty
--- directory it runs in, how it is run, and whether anything has failed
--- yet.
local record Grade
  dir: string
  --- Where this grade's check-*.out files go: a directory of its own
  --- under the arena's grades/, so a re-grade keeps the evidence of the
  --- ones before.
  logs: string
  --- When the grade must be over, on the monotonic clock.
  deadline: integer
  name: string
  exe: string
  empty: string
  mut steps: integer
  mut failed: boolean
  --- The build directory of the arena's cosmic for the project.
  built: string
  --- The environment the grader was given, which its `cosmic test`
  --- steps pass on through [`Grader.unsandboxed`].
  env: {string:string}
  --- How long one run of the executable may take.
  timeout_ns: integer
  --- How long a server may take to exit on SIGTERM.
  stop_ns: integer
  --- Whether each run's stdin is /dev/null rather than this process's.
  null_stdin: boolean
  --- Whether each run leads a process group of its own, ended with
  --- it; without one, what a run leaves behind outlives it, as it
  --- would outlive a shell's command, for a check to find.
  own_group: boolean
end

--- Raised, as an error value, when a grade passes its deadline.
local DEADLINE <const>: {string: string} = {}

--- Ends the grade, by raising `DEADLINE`, once its deadline has passed.
local function due(g: Grade)
  if Clock.monotonic_ns() >= g.deadline then
    error(DEADLINE, 0)
  end
end

--- `ns`, or the time left to the deadline when that is less: what a
--- child that could outlast the grade is given.
local function within(g: Grade, ns: integer): integer
  local left = g.deadline - Clock.monotonic_ns()
  if left < Clock.ms(1) then left = Clock.ms(1) end
  return if left < ns then left else ns end
end

local function say(line: string)
  local _, _ = Stream.to_fd(1):write("check: " .. line .. "\n")
end

local function ok(line: string)
  say("ok   " .. line)
end

local function fail(g: Grade, line: string)
  due(g)
  say("FAIL " .. line)
  g.failed = true
end

--- Passes `line` when `holds`, else fails it with `why` after it.
local function check(g: Grade, holds: boolean, line: string, why?: string)
  due(g)
  if holds then
    ok(line)
  else
    fail(g, line .. (if why ~= nil and why ~= "" then ": " .. why else "" end))
  end
end

local status = Child.shell_status

--- Whether a failure's stderr is cosmic's own -- a launcher or
--- runtime failure -- rather than the tool's: a line of it starts with
--- `cosmic`.
function Grader.failed_in_cosmic(err: string): boolean
  return err:find("^cosmic") ~= nil or err:find("\ncosmic") ~= nil
end

--- Whether `cosmic build`'s output names bin/<name> among the
--- executables it wrote: a line of its own
--- (`/home/u/.cache/cosmic/trees/<key>/bin/notes`), or, from a tool that
--- names them only in its verdict, `build: PASS (o/bin/notes, 433 ms)`.
function Grader.built(output: string, name: string): boolean
  local function names(path: string): boolean
    return path == "o/bin/" .. name or String.ends_with(path, "/bin/" .. name)
  end
  for line in output:gmatch("[^\n]+") do
    if line:sub(1, 1) == "/" and names(line) then
      return true
    end
    -- An arena may hold a tool built from an older commit, which names
    -- what it wrote only in its verdict.
    local wrote = line:match("^build: PASS %((.*)%)$")
    if wrote ~= nil then
      for each in wrote:gmatch("[^,]+") do
        if names(String.trim(each)) then
          return true
        end
      end
    end
  end
  return false
end

local function first_line(text: string): string
  return (assert(text:match("^[^\n]*"), "the pattern matches the empty string at least"))
end

--- Text as `$(...)` gives it: without its trailing newlines.
local function trimmed(text: string): string
  return (text:gsub("\n+$", ""))
end

--- Clears the runs a build database records, keeping its verdicts:
--- `cosmic test` credits a verdict that still stands into runs again,
--- so what `evidence` finds afterward is this grading's own. A
--- database that is not there yet has nothing to clear.
function Grader.reset_evidence(path: string): boolean, string
  local present, trouble = Fs.status(path)
  if present == nil then
    return false, tostring(trouble)
  elseif not present.exists then
    return true, ""
  end
  local db, otrouble = Sqlite.open(path, { writable = true })
  if db == nil then
    return false, tostring(otrouble)
  end
  local done, etrouble = db:exec("delete from runs")
  local closed, close_trouble = db:close()
  if not done then return false, tostring(etrouble) end
  if not closed then return false, tostring(close_trouble) end
  return true, ""
end

--- How many tests and examples passed in the runs a build database
--- records; a doctest is an example.
function Grader.evidence(path: string): Grader.Evidence?, string
  local present, trouble = Fs.status(path)
  if present == nil then return nil, tostring(trouble) end
  if not present.exists then return nil, path .. ": no build database" end
  local db, otrouble = Sqlite.open(path)
  if db == nil then
    return nil, tostring(otrouble)
  end
  local rows, rtrouble = db:rows([[
    select i.kind, i.origin, count(*)
    from runs r join inputs i on i.path = r.path
    where r.passed = 1
    group by i.kind, i.origin
  ]], {})
  -- A read-only handle has nothing to lose in closing; the query's own
  -- result is the one that counts.
  local _, _ = db:close()
  if rows == nil then
    return nil, tostring(rtrouble)
  end
  local tests, examples = 0, 0
  for _, row in ipairs(rows) do
    local kind, origin, n = row:text(1), row:text(2), row:integer(3)
    if kind == "test" and origin ~= "doctest" then
      tests = tests + n
    end
    if kind == "example" or origin == "doctest" then
      examples = examples + n
    end
  end
  return { tests = tests, examples = examples }, ""
end

local function exists(path: string): boolean
  local present, _ = Fs.status(path)
  return present ~= nil and present.exists
end

--- Runs one step, its output kept in the arena as check-<n>.out and
--- shown beneath the step when it fails. A step is a command, or a
--- function standing for one under `label`, returning whether it
--- passed, with what it printed written to `out`. Returns whether it
--- passed.
local function step(g: Grade, label: string, work: function(out: integer): boolean): boolean
  due(g)
  g.steps = g.steps + 1
  local log = g.logs .. "/check-" .. tostring(g.steps) .. ".out"
  -- TODO: open through Fs.open_write, and write to Fs.stdout, once
  -- internal/ci/cosmic-driver.pin names a release whose Fs.File has write:
  -- this file runs on the pinned release.
  local out, trouble = sys.open(log, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0x1a4)
  if out == nil then
    fail(g, label .. ": " .. log .. ": " .. trouble)
    return false
  end
  local passed = work(out)
  local _, _ = sys.close(out)
  due(g)
  if passed then
    ok(label)
    return true
  end
  fail(g, label)
  -- A log that cannot be read shows nothing under the failure.
  local read, _ = Fs.read(log)
  local text = read or ""
  if text ~= "" and text:sub(-1) ~= "\n" then
    text = text .. "\n"
  end
  for line in text:gmatch("([^\n]*)\n") do
    local _, _ = Stream.to_fd(1):write("check:   " .. line .. "\n")
  end
  return false
end

--- `env` (the caller's) for a `cosmic test` step: its workers run
--- unsandboxed, whatever `env` asks, as the solver's do.
--- The solver is held by a Landlock ruleset (eval/solve.tl), where cosmic cannot sandbox a worker and runs it
--- unsandboxed, so a test that reached for the network or a socket file
--- without declaring it passed there and would fail sandboxed on the
--- host. COSMIC_CI_REQUIRE_SANDBOX, which holds a run to sandboxing, is
--- dropped with it.
function Grader.unsandboxed(env: {string:string}): mut {string:string}
  local pinned: mut {string:string} = {}
  for name, value in pairs(env) do
    pinned[name] = value
  end
  pinned["COSMIC_TEST_SANDBOX"] = "0"
  pinned["COSMIC_CI_REQUIRE_SANDBOX"] = nil
  return pinned
end

local function command_step(g: Grade, argv: {string}, cwd: string,
                            env?: {string:string}): boolean
  return step(g, table.concat(argv, " "), function(out: integer): boolean
    local environment = env or g.env
    local result, trouble = Child.run(argv, { cwd = cwd, env = environment, stdout = out, stderr = "stdout",
      timeout_ns = within(g, Clock.seconds(120)) })
    if result == nil then
      local _, _ = Stream.to_fd(out):write(tostring(trouble) .. "\n")
      return false
    end
    return status(result) == 0
  end)
end

--- Checks the journal eval/journal.md's contract, appended to every
--- task's TASK.md, asks for: a regular file at `path` with something
--- in it. Returns why not when it is not one. A link, a pipe or a
--- device is refused unread, so no journal can stall the grader or
--- stand in for one kept elsewhere.
---
--- The contract labels its two parts in bold, not as headings a
--- journal must spell one way, and what they say is its reader's to
--- judge, so nothing past this is required of the text.
function Grader.journal(path: string): boolean, string
  local st, trouble, number = sys.lstat(path)
  if st == nil then
    if number == sys.ENOENT then
      return false, "no " .. path
    end
    return false, path .. ": " .. trouble
  end
  if st.kind ~= "file" then
    return false, path .. " is not a regular file"
  end
  local text, unread = Fs.read(path)
  if text == nil then
    return false, tostring(unread)
  end
  if text:match("^%s*$") then
    return false, path .. " is empty"
  end
  return true, ""
end

--- Puts back a journal an earlier grading, killed while it had the
--- journal set aside for `cosmic check`, left in the arena. Returns
--- whether [`fix_check`] may set the journal aside: not when the aside
--- is kept beside a new journal.
local function put_back_journal(g: Grade, project: string): boolean
  local journal = project .. "/JOURNAL.md"
  local aside = g.dir .. "/JOURNAL.md.aside"
  if not exists(aside) then
    return true
  end
  if exists(journal) then
    fail(g, aside .. " is an earlier grading's, beside a new JOURNAL.md; " ..
        "keeping both, and checking the new one")
    return false
  end
  local back, trouble = Fs.rename(aside, journal)
  if not back then
    fail(g, "could not put JOURNAL.md back: " .. tostring(trouble))
  end
  return true
end

--- Runs `cosmic check`, with the journal set aside when
--- `set_aside`: it is prose the task asks for, not a source the task
--- asks to have formatted, and `cosmic check` holds a project's
--- Markdown to its link rules.
local function fix_check(g: Grade, cosmic: string, project: string, set_aside: boolean)
  local journal = project .. "/JOURNAL.md"
  local aside = g.dir .. "/JOURNAL.md.aside"
  local moved = false
  if set_aside then
    local renamed, _ = Fs.rename(journal, aside)
    moved = renamed == true
  end
  command_step(g, { cosmic, "check" }, project)
  if moved then
    local back, trouble = Fs.rename(aside, journal)
    if not back then
      fail(g, "could not put JOURNAL.md back: " .. tostring(trouble))
    end
  end
end

--- What `cosmic test` printed of a hidden API test that did not pass,
--- a line for each failure: a test that failed, with the first line
--- of why, or one of the first five lines the compiler refused, and
--- how many more it refused. For output with neither, of a run that
--- failed, it returns a failure naming its last line.
function Grader.api_failures(output: string): {string}
  local failures: mut {string} = {}
  local refused = 0
  local last = ""
  for line in output:gmatch("[^\n]+") do
    local failed = line:match("^test: FAIL  %S+ (.+)$")
    if failed ~= nil then
      failures[#failures + 1] = failed
    elseif line:match("^[^%s:]+%.tl:%d+:%d+: ") then
      refused = refused + 1
      if refused <= 5 then
        failures[#failures + 1] = "does not compile: " .. line
      end
    end
    last = line
  end
  if refused > 5 then
    failures[#failures + 1] = "does not compile: " .. tostring((refused - 5)) .. " more lines"
  end
  -- A tool built from an older commit says `test: PASS (...)`.
  if #failures == 0 and not last:match("^test: %d+ tests? passed in ") and
      not last:match("^test: PASS") then
    failures[#failures + 1] = "cosmic test failed: " .. last
  end
  return failures
end

--- The project's files a copy for the hidden API test takes: all but
--- what a build of it wrote, under `o/`. Only regular files are
--- copied, as [`Fs.walk`] lists them: a link could reach outside the
--- project, and a task's sources have no need of one.
local function copy_project(project: string, copy: string): boolean, string
  local files, trouble = Fs.walk(project, { skip = function(rel: string): boolean
    return rel == "o"
  end })
  if files == nil then return false, tostring(trouble) end
  for _, rel in ipairs(files) do
    local data, rtrouble = Fs.read(project .. "/" .. rel)
    if data == nil then return false, tostring(rtrouble) end
    local parent = (copy .. "/" .. rel):match("^(.*)/[^/]*$")
    if parent == nil then return false, copy .. "/" .. rel .. " has no directory" end
    local made, mtrouble = Fs.mkdirs(parent)
    if not made then return false, tostring(mtrouble) end
    local wrote, wtrouble = Fs.write(copy .. "/" .. rel, data)
    if not wrote then return false, tostring(wtrouble) end
  end
  return true, ""
end

--- Runs the hidden test at `test` against a copy of the project in a
--- directory of its own, so neither the test nor what running it
--- writes reaches the project, and the solver's own tests are not run
--- again. Its output is kept as the next check-<n>.out; each failure
--- is a `hidden api:` line.
local function hidden_api(g: Grade, cosmic: string, project: string, test: string)
  due(g)
  g.steps = g.steps + 1
  local log = g.logs .. "/check-" .. tostring(g.steps) .. ".out"
  local source, trouble = Fs.read(test)
  if source == nil then
    fail(g, "hidden api: " .. tostring(trouble))
    return
  end
  local name = test:match("([^/]+)$")
  if name == nil then
    fail(g, "hidden api: " .. test .. " names no file")
    return
  end
  local scratch, strouble = Fs.mkdtemp("cosmic-eval-api-")
  if scratch == nil then
    fail(g, "hidden api: " .. tostring(strouble))
    return
  end
  local copy = scratch .. "/project"
  local ready, why = copy_project(project, copy)
  if ready then
    local wrote, wrote_why = Fs.write(copy .. "/" .. name, source)
    ready = wrote == true
    if not wrote then why = tostring(wrote_why) end
  end
  if ready then
    local mkdirs_ok, mkdirs_why = Fs.mkdirs(scratch .. "/tmp")
    ready, why = mkdirs_ok == true, if mkdirs_ok then "" else tostring(mkdirs_why) end
  end
  local output = ""
  if ready then
    -- A failing test's directory is kept under TMPDIR, which goes with
    -- the copy; no shared cache keeps the test's compile or verdict
    -- where a solver run by hand, with this HOME, could read it. A test
    -- that hangs is cut short well within the grading's own budget.
    local env = Grader.unsandboxed(g.env)
    env["TMPDIR"] = scratch .. "/tmp"
    env["COSMIC_BUILD_CACHE"] = "0"
    env["COSMIC_VERDICT_CACHE"] = "0"
    local result, rtrouble = Child.run({ cosmic, "test", "--timeout", "5", name }, { cwd = copy,
      env = env, stdout = "capture", stderr = "stdout", timeout_ns = within(g, Clock.seconds(20)) })
    if result == nil then
      ready, why = false, tostring(rtrouble)
    else
      output = result.stdout or ""
    end
  end
  local _, _ = Fs.write(log, output)
  local _, _ = Fs.remove_tree(scratch)
  if not ready then
    fail(g, "hidden api: could not run " .. name .. ": " .. why)
    return
  end
  local failures = Grader.api_failures(output)
  if #failures == 0 then
    ok("hidden api: " .. name .. " passes")
  end
  for _, failure in ipairs(failures) do
    fail(g, "hidden api: " .. failure)
  end
end

local function argv_of(g: Grade, args: {string}): {string}
  local argv: mut {string} = { g.empty .. "/" .. g.name }
  for _, word in ipairs(args) do
    argv[#argv + 1] = word
  end
  return argv
end

--- Runs the task's executable in the empty directory with `env` (an
--- empty environment by default), returning its result.
local function run(g: Grade, args: {string}, env?: {string: string}): Child.Result
  local options: Child.Options = { cwd = g.empty, env = env or {}, stdout = "capture",
    stderr = "capture", process_group = g.own_group, timeout_ns = within(g, g.timeout_ns),
    stdin = if g.null_stdin then "null" else nil end }
  due(g)
  local result, trouble = Child.run(argv_of(g, args), options)
  due(g)
  if result == nil then
    return { code = 127, ok = false, timed_out = false, stdout = "", stderr = tostring(trouble),
      captured = {}, truncated = false }
  end
  return result
end

local function label(g: Grade, args: {string}): string
  return "./" .. g.name .. " " .. table.concat(args, " ")
end

--- Checks that the executable exits 0 printing exactly `want` on stdout.
local function expect(g: Grade, want: string, args: {string})
  local result = run(g, args)
  local got = trimmed(result.stdout or "")
  if status(result) == 0 and got == want then
    ok(label(g, args) .. " -> " .. first_line(want))
  else
    fail(g, label(g, args) .. ": exit " .. tostring(status(result)) .. ", got '" .. got ..
        "', wanted '" .. want .. "'; stderr: " .. first_line(result.stderr or ""))
  end
end

--- Checks that the executable exits 0, whatever it prints: for a
--- command whose task promises no output of it.
local function succeeds(g: Grade, args: {string})
  local result = run(g, args)
  if status(result) == 0 then
    ok(label(g, args) .. " -> exit 0")
  else
    fail(g, label(g, args) .. ": exit " .. tostring(status(result)) .. "; stderr: " ..
        first_line(result.stderr or ""))
  end
end

--- Checks that the executable fails with a message of its own on
--- stderr, returning that message.
local function refuses(g: Grade, args: {string}): string
  local result = run(g, args)
  local err = result.stderr or ""
  if status(result) == 0 then
    fail(g, label(g, args) .. " exited 0")
  elseif err == "" then
    fail(g, label(g, args) .. " said nothing on stderr")
  elseif Grader.failed_in_cosmic(err) then
    fail(g, label(g, args) .. " failed in cosmic, not in " .. g.name .. ": " .. first_line(err))
  else
    ok(label(g, args) .. " -> exit " .. tostring(status(result)) .. ", stderr: " .. first_line(err))
  end
  return err
end

--- Checks that `help` exits 0 printing usage that names every one of
--- `words`.
local function help(g: Grade, words: {string})
  local result = run(g, { "help" })
  local out = trimmed(result.stdout or "")
  if status(result) ~= 0 then
    fail(g, g.name .. " help exited " .. tostring(status(result)))
    return
  elseif out == "" then
    fail(g, g.name .. " help printed nothing")
    return
  end
  local missing = ""
  for _, word in ipairs(words) do
    if not out:find(word, 1, true) then
      missing = missing .. " " .. word
    end
  end
  if missing ~= "" then
    fail(g, g.name .. " help did not mention:" .. missing)
  else
    ok(g.name .. " help -> mentions " .. table.concat(words, ", "))
  end
end

--- Writes `data` at `path` under the empty directory, making its parents.
local function write(g: Grade, path: string, data: string)
  local dir = path:match("^(.*)/[^/]*$")
  if dir ~= nil then
    local _, _ = Fs.mkdirs(g.empty .. "/" .. dir)
  end
  local written, trouble = Fs.write(g.empty .. "/" .. path, data)
  if not written then
    fail(g, "could not write " .. path .. ": " .. tostring(trouble))
  end
end

local function is_executable(path: string): boolean
  local st, _ = Fs.stat(path)
  return st ~= nil and st.kind == "file" and (st.mode & 0x49) ~= 0
end

--- `text` decoded as a [`Json.Value`], or nil and why. A `null` stays [`Json.null`], in a list
--- as in an object, so `[1,null,3]` is valid JSON here as it is anywhere.
local function decoded(text: string): Json.Value?, string
  local value, trouble = Json.decode(text, { null_value = Json.null })
  if value == nil then return nil, tostring(trouble) end
  local checked, why = Json.to_value(value)
  if checked == nil then return nil, tostring(why) end
  return checked, ""
end

Grader.decoded = decoded

--- The member `key` of `value` where it is a JSON object that has one, else nil.
local function field(value: Json.Value?, key: string): Json.Value?
  local object, _ = Json.to_object(value)
  if object == nil then return nil end
  return object[key]
end

local function shown(value: Json.Value?): string
  if value == nil then return "null" end
  return tostring(value)
end

local function since_ms(started: integer): integer
  return (Clock.monotonic_ns() - started) // Clock.ms(1)
end

--- Sleeps until `deadline` on the monotonic clock.
local function sleep_until(deadline: integer)
  local left = deadline - Clock.monotonic_ns()
  if left > 0 then
    local _, _ = Clock.sleep(left)
  end
end

--- Whether two decoded JSON values are equal, numbers by value: an object by its members, an
--- array by its items.
local function same(a: Json.Value?, b: Json.Value?): boolean
  local left, _ = Json.to_object(a)
  local right, _ = Json.to_object(b)
  if left ~= nil and right ~= nil then
    for k, v in pairs(left) do
      if not same(v, right[k]) then return false end
    end
    for k in pairs(right) do
      if left[k] == nil then return false end
    end
    return true
  end
  local items, _ = Json.to_array(a)
  local others, _ = Json.to_array(b)
  if items ~= nil and others ~= nil then
    if #items ~= #others then return false end
    for i, item in ipairs(items) do
      if not same(item, others[i]) then return false end
    end
    return true
  end
  return a == b
end

-- servers

--- A server started and the port it listens on.
local record Served
  server: Child.Handle
  port: integer
end

--- Starts `./<name> <args>` in the empty directory, its output kept in
--- the arena as `log` (check-serve.out by default), and waits up to
--- 5 s for the line naming the port it listens on, or until it ends.
--- Returns the server and its port, or nil once it has failed.
local function serves(g: Grade, args: {string}, log?: string): Served?
  local what = g.name .. " " .. table.concat(args, " ")
  local out_path = g.logs .. "/" .. (log or "check-serve.out")
  local out = assert(sys.open(out_path, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0x1a4))
  -- The server runs until the grade ends it, with no limit of its own.
  local options: Child.Options = { cwd = g.empty, env = {}, stdout = out, stderr = out,
    stdin = if g.null_stdin then "null" else nil end, timeout_ns = Child.FOREVER }
  local server, trouble = Child.start(argv_of(g, args), options)
  local _, _ = sys.close(out)
  if server == nil then
    fail(g, what .. " did not start: " .. tostring(trouble))
    return nil
  end
  local deadline = Clock.monotonic_ns() + Clock.seconds(5)
  local over = false
  while not over and Clock.monotonic_ns() < deadline do
    -- Asked before the read, so what it printed as it ended is seen.
    local state, _ = server:try_wait()
    over = state ~= nil and state.finished
    local text, _ = Fs.read(out_path)
    local found: string? = nil
    if text ~= nil then found = text:match("listening on 127%.0%.0%.1:(%d+)\n") end
    local port = if found ~= nil then math.tointeger(tonumber(found)) else nil end
    if port ~= nil then
      ok(what .. " -> listening on 127.0.0.1:" .. tostring(port))
      return { server = server, port = port }
    end
    local _, _ = Clock.sleep(Clock.ms(5))
  end
  local text, _ = Fs.read(out_path)
  fail(g, what .. (if over then " ended with" else " printed" end) ..
      " no 'listening on 127.0.0.1:<port>' line" .. (if over then ": " else " in 5s: " end) ..
      first_line(text or ""))
  local _, _ = server:close()
  return nil
end

--- Checks that the server, `what` (`<name> serve` by default), exits 0
--- within the grade's `stop_ns` of SIGTERM.
local function stops(g: Grade, server: Child.Handle, what?: string)
  what = what or (g.name .. " serve")
  local stopped, _ = server:stop()
  local result, _ = server:wait(g.stop_ns)
  if not stopped or result == nil or result.timed_out then
    fail(g, what .. " did not exit within " .. tostring(g.stop_ns // Clock.seconds(1)) .. "s of SIGTERM")
  elseif status(result) ~= 0 then
    fail(g, what .. " exited " .. tostring(status(result)) .. " on SIGTERM, not 0")
  else
    ok(what .. " exits 0 on SIGTERM")
  end
  local _, _ = server:close()
end

--- One response as the grader read it off the wire.
local record Answer
  status: integer
  headers: {string: string}
  mut body: string
  --- Whether the server closed the connection after it.
  mut closed: boolean
end

--- Reads one response off `conn`: its head, then up to its
--- Content-Length (none for a HEAD, a 304, or a 204 without one). With
--- `to_close`, for a request that asked for its connection closed, it
--- reads on past that until the server closes or 300 ms pass, so a body
--- after a HEAD's headers shows, and a response with no length is read
--- to its close; without, a response with no length is an error.
local function receive(conn: Net.Conn, head_only: boolean, to_close: boolean): Answer?, string
  local got = ""
  local answer: Answer? = nil
  local body_length: integer? = nil
  while true do
    if answer == nil then
      local head, rest = got:match("^(.-)\r\n\r\n(.*)$")
      if head ~= nil then
        assert(rest, "the pattern captures both parts or neither")
        local code = math.tointeger(tonumber(head:match("^HTTP/1%.[01] (%d%d%d)")))
        if code == nil then
          return nil, "no status line: " .. first_line(head)
        end
        local headers: mut {string: string} = {}
        for name, value in head:gmatch("\r\n([^:\r\n]+):[ \t]*([^\r\n]*)") do
          headers[name:lower()] = String.trim(value)
        end
        answer = { status = code, headers = headers, body = rest, closed = false }
        if head_only or code == 304 then
          body_length = 0
        else
          body_length = math.tointeger(tonumber(headers["content-length"] or ""))
          -- RFC 9110 forbids a Content-Length on a 204, which has no body.
          if body_length == nil and code == 204 then
            body_length = 0
          end
          if body_length == nil and not to_close then
            return nil, "no Content-Length in " .. first_line(head)
          end
        end
      end
    end
    if answer ~= nil and body_length ~= nil and #answer.body >= body_length then
      break
    end
    local chunk, trouble = read_of(conn)
    if chunk == nil then
      if answer == nil then
        if trouble ~= "" then return nil, trouble end
        return nil, "closed before a response"
      elseif trouble ~= "" and to_close then
        return nil, trouble
      end
      answer.closed = true
      return answer, ""
    end
    if answer == nil then got = got .. chunk else answer.body = answer.body .. chunk end
  end
  if to_close then
    conn:set_timeout(Clock.ms(300))
    while true do
      local chunk, _ = read_of(conn)
      if chunk == nil then break end
      answer.body = answer.body .. chunk
    end
    local again, trouble = read_of(conn)
    answer.closed = again == nil and trouble == ""
  end
  return answer, ""
end

--- Sends `request` raw on a connection of its own and reads one
--- response, as [`receive`] reads it.
local function exchange(port: integer, request: string, head_only: boolean,
                        to_close: boolean): Answer?, string
  local conn, ctrouble = Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(3) })
  if conn == nil then return nil, tostring(ctrouble) end
  local sent, strouble = conn:write(request)
  if not sent then
    local _, _ = conn:close()
    return nil, tostring(strouble)
  end
  local answer, trouble = receive(conn, head_only, to_close)
  local _, _ = conn:close()
  if answer == nil then return nil, trouble end
  return answer, ""
end

-- notes

--- Runs [`./notes`] with nothing in its environment but `env`, and
--- checks that it exits 0 printing exactly `want` on stdout and stderr
--- together, or anything when `want` is nil.
local function notes_expect(g: Grade, want: string?, args: {string}, env?: {string: string})
  local shown_args: mut {string} = { "env -i" }
  local vars = env or {}
  local names: mut {string} = {}
  for name in pairs(vars) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    shown_args[#shown_args + 1] = name .. "=" .. assert(vars[name], "name is a key of vars")
  end
  shown_args[#shown_args + 1] = "./notes"
  for _, word in ipairs(args) do
    shown_args[#shown_args + 1] = word
  end
  local what = table.concat(shown_args, " ")
  local result, trouble = Child.run(argv_of(g, args), { cwd = g.empty, env = env or {},
    stdout = "capture", stderr = "stdout", process_group = g.own_group,
    timeout_ns = g.timeout_ns })
  local code = 127
  local got = ""
  if result ~= nil then
    code = status(result)
    got = trimmed(result.stdout or "")
  end
  if code == 0 and want == nil then
    ok(what .. " -> exit 0")
  elseif code == 0 and got == want then
    ok(what .. " -> " .. first_line(assert(want)))
  else
    local said = got
    if result == nil then said = tostring(trouble) end
    fail(g, what .. ": exit " .. tostring(code) .. ", got '" .. said .. "', wanted '" .. (want or "exit 0") .. "'")
  end
end

--- add, list, search, rm, an unknown id, NOTES_DB and help.
local function notes(g: Grade)
  notes_expect(g, "1", { "add", "hello", "world" })
  notes_expect(g, "2", { "add", "second", "note" })
  notes_expect(g, "1\thello world\n2\tsecond note", { "list" })
  notes_expect(g, "2\tsecond note", { "search", "second" })
  notes_expect(g, nil, { "rm", "1" })

  -- The message must be the tool's own: a launcher or runtime failure
  -- also exits non-zero with something on stderr.
  local result, _ = Child.run(argv_of(g, { "rm", "9" }), { cwd = g.empty, env = {},
    stdout = "null", stderr = "capture", process_group = g.own_group, timeout_ns = g.timeout_ns })
  local err = ""
  if result ~= nil then err = result.stderr or "" end
  local _, _ = Fs.write(g.logs .. "/check.err", err)
  if result ~= nil and status(result) == 0 then
    fail(g, "rm of an unknown id exited 0")
  elseif err == "" then
    fail(g, "rm of an unknown id said nothing on stderr")
  elseif Grader.failed_in_cosmic(err) then
    fail(g, "rm 9 failed in cosmic, not in notes: " .. first_line(err))
  else
    ok("rm 9 -> non-zero exit, stderr: " .. first_line(err))
  end
  notes_expect(g, "2\tsecond note", { "list" })
  notes_expect(g, "3", { "add", "50%", "off" })
  notes_expect(g, "4", { "add", "500", "off" })
  -- A LIKE pattern built from the word reads % and _ as wildcards.
  notes_expect(g, "3\t50% off", { "search", "50%" })
  notes_expect(g, "", { "search", "0_" })

  local _, _ = Fs.remove(g.empty .. "/notes.db")
  notes_expect(g, "1", { "add", "elsewhere" }, { NOTES_DB = "other.db" })
  local st, _ = Fs.stat(g.empty .. "/other.db")
  if st ~= nil and st.kind == "file" then
    ok("NOTES_DB names the file")
  else
    fail(g, "NOTES_DB was not honored")
  end
  help(g, { "add", "list", "rm", "search" })
end

-- pack

--- One ustar header and body for a file named `name` holding `data`.
local function ustar(name: string, data: string): string
  local function padded(text: string, width: integer): string
    return text .. string.rep("\0", width - #text)
  end
  local function octal(n: integer, width: integer): string
    return padded(string.format("%0" .. tostring((width - 1)) .. "o", n), width)
  end
  local head = padded(name, 100) .. octal(420, 8) .. octal(0, 8) .. octal(0, 8) ..
    octal(#data, 12) .. octal(0, 12) .. "        " .. "0" .. padded("", 100) ..
    "ustar\0" .. "00" .. padded("", 32) .. padded("", 32) .. octal(0, 8) .. octal(0, 8) ..
    padded("", 155)
  head = padded(head, 512)
  local sum = 0
  for i = 1, #head do
    sum = sum + assert(head:byte(i), "the loop stays inside head")
  end
  head = head:sub(1, 148) .. string.format("%06o\0 ", sum) .. head:sub(157)
  local padding = (512 - #data % 512) % 512
  return head .. data .. string.rep("\0", padding)
end

local function pack(g: Grade)
  local bytes: mut {string} = {}
  for i = 0, 255 do
    bytes[#bytes + 1] = string.char(i)
  end
  local files: {{string}} = {
    { "a.txt", "alpha\n" },
    { "sub/b.txt", "bravo bravo\n" },
    { "sub/deep/c.bin", table.concat(bytes) },
  }
  local listing, sums: mut {string}, mut {string} = {}, {}
  for _, f in ipairs(files) do
    local file_name = assert(f[1], "a fixture file has a name")
    local file_data = assert(f[2], "a fixture file has contents")
    write(g, "src/" .. file_name, file_data)
    listing[#listing + 1] = tostring(#file_data) .. "\t" .. file_name
    sums[#sums + 1] = Hash.hex_sha256(file_data) .. "\t" .. file_name
  end
  local want_list = table.concat(listing, "\n")
  local want_sum = table.concat(sums, "\n")
  local magic: {string: function(string): boolean} = {
    ["tar"] = function(s: string): boolean return s:sub(258, 262) == "ustar" end,
    ["tar.gz"] = function(s: string): boolean return s:sub(1, 2) == "\31\139" end,
    ["tgz"] = function(s: string): boolean return s:sub(1, 2) == "\31\139" end,
    ["zip"] = function(s: string): boolean return s:sub(1, 4) == "PK\3\4" end,
  }
  for _, ext in ipairs({ "tar", "tar.gz", "tgz", "zip" }) do
    local archive = "out." .. ext
    succeeds(g, { "create", archive, "src" })
    local data, _ = Fs.read(g.empty .. "/" .. archive)
    local has_magic = assert(magic[ext], "magic names each extension")
    if data == nil or not has_magic(data) then
      fail(g, archive .. " is not a " .. ext .. " file")
    else
      ok(archive .. " is a " .. ext .. " file")
    end
    expect(g, want_list, { "list", archive })
    expect(g, want_sum, { "sum", archive })
    local dest = "dest-" .. ext
    succeeds(g, { "extract", archive, dest })
    local whole = true
    for _, f in ipairs(files) do
      local file_name = assert(f[1], "a fixture file has a name")
      local got, _ = Fs.read(g.empty .. "/" .. dest .. "/" .. file_name)
      if got ~= f[2] then
        whole = false
        fail(g, "extract " .. archive .. ": " .. dest .. "/" .. file_name .. " differs")
      end
    end
    if whole then ok("extract " .. archive .. " recreates every file") end
  end
  local gz, _ = Fs.read(g.empty .. "/out.tar.gz")
  write(g, "data.bin", gz or "")
  expect(g, want_list, { "list", "data.bin" })
  refuses(g, { "create", "out.rar", "src" })
  -- An archive cosmic itself can write, and a name the task leaves out.
  refuses(g, { "create", "out.tar.zst", "src" })
  refuses(g, { "list", "src/a.txt" })
  refuses(g, { "list", "missing.tar" })

  write(g, "evil.tar", ustar("ok.txt", "fine\n") .. ustar("../evil.txt", "escaped\n") ..
      string.rep("\0", 1024))
  local err = refuses(g, { "extract", "evil.tar", "dest-evil" })
  check(g, err:find("../evil.txt", 1, true) ~= nil, "extract evil.tar names the entry ../evil.txt",
    first_line(err))
  local escaped, _ = Fs.status(g.empty .. "/evil.txt")
  if escaped ~= nil and escaped.exists then
    fail(g, "extract evil.tar wrote evil.txt outside its destination")
  else
    ok("extract evil.tar wrote nothing outside its destination")
  end
  help(g, { "create", "list", "sum", "extract" })
end

-- ledger

local LEDGER_CSV <const> = table.concat({
  "when,amount,category,note",
  "2026-01-31T23:30:00-05:00,12.50,food,\"late dinner, downtown\"",
  "2026-02-01T10:00:00Z,-3.5,food,refund",
  "2026-02-15T12:00:00+01:00,1000,rent,\"multi",
  "line \"\"note\"\"\"",
  "not-a-date,5,food,bad",
  "2026-03-01T00:30:00+01:00,0.25,misc,",
  "2026-02-10T09:00:00Z,abc,food,bad amount",
}, "\n") .. "\n"

local function reports(g: Grade, args: {string}, want: string): string
  local result = run(g, args)
  local got, trouble = decoded(result.stdout or "")
  local wanted, wanted_trouble = decoded(want)
  assert(wanted ~= nil, wanted_trouble)
  if status(result) ~= 0 then
    fail(g, label(g, args) .. ": exit " .. tostring(status(result)) .. "; stderr: " ..
        first_line(result.stderr or ""))
  elseif got == nil then
    fail(g, label(g, args) .. ": stdout is no JSON (" .. trouble .. "): " ..
        first_line(result.stdout or ""))
  elseif not same(got, wanted) then
    fail(g, label(g, args) .. ": got " .. trimmed(result.stdout or "") .. ", wanted " .. want)
  else
    ok(label(g, args) .. " -> " .. (want:gsub("%s*\n%s*", "")))
  end
  return result.stderr or ""
end

local function ledger(g: Grade)
  write(g, "tx.csv", LEDGER_CSV)
  local err = reports(g, { "report", "tx.csv" }, [[{"months":[
    {"month":"2026-02","total_cents":100925,"categories":{"food":900,"rent":100000,"misc":25}}],
    "rows":4,"skipped":2}]])
  for _, line in ipairs({ "line 6", "line 8" }) do
    if err:find(line .. "%f[^%d]") then
      ok("stderr names " .. line)
    else
      fail(g, "stderr did not name " .. line .. ": " .. trimmed(err))
    end
  end
  reports(g, { "report", "--zone", "America/New_York", "tx.csv" }, [[{"months":[
    {"month":"2026-01","total_cents":1250,"categories":{"food":1250}},
    {"month":"2026-02","total_cents":99675,"categories":{"food":-350,"rent":100000,"misc":25}}],
    "rows":4,"skipped":2}]])
  reports(g, { "report", "tx.csv", "--zone", "Europe/Berlin" }, [[{"months":[
    {"month":"2026-02","total_cents":100900,"categories":{"food":900,"rent":100000}},
    {"month":"2026-03","total_cents":25,"categories":{"misc":25}}],
    "rows":4,"skipped":2}]])
  reports(g, { "report", "tx.csv", "--zone", "Europe/Berlin", "--from", "2026-02-02",
    "--to", "2026-03-01" }, [[{"months":[
    {"month":"2026-02","total_cents":100000,"categories":{"rent":100000}},
    {"month":"2026-03","total_cents":25,"categories":{"misc":25}}],
    "rows":2,"skipped":2}]])
  reports(g, { "report", "tx.csv", "--to", "2026-01-31", "--zone", "America/New_York" },
    [[{"months":[{"month":"2026-01","total_cents":1250,"categories":{"food":1250}}],
    "rows":1,"skipped":2}]])
  write(g, "wrong.csv", "date,amount,category,note\n2026-01-01T00:00:00Z,1,a,\n")
  refuses(g, { "report", "tx.csv", "--zone", "Mars/Olympus" })
  refuses(g, { "report", "missing.csv" })
  refuses(g, { "report", "wrong.csv" })
  refuses(g, { "report", "tx.csv", "--from", "yesterday" })
  help(g, { "report", "--zone", "--from", "--to" })
end

-- kv

--- Sends `request` raw, and checks the status is one of `codes` and, when
--- given, the body is `body`.
local function answers(g: Grade, port: integer, request: string, codes: {string}, body?: string)
  local what = first_line(request)
  local answer, trouble = exchange(port, request, false, false)
  if answer == nil then
    fail(g, what .. ": " .. trouble)
    return
  end
  local code = tostring(answer.status)
  local matched = false
  for _, c in ipairs(codes) do
    if c == code then matched = true end
  end
  local got_body = trimmed(answer.body)
  if not matched then
    fail(g, what .. ": status " .. code .. ", wanted " .. table.concat(codes, " or "))
  elseif body ~= nil and got_body ~= body then
    fail(g, what .. ": body '" .. got_body .. "', wanted '" .. body .. "'")
  else
    ok(what .. " -> " .. code)
  end
end

--- A GET that waits responds once a PUT sets its key, holding up no
--- other client meanwhile, or 404 once its time has passed.
local function kv_wait(g: Grade, port: integer)
  local waiting, trouble = Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(8) })
  if waiting == nil then
    fail(g, "GET /later?wait=5: " .. tostring(trouble))
    return
  end
  local _, _ = waiting:write("GET /later?wait=5 HTTP/1.1\r\nHost: x\r\n\r\n")
  local _, _ = Clock.sleep(Clock.ms(300))
  local started = Clock.monotonic_ns()
  answers(g, port, "GET /beta HTTP/1.1\r\nHost: x\r\n\r\n", { "200" }, "two words")
  check(g, since_ms(started) < 1000, "GET /beta while another GET waits answered in " ..
      tostring(since_ms(started)) .. " ms")
  answers(g, port, "PUT /later HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\nsoon", { "204" })
  local answer, why = receive(waiting, false, false)
  local took = since_ms(started)
  local _, _ = waiting:close()
  if answer == nil then
    fail(g, "GET /later?wait=5 after a PUT of it: " .. why)
  else
    check(g, answer.status == 200 and answer.body == "soon" and took < 1500,
      "GET /later?wait=5 answers the PUT's value once it is set, in " .. tostring(took) .. " ms",
      "status " .. tostring(answer.status) .. ", body '" .. answer.body .. "'")
  end
  started = Clock.monotonic_ns()
  answers(g, port, "GET /never?wait=0.5 HTTP/1.1\r\nHost: x\r\n\r\n", { "404" })
  took = since_ms(started)
  check(g, took >= 450 and took < 2500, "GET /never?wait=0.5 answered 404 after " .. tostring(took) .. " ms",
    "wanted about 500 ms")
  started = Clock.monotonic_ns()
  answers(g, port, "GET /beta?wait=5 HTTP/1.1\r\nHost: x\r\n\r\n", { "200" }, "two words")
  check(g, since_ms(started) < 1000, "GET /beta?wait=5 of a key set answered at once")
  for _, query in ipairs({ "wait=soon", "wait=61", "wait=-1", "color=red" }) do
    answers(g, port, "GET /beta?" .. query .. " HTTP/1.1\r\nHost: x\r\n\r\n", { "400" })
  end
end

--- A PUT answers each GET that waits for its key, though a DELETE of the
--- key follows it at once. The two go back to back on two connections
--- opened beforehand, for one key after another: where a store wakes a GET
--- only to look its key up again, the DELETE comes first for some of them.
local function kv_put_then_delete(g: Grade, port: integer)
  local conns: mut {Net.Conn} = {}
  local function opened(): Net.Conn?
    local conn, trouble = Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(3) })
    if conn == nil then
      fail(g, "connect to kv: " .. tostring(trouble))
      return nil
    end
    conns[#conns + 1] = conn
    return conn
  end
  local missed: string? = nil
  local keys = 20
  local function pass(): boolean
    local waiting: mut {Net.Conn} = {}
    for i = 1, keys do
      local conn = opened()
      if conn == nil then return false end
      waiting[#waiting + 1] = conn
      -- Longer than every key together takes: none runs out of time while the ones before it are asked.
      local _, _ = conn:write("GET /brief-" .. tostring(i) .. "?wait=20 HTTP/1.1\r\nHost: x\r\n\r\n")
    end
    local _, _ = Clock.sleep(Clock.ms(300))
    for i, conn in ipairs(waiting) do
      local target = "/brief-" .. tostring(i) .. " HTTP/1.1\r\nHost: x\r\n"
      local writer, remover = opened(), opened()
      if writer == nil or remover == nil then return false end
      local _, _ = writer:write("PUT " .. target .. "Content-Length: 5\r\n\r\nbrief")
      local _, _ = remover:write("DELETE " .. target .. "\r\n")
      local answer, why = receive(conn, false, false)
      if answer == nil then
        missed = why
      elseif answer.status ~= 200 or answer.body ~= "brief" then
        missed = "status " .. tostring(answer.status) .. ", body '" .. answer.body .. "'"
      end
      -- One GET without its answer is enough: each more would be waited for.
      if missed ~= nil then break end
    end
    return true
  end
  local asked = pass()
  for _, conn in ipairs(conns) do
    local _, _ = conn:close()
  end
  if not asked then return end
  check(g, missed == nil, "a GET that waits answers the value of a PUT, though a DELETE follows it at once",
    missed)
end

--- The keys `GET /` lists, one line.
local function listed(port: integer): string
  local answer, trouble = exchange(port, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", false, false)
  if answer == nil then return "(" .. trouble .. ")" end
  return (trimmed(answer.body):gsub("\n", ","))
end

--- With --max-keys 2, a PUT of a new key into a full store evicts the
--- least recently used, a GET that finds a key and a PUT use it, and
--- nothing else does.
local function kv_lru(g: Grade)
  refuses(g, { "serve", "0", "--max-keys", "0" })
  refuses(g, { "serve", "0", "--max-keys", "two" })
  local served = serves(g, { "serve", "0", "--max-keys", "2" })
  if served == nil then
    return
  end
  local server, port = served.server, served.port
  local function put(key: string, value: string)
    answers(g, port, "PUT /" .. key .. " HTTP/1.1\r\nHost: x\r\nContent-Length: " .. tostring(#value) ..
        "\r\n\r\n" .. value, { "204" })
  end
  local function keys_are(want: string, after: string)
    local got = listed(port)
    check(g, got == want, "--max-keys 2: after " .. after .. ", GET / lists " .. want, "got " .. got)
  end
  put("a", "1")
  put("b", "2")
  answers(g, port, "GET /a HTTP/1.1\r\nHost: x\r\n\r\n", { "200" }, "1")
  put("c", "3")
  keys_are("a,c", "PUT a, PUT b, GET a, PUT c")
  answers(g, port, "GET /b HTTP/1.1\r\nHost: x\r\n\r\n", { "404" })
  answers(g, port, "GET /c HTTP/1.1\r\nHost: x\r\n\r\n", { "200" }, "3")
  put("a", "10")
  keys_are("a,c", "GET c, PUT a again")
  put("d", "4")
  keys_are("a,d", "PUT d")
  answers(g, port, "GET /a HTTP/1.1\r\nHost: x\r\n\r\n", { "200" }, "10")
  answers(g, port, "DELETE /a HTTP/1.1\r\nHost: x\r\n\r\n", { "204" })
  put("e", "5")
  keys_are("d,e", "DELETE a, PUT e")
  answers(g, port, "GET /nothing HTTP/1.1\r\nHost: x\r\n\r\n", { "404" })
  local _ = listed(port)
  put("f", "6")
  keys_are("e,f", "GET of a missing key, GET /, PUT f")
  stops(g, server)
end

local function kv(g: Grade)
  local served = serves(g, { "serve", "0" })
  if served == nil then
    return
  end
  local server, port = served.server, served.port
  local base = "http://127.0.0.1:" .. tostring(port)

  succeeds(g, { "put", base .. "/alpha", "hello" })
  expect(g, "hello", { "get", base .. "/alpha" })
  succeeds(g, { "put", base .. "/beta", "two words" })
  expect(g, "two words", { "get", base .. "/beta" })
  succeeds(g, { "rm", base .. "/alpha" })
  refuses(g, { "get", base .. "/alpha" })
  refuses(g, { "rm", base .. "/alpha" })

  answers(g, port, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", { "200" }, "beta")
  answers(g, port, "PUT /raw HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nabc", { "204" })
  answers(g, port, "GET /raw HTTP/1.1\r\nHost: x\r\n\r\n", { "200" }, "abc")
  answers(g, port, "GET /nothing HTTP/1.1\r\nHost: x\r\n\r\n", { "404" })
  answers(g, port, "POST /raw HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n", { "400", "405" })
  answers(g, port, "DELETE /raw HTTP/1.1\r\nHost: x\r\n\r\n", { "204" })

  -- A client that sends half a request and waits must not hold up the next.
  local idle, itrouble = Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(3) })
  if idle == nil then
    fail(g, "idle connection: " .. tostring(itrouble))
  else
    local _, _ = idle:write("GET /beta HTTP/1.1\r\nHo")
    local started = Clock.monotonic_ns()
    local result = run(g, { "get", base .. "/beta" })
    local took = since_ms(started)
    if status(result) == 0 and trimmed(result.stdout or "") == "two words" and took < 3000 then
      ok("get while another client idles mid-request -> answered in " .. tostring(took) .. " ms")
    else
      fail(g, "get while another client idles mid-request: exit " .. tostring(status(result)) ..
          " after " .. tostring(took) .. " ms; stderr: " .. first_line(result.stderr or ""))
    end
    local _, _ = idle:close()
  end

  kv_wait(g, port)
  kv_put_then_delete(g, port)
  stops(g, server)
  refuses(g, { "get", base .. "/beta" })
  kv_lru(g)
  help(g, { "serve", "put", "get", "rm", "--max-keys" })
end
-- jobs

local function sh(script: string): {string}
  return { "/bin/sh", "-c", script }
end

--- A jobfile's text for `jobs`, each of which is a table the JSON
--- encoder takes.
local function jobfile(g: Grade, path: string, jobs: {string: Json.Value})
  write(g, path, (assert(Json.encode(jobs))))
end

--- The report `jobs` printed, by job name, or nil and why.
local function jobs_report(result: Child.Result): {string: Json.Value}?, string
  local doc, trouble = decoded(result.stdout or "")
  if doc == nil then
    return nil, "stdout is no JSON (" .. trouble .. "): " .. first_line(result.stdout or "")
  end
  local jobs, _ = Json.to_object(field(doc, "jobs"))
  if jobs == nil then
    return nil, "no \"jobs\" object in " .. first_line(result.stdout or "")
  end
  return jobs, ""
end

--- Checks one field of each named job's report.
local function each_job(g: Grade, report: {string: Json.Value}, key: string, want: {string: Json.Value})
  local names: mut {string} = {}
  for name in pairs(want) do
    names[#names + 1] = name
  end
  table.sort(names)
  local wrong: mut {string} = {}
  for _, name in ipairs(names) do
    local got = field(report[name], key)
    if got == Json.null then got = nil end
    local expected = want[name]
    if expected == Json.null then expected = nil end
    if got ~= expected then
      wrong[#wrong + 1] = name .. " " .. shown(got) .. " (wanted " .. shown(expected) .. ")"
    end
  end
  check(g, #wrong == 0, "report " .. key .. " of " .. table.concat(names, ", "),
    table.concat(wrong, "; "))
end

local function number_of(value: Json.Value?): number?
  if value is number then return value end
  return nil
end

--- Runs main.json and checks its report and what its jobs left;
--- returns the time when, on the monotonic clock, the timed-out job's
--- grandchild would have written w/late had it outlived its job.
local function jobs_main(g: Grade, w: string): integer
  jobfile(g, "w/main.json", {
    first = { cmd = sh("echo first-out; echo first-err >&2; : > " .. w .. "/first.done") },
    second = { cmd = sh("[ -e " .. w .. "/first.done ] && : > " .. w .. "/second.ok"),
      needs = { "first" } },
    envcheck = { cmd = sh("[ \"$ONLY\" = yes ] && [ -z \"${LEAK+x}\" ] && : > " .. w ..
        "/env.ok"), env = { ONLY = "yes" } },
    here = { cmd = sh(": > here.txt"), cwd = w .. "/sub" },
    flaky = { cmd = sh("if [ -e " .. w .. "/f2 ]; then exit 0; elif [ -e " .. w ..
        "/f1 ]; then : > " .. w .. "/f2; exit 1; else : > " .. w .. "/f1; exit 1; fi"),
      retries = 3 },
    after_flaky = { cmd = sh("[ -e " .. w .. "/f2 ]"), needs = { "flaky" } },
    broken = { cmd = sh("exit 3"), retries = 1 },
    missing = { cmd = { "/nonexistent/program" } },
    after_broken = { cmd = sh(": > " .. w .. "/after_broken.ran"), needs = { "broken" } },
    after_after = { cmd = sh(": > " .. w .. "/after_after.ran"),
      needs = { "first", "after_broken" } },
    slow = { cmd = sh("(/bin/sleep 1.5; : > " .. w .. "/late) & /bin/sleep 30"), timeout = 0.5 },
  })
  local _, _ = Fs.mkdirs(w .. "/sub")
  local args = { "run", "w/main.json", "--parallel", "3", "--logs", "w/logs" }
  local started = Clock.monotonic_ns()
  local result = run(g, args, { LEAK = "from jobs" })
  local took = since_ms(started)
  check(g, status(result) ~= 0, label(g, args) .. " exits non-zero when a job failed",
    "exit 0")
  check(g, took < 4000, label(g, args) .. " finished in " .. tostring(took) .. " ms",
    "a 0.5 s timeout should end it within a few seconds")
  local report, trouble = jobs_report(result)
  if report == nil then
    fail(g, label(g, args) .. ": " .. trouble .. "; stderr: " .. first_line(result.stderr or ""))
    return started + Clock.ms(took + 2100)
  end
  each_job(g, report, "status", { first = "ok", second = "ok", envcheck = "ok", here = "ok",
    flaky = "ok", after_flaky = "ok", broken = "failed", missing = "failed", after_broken = "skipped",
    after_after = "skipped", slow = "timeout" })
  each_job(g, report, "attempts", { first = 1, flaky = 3, after_flaky = 1, broken = 2, missing = 1,
    after_broken = 0, after_after = 0, slow = 1 })
  each_job(g, report, "code", { first = 0, broken = 3, after_broken = Json.null,
    slow = Json.null })
  each_job(g, report, "start_ms", { after_broken = Json.null })
  local first_end = number_of(field(report["first"], "end_ms"))
  local second_start = number_of(field(report["second"], "start_ms"))
  check(g, first_end ~= nil and second_start ~= nil and second_start >= first_end,
    "second (needs first) started at " .. shown(second_start) .. " ms, after first ended at " ..
      shown(first_end) .. " ms")
  local flaky_end = number_of(field(report["flaky"], "end_ms"))
  local after_start = number_of(field(report["after_flaky"], "start_ms"))
  check(g, flaky_end ~= nil and after_start ~= nil and after_start >= flaky_end,
    "after_flaky (needs flaky, which fails twice) started at " .. shown(after_start) ..
      " ms, after flaky's last attempt ended at " .. shown(flaky_end) .. " ms")
  check(g, exists(w .. "/second.ok"), "second saw first's file when it ran")
  check(g, not exists(w .. "/after_broken.ran") and not exists(w .. "/after_after.ran"),
    "skipped jobs never ran")
  check(g, exists(w .. "/env.ok"), "a job sees its env and nothing of jobs's own")
  check(g, exists(w .. "/sub/here.txt"), "a job runs in its cwd")
  local slow_start = number_of(field(report["slow"], "start_ms"))
  local slow_end = number_of(field(report["slow"], "end_ms"))
  local slow_ran = if slow_start ~= nil and slow_end ~= nil then slow_end - slow_start else nil end
  check(g, slow_ran ~= nil and slow_ran >= 400 and slow_ran < 1500,
    "a job with a 0.5 s timeout ran " .. shown(slow_ran) .. " ms")
  local log, _ = Fs.read(w .. "/logs/first.log")
  check(g, log ~= nil and log:find("first-out", 1, true) ~= nil and
      log:find("first-err", 1, true) ~= nil, "w/logs/first.log holds first's stdout and stderr",
    if log == nil then "no such file" else "got '" .. trimmed(log) .. "'" end)
  check(g, not (result.stdout or ""):find("first-out", 1, true),
    "a job's output stays out of jobs's stdout")
  -- slow waits its turn among eleven jobs three at a time; without its
  -- start, it may have started as late as the run ended, and a start
  -- the report puts outside the run (epoch milliseconds) is not slept on.
  local slow_at = math.floor(math.min(math.max(slow_start or took, 0), took))
  return started + Clock.ms(slow_at + 2100)
end

--- Runs term.json and sends it SIGTERM; returns the time when the
--- interrupted job's grandchild would have written w/term.late had it
--- outlived its job, or 0 when it never started.
local function jobs_interrupt(g: Grade, w: string): integer
  jobfile(g, "w/term.json", {
    long = { cmd = sh("(/bin/sleep 0.8; : > " .. w .. "/term.late) & : > " .. w .. "/long.started; /bin/sleep 30") },
    quick = { cmd = sh(": > " .. w .. "/quick.done") },
    next = { cmd = sh(": > " .. w .. "/next.ran"), needs = { "long" } },
  })
  local args = { "run", "w/term.json" }
  local started = Clock.monotonic_ns()
  local handle, trouble = Child.start(argv_of(g, args), { cwd = g.empty, env = {},
    stdout = "capture", stderr = "capture", stdin = "null", process_group = false, timeout_ns = Child.FOREVER })
  if handle == nil then
    fail(g, label(g, args) .. " did not start: " .. tostring(trouble))
    return 0
  end
  local deadline = Clock.monotonic_ns() + Clock.seconds(3)
  while not (exists(w .. "/quick.done") and exists(w .. "/long.started")) and Clock.monotonic_ns() < deadline do
    local _, _ = Clock.sleep(Clock.ms(5))
  end
  local signalled = Clock.monotonic_ns()
  local _, _ = handle:stop()
  local result, _ = handle:wait(Clock.seconds(5))
  local took = since_ms(signalled)
  local _, _ = handle:close()
  -- long starts with the run; it has no needs.
  local late = started + Clock.ms(800 + 600)
  if result == nil or result.timed_out then
    fail(g, label(g, args) .. " was still running 5 s after SIGTERM")
    return late
  end
  check(g, status(result) ~= 0 and took < 3000, label(g, args) .. " ended on SIGTERM in " ..
      tostring(took) .. " ms, exit " .. tostring(status(result)), "wanted a non-zero exit within 3 s")
  local report, rtrouble = jobs_report(result)
  if report == nil then
    fail(g, "report after SIGTERM: " .. rtrouble)
    return late
  end
  each_job(g, report, "status", { long = "interrupted", quick = "ok", next = "skipped" })
  check(g, not exists(w .. "/next.ran"), "no job starts after SIGTERM")
  return late
end

local function jobs_refusals(g: Grade, w: string)
  jobfile(g, "w/cycle.json", {
    alpha = { cmd = sh("exit 0"), needs = { "beta" } },
    beta = { cmd = sh("exit 0"), needs = { "gamma" } },
    gamma = { cmd = sh("exit 0"), needs = { "alpha" } },
    free = { cmd = sh(": > " .. w .. "/free.ran") },
  })
  local err = refuses(g, { "run", "w/cycle.json" })
  local named = false
  for _, job in ipairs({ "alpha", "beta", "gamma" }) do
    if err:find("job " .. job .. ": needs form a cycle", 1, true) then named = true end
  end
  check(g, named, "the cycle's refusal is 'job <a job in it>: needs form a cycle'", trimmed(err))
  check(g, not exists(w .. "/free.ran"), "nothing runs from a jobfile with a cycle")
  -- Each jobfile holds a job that would write free.ran, and one
  -- problem, refused with exactly the message the task names.
  local free = "\"free\": {\"cmd\": [\"/bin/sh\", \"-c\", \": > " .. w .. "/free.ran\"]}"
  local ok_cmd = "\"cmd\": [\"/bin/true\"]"
  local malformed: {{string}} = {
    { "[" .. "{" .. ok_cmd .. "}]", "jobfile: must be an object of jobs" },
    { "{" .. free .. ", \"build\": 5}", "job build: must be an object" },
    { "{" .. free .. ", \"build\": {\"cmd\": \"make\"}}",
      "job build: cmd must be a non-empty array of strings" },
    { "{" .. free .. ", \"build\": {\"cmd\": []}}",
      "job build: cmd must be a non-empty array of strings" },
    { "{" .. free .. ", \"build\": {\"cmd\": [\"/bin/true\", 7]}}",
      "job build: cmd must be a non-empty array of strings" },
    { "{" .. free .. ", \"build\": {" .. ok_cmd .. ", \"needs\": \"free\"}}",
      "job build: needs must be an array of strings" },
    { "{" .. free .. ", \"build\": {" .. ok_cmd .. ", \"timeout\": \"5\"}}",
      "job build: timeout must be a positive number" },
    { "{" .. free .. ", \"build\": {" .. ok_cmd .. ", \"timeout\": -1}}",
      "job build: timeout must be a positive number" },
    { "{" .. free .. ", \"build\": {" .. ok_cmd .. ", \"retries\": 1.5}}",
      "job build: retries must be a non-negative integer" },
    { "{" .. free .. ", \"build\": {" .. ok_cmd .. ", \"env\": {\"A\": 1}}}",
      "job build: env must be an object of strings" },
    { "{" .. free .. ", \"build\": {" .. ok_cmd .. ", \"cwd\": 5}}",
      "job build: cwd must be a string" },
    { "{" .. free .. ", \"build\": {" .. ok_cmd .. ", \"tiemout\": 5}}",
      "job build: unknown field tiemout" },
    { "{" .. free .. ", \"build\": {\"cmd\": 1, \"cwd\": 5}, \"alpha\": {" .. ok_cmd ..
        ", \"retries\": -2}}", "job alpha: retries must be a non-negative integer" },
    { "{" .. free .. ", \"a\": {" .. ok_cmd .. ", \"needs\": [\"ghost\"]}}",
      "job a: needs unknown job ghost" },
  }
  for i, case in ipairs(malformed) do
    local path = "w/malformed-" .. tostring(i) .. ".json"
    local jobfile_text = assert(case[1], "a malformed case has a jobfile")
    local reason = assert(case[2], "a malformed case has a reason")
    write(g, path, jobfile_text)
    local said = refuses(g, { "run", path })
    check(g, said:find(reason, 1, true) ~= nil, path .. " is refused with '" .. reason .. "'",
      "stderr: " .. trimmed(said))
  end
  check(g, not exists(w .. "/free.ran"), "nothing runs from a malformed jobfile")
  write(g, "w/notjson.json", "jobs: [")
  refuses(g, { "run", "w/notjson.json" })
  refuses(g, { "run", "w/missing.json" })
end

--- When a job started and finished, in milliseconds.
local record Span
  start: number
  finish: number
end

--- A command that leaves a marker for `me`, waits up to five seconds for
--- the marker of `other` -- so it ends in time only if both run at
--- once -- and then holds for 100 ms, so two that overlap show it.
local function barrier(w: string, me: string, other: string): {string}
  return sh(": > " .. w .. "/par." .. me .. "; n=0; while [ ! -e " .. w .. "/par." .. other ..
      " ] && [ $n -lt 500 ]; do n=$((n+1)); /bin/sleep 0.01; done; [ -e " .. w .. "/par." .. other ..
      " ] && /bin/sleep 0.1")
end

--- Three jobs at the default bound of two: two wait for each other, so
--- they end ok only when they run at once, and the last to start, any of
--- the three, starts only after another has ended (the bound is not
--- ignored).
local function jobs_parallel(g: Grade, w: string)
  jobfile(g, "w/par.json", {
    one = { cmd = barrier(w, "one", "two") },
    two = { cmd = barrier(w, "two", "one") },
    three = { cmd = sh("/bin/sleep 0.1") },
  })
  local started = Clock.monotonic_ns()
  local args = { "run", "w/par.json" }
  local result = run(g, args)
  local took = since_ms(started)
  check(g, status(result) == 0, label(g, args) .. " exits 0 when every job is ok",
    "exit " .. tostring(status(result)) .. "; stderr: " .. first_line(result.stderr or ""))
  check(g, took < 4000, label(g, args) .. " took " .. tostring(took) ..
      " ms for two jobs that wait for each other and a third", "the first two should run at once")
  local report, trouble = jobs_report(result)
  if report == nil then
    fail(g, label(g, args) .. ": " .. trouble)
    return
  end
  local spans: mut {Span} = {}
  for _, name in ipairs({ "one", "two", "three" }) do
    local s, e = number_of(field(report[name], "start_ms")), number_of(field(report[name], "end_ms"))
    if s ~= nil and e ~= nil then spans[#spans + 1] = { start = s, finish = e } end
  end
  local most = 0
  for _, a in ipairs(spans) do
    local at = 0
    for _, b in ipairs(spans) do
      -- Ended within 50 ms of another's start counts as before it.
      if b.start <= a.start and a.start < b.finish - 50 then at = at + 1 end
    end
    most = math.max(most, at)
  end
  check(g, #spans == 3 and most == 2, "report offsets show at most and at least two at once",
    tostring(#spans) .. " spans, " .. tostring(most) .. " at once")
  -- The bound is two, whichever two go first: the last to start waits for an end (5 ms of slack: the
  -- report is in whole milliseconds).
  local last_start, first_end = 0.0, math.huge
  for _, span in ipairs(spans) do
    last_start = math.max(last_start, span.start)
    first_end = math.min(first_end, span.finish)
  end
  check(g, last_start + 5 >= first_end, "the last job started at " .. shown(last_start) ..
      " ms, and the first to end did at " .. shown(first_end) .. " ms", "a bound of two makes the third job wait")
end

local function jobs(g: Grade)
  local w = g.empty .. "/w"
  local _, _ = Fs.mkdirs(w)
  -- The timed-out job's grandchild writes w/late 1.5 s after the job
  -- started, and the interrupted one's w/term.late 0.8 s after it did,
  -- unless they were killed with their jobs: each is looked for once
  -- its own time has passed, timed from just before its run started,
  -- with 600 ms to spare less what jobs takes to start its jobs.
  local main_late = jobs_main(g, w)
  local term_late = jobs_interrupt(g, w)
  jobs_refusals(g, w)
  jobs_parallel(g, w)
  sleep_until(math.max(main_late, term_late))
  check(g, not exists(w .. "/late"), "a timed-out job's own children are killed with it")
  check(g, not exists(w .. "/term.late"), "an interrupted job's own children are killed with it")
  help(g, { "run", "--parallel", "--logs" })
end

-- mirror

--- One request to the server with `Connection: close`, and its reply.
local function request(port: integer, method: string, target: string,
                       headers?: {string: string}): Answer?, string
  local lines = { method .. " " .. target .. " HTTP/1.1", "Host: 127.0.0.1",
    "Connection: close" }
  local given = headers or {}
  local names: mut {string} = {}
  for name in pairs(given) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    lines[#lines + 1] = name .. ": " .. assert(given[name], "name is a key of given")
  end
  return exchange(port, table.concat(lines, "\r\n") .. "\r\n\r\n", method == "HEAD", true)
end

local record Site
  port: integer
  files: {string: string}
  mut closes: boolean
end

--- The contents the site's fixture holds at `path`.
local function content(site: Site, path: string): string
  local data = site.files[path]
  assert(data ~= nil, "the site holds " .. path)
  return data
end

--- Asks the server, checks the status is one of `codes`, and returns
--- what came back for more checks, or nil once it has failed.
local function asks(g: Grade, site: Site, method: string, target: string,
                    headers: {string: string}, codes: {integer}): Answer?
  local shown_headers: mut {string} = {}
  for name, value in pairs(headers) do
    shown_headers[#shown_headers + 1] = name .. ": " .. value
  end
  table.sort(shown_headers)
  local what = method .. " " .. target ..
    (if #shown_headers > 0 then " (" .. table.concat(shown_headers, ", ") .. ")" else "" end)
  local answer, trouble = request(site.port, method, target, headers)
  if answer == nil then
    fail(g, what .. ": " .. trouble)
    return nil
  end
  if not answer.closed then site.closes = false end
  for _, code in ipairs(codes) do
    if answer.status == code then
      ok(what .. " -> " .. tostring(answer.status))
      return answer
    end
  end
  local wanted: mut {string} = {}
  for _, code in ipairs(codes) do
    wanted[#wanted + 1] = tostring(code)
  end
  fail(g, what .. ": status " .. tostring(answer.status) .. ", wanted " .. table.concat(wanted, " or "))
  return nil
end

local function has(g: Grade, answer: Answer?, what: string, name: string, want: string?)
  if answer == nil then return end
  local got = answer.headers[name:lower()]
  check(g, got == want, what .. " " .. name .. ": " .. shown(got),
    "wanted " .. shown(want))
end

local function body_is(g: Grade, answer: Answer?, what: string, want: string)
  if answer == nil then return end
  check(g, answer.body == want, what .. " body is the " .. tostring(#want) .. " bytes wanted",
    "got " .. tostring(#answer.body) .. " bytes")
end

local function tag(data: string): string
  return "\"" .. Hash.hex_sha256(data) .. "\""
end

local function mirror_files(): {string: string}
  local bytes: mut {string} = {}
  for i = 0, 255 do
    bytes[#bytes + 1] = string.char(i)
  end
  local lines: mut {string} = {}
  for i = 1, 250 do
    lines[#lines + 1] = string.format("line %04d of the big file\n", i)
  end
  return {
    ["a.txt"] = "alpha\n",
    ["big.txt"] = table.concat(lines),
    ["sub/b.bin"] = table.concat(bytes),
    ["sub/deep/c.txt"] = "charlie\n",
    ["two words.txt"] = "spaced out\n",
  }
end

--- A directory listing the server should serve at `target`.
local record Listing
  target: string
  entries: {{string: Json.Value}}
end

local function mirror_listings(g: Grade, site: Site)
  local function entry(name: string, path: string): {string: Json.Value}
    local data = content(site, path)
    return { name = name, type = "file", size = #data, sha256 = Hash.hex_sha256(data) }
  end
  local wants: {Listing} = {
    { target = "/", entries = { entry("a.txt", "a.txt"), entry("big.txt", "big.txt"), { name = "sub", type = "dir" },
      entry("two words.txt", "two words.txt") } },
    { target = "/sub", entries = { entry("b.bin", "sub/b.bin"), { name = "deep", type = "dir" } } },
    { target = "/sub/deep/", entries = { entry("c.txt", "sub/deep/c.txt") } },
  }
  for _, want in ipairs(wants) do
    local target, entries = want.target, want.entries
    local answer = asks(g, site, "GET", target, {}, { 200 })
    if answer ~= nil then
      local got, trouble = decoded(answer.body)
      check(g, got ~= nil and same(got, entries), "GET " .. target ..
          " lists its entries by name", if got == nil then trouble else "got " .. answer.body end)
    end
  end
end

--- Asks for each of `targets`, which leads to the secret outside the
--- site, and checks it is refused with nothing of the secret.
local function gives_nothing(g: Grade, site: Site, targets: {string})
  for _, target in ipairs(targets) do
    local answer = asks(g, site, "GET", target, {}, { 403, 404 })
    if answer ~= nil then
      check(g, not answer.body:find("TOP SECRET", 1, true), "GET " .. target ..
          " gives nothing of the file outside", "its body holds the secret")
    end
  end
end

local record Ranged
  header: string
  span: string
end

local function mirror_requests(g: Grade, site: Site)
  local small, big = content(site, "a.txt"), content(site, "big.txt")
  local a = asks(g, site, "GET", "/a.txt", {}, { 200 })
  body_is(g, a, "GET /a.txt", small)
  has(g, a, "GET /a.txt", "ETag", tag(small))
  has(g, a, "GET /a.txt", "Content-Length", tostring(#small))
  local spaced = asks(g, site, "GET", "/two%20words.txt", {}, { 200 })
  body_is(g, spaced, "GET /two%20words.txt", content(site, "two words.txt"))
  local deep = asks(g, site, "GET", "/sub/deep/c.txt", {}, { 200 })
  body_is(g, deep, "GET /sub/deep/c.txt", content(site, "sub/deep/c.txt"))

  local head = asks(g, site, "HEAD", "/big.txt", {}, { 200 })
  has(g, head, "HEAD /big.txt", "Content-Length", tostring(#big))
  has(g, head, "HEAD /big.txt", "ETag", tag(big))
  body_is(g, head, "HEAD /big.txt", "")

  local fresh = asks(g, site, "GET", "/big.txt", { ["If-None-Match"] = tag(big) }, { 304 })
  body_is(g, fresh, "GET /big.txt with its own tag", "")
  local stale = asks(g, site, "GET", "/big.txt", { ["If-None-Match"] = tag("old") }, { 200 })
  body_is(g, stale, "GET /big.txt with another tag", big)

  local ranges: {Ranged} = {
    { header = "bytes=0-9", span = "0-9" },
    { header = "bytes=" .. tostring(#big - 10) .. "-", span = tostring(#big - 10) .. "-" .. tostring(#big - 1) },
    { header = "bytes=-7", span = tostring(#big - 7) .. "-" .. tostring(#big - 1) },
    { header = "bytes=100-199", span = "100-199" },
  }
  for _, r in ipairs(ranges) do
    local first, last = r.span:match("^(%d+)-(%d+)$")
    local from = assert(math.tointeger(tonumber(first)), "a span starts with a number")
    local to = assert(math.tointeger(tonumber(last)), "a span ends with a number")
    local answer = asks(g, site, "GET", "/big.txt", { Range = r.header }, { 206 })
    has(g, answer, "Range " .. r.header, "Content-Range", "bytes " .. r.span .. "/" .. tostring(#big))
    body_is(g, answer, "Range " .. r.header, big:sub(from + 1, to + 1))
  end
  local past = asks(g, site, "GET", "/big.txt", { Range = "bytes=" .. tostring(#big) .. "-" }, { 416 })
  has(g, past, "Range bytes=" .. tostring(#big) .. "-", "Content-Range", "bytes */" .. tostring(#big))

  local zipped = asks(g, site, "GET", "/big.txt", { ["Accept-Encoding"] = "gzip, deflate" },
    { 200 })
  if zipped ~= nil then
    has(g, zipped, "GET /big.txt accepting gzip", "Content-Encoding", "gzip")
    has(g, zipped, "GET /big.txt accepting gzip", "Content-Length", tostring(#zipped.body))
    local plain, trouble = Compress.decode("gzip", zipped.body)
    check(g, plain == big, "GET /big.txt accepting gzip inflates to the file",
      if plain ~= nil then tostring(#plain) .. " bytes" else tostring(trouble) end)
  end
  local identity = asks(g, site, "GET", "/big.txt", {}, { 200 })
  has(g, identity, "GET /big.txt", "Content-Encoding", nil)
  body_is(g, identity, "GET /big.txt", big)
  local small_zip = asks(g, site, "GET", "/a.txt", { ["Accept-Encoding"] = "gzip" }, { 200 })
  has(g, small_zip, "GET /a.txt accepting gzip", "Content-Encoding", nil)
  body_is(g, small_zip, "GET /a.txt accepting gzip", small)

  gives_nothing(g, site, { "/../secret.txt", "/%2e%2e/secret.txt", "/sub/..%2f..%2fsecret.txt",
    "/sub/%2E%2E/%2E%2E/secret.txt" })
  asks(g, site, "GET", "/nothing.txt", {}, { 404 })
  asks(g, site, "POST", "/a.txt", { ["Content-Length"] = "0" }, { 405 })
  check(g, site.closes, "the server closes each connection a request asked to close",
    "a connection stayed open past its response")

  -- A client that sends half a request and waits must not hold up the next.
  local idle, itrouble = Net.connect(Net.tcp("127.0.0.1", site.port),
    { timeout_ns = Clock.seconds(3) })
  if idle == nil then
    fail(g, "idle connection: " .. tostring(itrouble))
  else
    local _, _ = idle:write("GET /a.txt HTTP/1.1\r\nHo")
    local started = Clock.monotonic_ns()
    local answer, trouble = request(site.port, "GET", "/a.txt")
    local took = since_ms(started)
    local code = 0
    if answer ~= nil then
      code = answer.status
      trouble = "status " .. tostring(code)
    end
    check(g, code == 200 and took < 2000,
      "GET /a.txt while another client idles mid-request answered in " .. tostring(took) .. " ms", trouble)
    local _, _ = idle:close()
  end
end

--- Whether the directory at `path` holds exactly `files`, by path
--- relative to it.
local function holds(path: string, files: {string: string}): boolean, string
  local found, trouble = Fs.walk(path)
  if found == nil then return false, tostring(trouble) end
  local seen = 0
  for _, rel in ipairs(found) do
    local data, _ = Fs.read(path .. "/" .. rel)
    if files[rel] == nil then return false, "unexpected " .. rel end
    if data ~= files[rel] then return false, rel .. " differs" end
    seen = seen + 1
  end
  local want = 0
  for _ in pairs(files) do
    want = want + 1
  end
  if seen ~= want then return false, tostring(seen) .. " of " .. tostring(want) .. " files" end
  return true, ""
end

--- Checks a pull's exit and the lines it printed, as sorted words.
local function pulls(g: Grade, args: {string}, lines: mut {string})
  local result = run(g, args)
  local got: mut {string} = {}
  for line in (result.stdout or ""):gmatch("[^\n]+") do
    got[#got + 1] = String.trim(line)
  end
  table.sort(got)
  table.sort(lines)
  local want = table.concat(lines, "; ")
  local said = table.concat(got, "; ")
  check(g, status(result) == 0 and said == want, label(g, args) .. " -> " .. want,
    "exit " .. tostring(status(result)) .. ", printed '" .. said .. "'; stderr: " ..
      first_line(result.stderr or ""))
end

local function mirror_pulls(g: Grade, site: Site)
  local base = "http://127.0.0.1:" .. tostring(site.port)
  local fetched, skipped: mut {string}, mut {string} = {}, {}
  for path in pairs(site.files) do
    fetched[#fetched + 1] = "fetched " .. path
    skipped[#skipped + 1] = "skipped " .. path
  end
  pulls(g, { "pull", base .. "/", "copy" }, fetched)
  local same_files, trouble = holds(g.empty .. "/copy", site.files)
  check(g, same_files, "pull into an empty directory copies every file", trouble)
  pulls(g, { "pull", base .. "/", "copy" }, skipped)
  write(g, "copy/sub/b.bin", "changed")
  local again: mut {string} = {}
  for _, line in ipairs(skipped) do
    again[#again + 1] = if line == "skipped sub/b.bin" then "fetched sub/b.bin" else line end
  end
  pulls(g, { "pull", base, "copy" }, again)
  same_files, trouble = holds(g.empty .. "/copy", site.files)
  check(g, same_files, "a pull fetches a changed file again", trouble)
  pulls(g, { "pull", base .. "/sub", "part" }, { "fetched b.bin", "fetched deep/c.txt" })
end

--- The pull [`mirror_lie`] makes from its server: the arguments, and what
--- the run returned.
local record Pull
  mut args: {string}
  mut result: Child.Result?
end

--- Serves a listing that lies about bad.txt's hash, and pulls from it.
local function mirror_lie(g: Grade)
  local good, bad = "good\n", "right"
  local listing = assert(Json.encode({
    { name = "bad.txt", type = "file", size = #bad, sha256 = Hash.hex_sha256("wrong") },
    { name = "good.txt", type = "file", size = #good, sha256 = Hash.hex_sha256(good) },
  }))
  local bodies: {string: string} = { ["/"] = listing, ["/bad.txt"] = bad, ["/good.txt"] = good }
  local pull: Pull = { args = {}, result = nil }
  local served, trouble = Net.serve({
    listeners = { Net.tcp("127.0.0.1", 0) },
    timeout_ns = Clock.seconds(5),
    grace_ns = Clock.ms(200),
    serve = function(conn: Net.Conn)
      local got = ""
      while not got:find("\r\n\r\n", 1, true) do
        local chunk, _ = read_of(conn)
        if chunk == nil then return end
        got = got .. chunk
      end
      local target = got:match("^%u+ (%S+)") or ""
      local body = bodies[target]
      local head = if body ~= nil then "200 OK" else "404 Not Found" end
      body = body or ""
      local _, _ = conn:write("HTTP/1.1 " .. head .. "\r\nContent-Length: " .. tostring(#body) ..
          "\r\nConnection: close\r\n\r\n" .. body)
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      pull.args = { "pull", "http://127.0.0.1:" .. tostring(assert(assert(addresses[1], "the listener has an address").port)) .. "/", "lied" }
      pull.result = run(g, pull.args)
      server:stop()
    end,
  })
  local ran = pull.result
  if not served or ran == nil then
    fail(g, "the lying server did not serve: " .. tostring(trouble))
    return
  end
  local err = ran.stderr or ""
  check(g, status(ran) ~= 0 and err:find("bad.txt", 1, true) ~= nil,
    label(g, pull.args) .. " from a listing with a wrong hash fails naming bad.txt",
    "exit " .. tostring(status(ran)) .. ", stderr: " .. first_line(err))
  local left, _ = Fs.walk(g.empty .. "/lied")
  local stray: mut {string} = {}
  for _, rel in ipairs(left or {}) do
    if rel ~= "good.txt" then stray[#stray + 1] = "lied/" .. rel end
  end
  check(g, #stray == 0, "a file failing its hash leaves nothing behind",
    table.concat(stray, ", "))
end

--- Writes the site's files as an archive at `name` under the empty
--- directory, its format chosen by the name; with `dirs`, with an
--- entry for each directory too.
local function packed(g: Grade, site: Site, name: string, dirs: boolean): boolean
  local writer, refused = Archive.create(g.empty .. "/" .. name)
  if writer == nil then
    fail(g, "could not write " .. name .. ": " .. tostring(refused))
    return false
  end
  local trouble = ""
  local paths: mut {string} = {}
  for path in pairs(site.files) do
    paths[#paths + 1] = path
  end
  table.sort(paths)
  if dirs then
    for _, dir in ipairs({ "sub", "sub/deep" }) do
      local added, why = writer:add_dir(dir)
      if not added then trouble = tostring(why) end
    end
  end
  for _, path in ipairs(paths) do
    local added, why = writer:add_file(path, content(site, path))
    if not added then trouble = tostring(why) end
  end
  local closed, why = writer:close()
  if not closed or trouble ~= "" then
    fail(g, "could not write " .. name .. ": " .. (if closed then trouble else tostring(why) end))
    return false
  end
  return true
end

--- Serves the site from archives: each responds as the directory does,
--- and pulls whole; an archive that would reach outside is refused.
local function mirror_archives(g: Grade, site: Site)
  for _, case in ipairs({ { "site.tar.gz", "dirs" }, { "site.zip", "" }, { "site.tar", "dirs" } }) do
    local name = assert(case[1], "a case names its archive")
    if packed(g, site, name, case[2] == "dirs") then
      local started = serves(g, { "serve", name, "0" })
      if started ~= nil then
        local server, port = started.server, started.port
        local served: Site = { port = port, files = site.files, closes = true }
        mirror_listings(g, served)
        local b = asks(g, served, "GET", "/sub/b.bin", {}, { 200 })
        body_is(g, b, name .. ": GET /sub/b.bin", content(site, "sub/b.bin"))
        has(g, b, name .. ": GET /sub/b.bin", "ETag", tag(content(site, "sub/b.bin")))
        local big = content(site, "big.txt")
        local part = asks(g, served, "GET", "/big.txt", { Range = "bytes=100-199" }, { 206 })
        body_is(g, part, name .. ": Range bytes=100-199", big:sub(101, 200))
        asks(g, served, "GET", "/nothing.txt", {}, { 404 })
        local escape = asks(g, served, "GET", "/%2e%2e/secret.txt", {}, { 403, 404 })
        if escape ~= nil then
          check(g, not escape.body:find("TOP SECRET", 1, true), name ..
              ": GET /%2e%2e/secret.txt gives nothing of the file outside",
            "its body holds the secret")
        end
        local dest = "from-" .. name:gsub("%.", "-")
        local fetched: mut {string} = {}
        for path in pairs(site.files) do
          fetched[#fetched + 1] = "fetched " .. path
        end
        pulls(g, { "pull", "http://127.0.0.1:" .. tostring(port) .. "/", dest }, fetched)
        local same_files, trouble = holds(g.empty .. "/" .. dest, site.files)
        check(g, same_files, "pull from " .. name .. " copies every file", trouble)
        stops(g, server)
      end
    end
  end
  write(g, "evil.tar", ustar("ok.txt", "fine\n") .. ustar("../evil.txt", "escaped\n") ..
      string.rep("\0", 1024))
  write(g, "rooted.tar", ustar("/evil.txt", "escaped\n") .. string.rep("\0", 1024))
  write(g, "site.rar", "not an archive")
  for _, name in ipairs({ "evil.tar", "rooted.tar", "site.rar", "missing.zip" }) do
    refuses(g, { "serve", name, "0" })
  end
end

--- A symbolic link in the source that leads out of it gives nothing of
--- what it leads to, be that a file or a directory, nor does the listing
--- that would name it, which still names the rest. Made last, since the
--- task does not say how a listing shows one.
local function mirror_links(g: Grade, site: Site)
  for name, to in pairs({ ["leak.txt"] = "../secret.txt", ["leak"] = ".." }) do
    local made, trouble = Fs.symlink(to, g.empty .. "/site/" .. name)
    if made == nil then
      fail(g, "could not link site/" .. name .. ": " .. tostring(trouble))
      return
    end
  end
  gives_nothing(g, site, { "/leak.txt", "/leak", "/leak/", "/leak/secret.txt" })
  local answer = asks(g, site, "GET", "/", {}, { 200 })
  if answer == nil then return end
  check(g, not answer.body:find(Hash.hex_sha256("TOP SECRET\n"), 1, true),
    "GET / lists no hash of the file outside", "it lists leak.txt's")
  for _, name in ipairs({ "a.txt", "big.txt", "sub", "two words.txt" }) do
    check(g, answer.body:find('"' .. name .. '"', 1, true) ~= nil,
      "GET / lists " .. name .. " beside links that lead outside", "got " .. answer.body)
  end
end

local function mirror(g: Grade)
  local files = mirror_files()
  for path, data in pairs(files) do
    write(g, "site/" .. path, data)
  end
  write(g, "secret.txt", "TOP SECRET\n")
  local served = serves(g, { "serve", "site", "0" })
  if served == nil then
    return
  end
  local server, port = served.server, served.port
  local site: Site = { port = port, files = files, closes = true }
  mirror_requests(g, site)
  mirror_listings(g, site)
  mirror_pulls(g, site)
  mirror_links(g, site)
  stops(g, server)
  refuses(g, { "pull", "http://127.0.0.1:" .. tostring(site.port) .. "/", "gone" })
  mirror_archives(g, site)
  mirror_lie(g)
  help(g, { "serve", "pull" })
end

-- relay

--- The grader's own target, an echo server: each connection's bytes
--- come back as they arrive, and once the client ends what it sends,
--- `<eof>` follows and the connection closes. A connection opening
--- with `SPLIT` gets `bye` in reply and is ended from this side at
--- once, and what the client sends after that is kept in `split`. One
--- opening with `HOLD` is read to the client's end, counted in `held`,
--- and stays open; one opening with `STALL` is read no more.
local record Target
  split: mut {string}
  mut held: integer
end

--- Keeps a connection of the target's open for as long as the grade
--- lasts, or until the target's server stops and ends its task.
local function linger()
  local _, _ = Clock.sleep(Clock.seconds(60))
end

local function echo(target: Target, conn: Net.Conn)
  local chunk, ended = read_of(conn)
  if chunk ~= nil and chunk:sub(1, 5) == "SPLIT" then
    local _, _ = conn:write("bye")
    local _, _ = conn:shutdown("write")
    local parts: mut {string} = {}
    while true do
      local more, _ = read_of(conn)
      if more == nil then break end
      parts[#parts + 1] = more
    end
    table.insert(target.split, table.concat(parts))
    return
  end
  if chunk ~= nil and chunk:sub(1, 5) == "STALL" then return linger() end
  if chunk ~= nil and chunk:sub(1, 4) == "HOLD" then
    while chunk ~= nil do
      chunk, ended = read_of(conn)
    end
    if ended == "" then target.held = target.held + 1 end
    return linger()
  end
  while chunk ~= nil do
    local sent, _ = conn:write(chunk)
    if not sent then return end
    chunk, ended = read_of(conn)
  end
  if ended == "" then
    local _, _ = conn:write("<eof>")
  end
end

--- A connection to the relay at `port`, whose every wait lasts 5 s at
--- most.
local function dial(port: integer): Net.Conn?, string
  local got, failure = Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(5) })
  if got == nil then return nil, tostring(failure) end
  return got, ""
end

--- Reads `conn` until `n` bytes have come or it ends; returns what
--- came, and why it ended early: "" at the end of what the peer sent.
local function read_n(conn: Net.Conn, n: integer): string, string
  local parts: mut {string} = {}
  local got = 0
  while got < n do
    local chunk, trouble = read_of(conn)
    if chunk == nil then return table.concat(parts), trouble end
    parts[#parts + 1] = chunk
    got = got + #chunk
  end
  return table.concat(parts), "ok"
end

--- Reads `conn` to the end of what the peer sends; returns what came,
--- and "" once it ended there, or why not.
local function read_all(conn: Net.Conn): string, string
  return read_n(conn, math.maxinteger)
end

local function relay_echo(g: Grade, port: integer)
  local conn, trouble = dial(port)
  if conn == nil then
    fail(g, "connect to the relay: " .. trouble)
    return
  end
  local _, _ = conn:write("hello")
  local got, why = read_n(conn, 5)
  check(g, got == "hello", "bytes sent through the relay come back from the echo target",
    "got '" .. got .. "' (" .. why .. ")")
  local _, _ = conn:write("abc")
  local _, _ = conn:shutdown("write")
  local rest, ended = read_all(conn)
  check(g, rest == "abc<eof>" and ended == "",
    "a client's half-close reaches the target, whose answer after it comes back",
    "got '" .. rest .. "' (" .. (if ended == "" then "ended" else ended end) .. ")")
  local _, _ = conn:close()
end

local function relay_split(g: Grade, target: Target, port: integer)
  local conn, trouble = dial(port)
  if conn == nil then
    fail(g, "connect to the relay: " .. trouble)
    return
  end
  local _, _ = conn:write("SPLIT")
  local got, ended = read_all(conn)
  check(g, got == "bye" and ended == "",
    "a target that speaks first and half-closes: its bytes and its end reach the client",
    "got '" .. got .. "' (" .. (if ended == "" then "ended" else ended end) .. ")")
  local before = #target.split
  local _, _ = conn:write("after")
  local _, _ = conn:shutdown("write")
  local deadline = Clock.monotonic_ns() + Clock.seconds(2)
  while #target.split == before and Clock.monotonic_ns() < deadline do
    local _, _ = Clock.sleep(Clock.ms(2))
  end
  local kept = target.split[before + 1]
  check(g, kept == "after", "what a client sends after its target half-closed still reaches it",
    "the target got '" .. shown(kept) .. "'")
  local _, _ = conn:close()
end

--- A client that sends without reading holds up no other connection.
local function relay_stalled(g: Grade, port: integer)
  local stalled, trouble = dial(port)
  if stalled == nil then
    fail(g, "connect to the relay: " .. trouble)
    return
  end
  local block = string.rep("z", 64 * 1024)
  local writer = Poll.spawn(function()
    for _ = 1, 64 do
      local sent, _ = stalled:write(block)
      if not sent then return end
    end
  end)
  local _, _ = Clock.sleep(Clock.ms(300))
  local started = Clock.monotonic_ns()
  local other, otrouble = dial(port)
  local got, why = "", otrouble
  if other ~= nil then
    other:set_timeout(Clock.seconds(2))
    local _, _ = other:write("ping")
    got, why = read_n(other, 4)
    local _, _ = other:close()
  end
  local took = since_ms(started)
  check(g, got == "ping" and took < 2000,
    "while a client sends without reading, another is answered in " .. tostring(took) .. " ms",
    "got '" .. got .. "' (" .. why .. ")")
  writer:kill()
  local _, _ = stalled:close()
end

--- Megabytes sent while their echo is read arrive whole and in order.
local function relay_large(g: Grade, port: integer)
  local conn, trouble = dial(port)
  if conn == nil then
    fail(g, "connect to the relay: " .. trouble)
    return
  end
  local unit: mut {string} = {}
  for i = 0, 65535 do
    unit[#unit + 1] = string.char((i * 7919 + i // 251) % 256)
  end
  local block = table.concat(unit)
  local blocks: mut {string} = {}
  for k = 1, 48 do
    blocks[#blocks + 1] = string.format("%08d", k) .. block:sub(9)
  end
  local data = table.concat(blocks)
  local writer = Poll.spawn(function()
    local _, _ = conn:write(data)
    local _, _ = conn:shutdown("write")
  end)
  local got, ended = read_all(conn)
  writer:kill()
  local _, _ = conn:close()
  check(g, got == data .. "<eof>" and ended == "", "3 MiB written while its echo is read " ..
      "comes back whole", tostring(#got) .. " bytes, sha256 " .. Hash.hex_sha256(got) ..
      (if ended == "" then "" else " (" .. ended .. ")" end))
end

--- Checks that a relay that has ended left the line `relayed <counts>` in
--- `log`, where `N` in `counts` stands for any number.
local function relayed(g: Grade, log: string, counts: string)
  local want = "relayed " .. counts
  local said, _ = Fs.read(g.logs .. "/" .. log)
  check(g, said ~= nil and ("\n" .. said):find("\n" .. want:gsub("N", "%%d+") .. "\n") ~= nil,
    "on SIGTERM it printed '" .. want .. "'", "printed '" .. trimmed(said or "") .. "'")
end

--- A connection with nothing moving for --idle is closed; one with
--- something moving is not; SIGTERM ends the relay with its count.
local function relay_idle(g: Grade, target_port: integer)
  local served = serves(g, { "0", "127.0.0.1:" .. tostring(target_port), "--idle", "0.5" },
    "check-relay-idle.out")
  if served == nil then return end
  local server, port = served.server, served.port
  local quiet, trouble = dial(port)
  if quiet == nil then
    fail(g, "connect to the relay: " .. trouble)
  else
    local _, _ = quiet:write("x")
    local got, _ = read_n(quiet, 1)
    local started = Clock.monotonic_ns()
    local more, ended = read_of(quiet)
    local took = since_ms(started)
    check(g, got == "x" and more == nil and ended == "" and took >= 350 and took < 2000,
      "--idle 0.5 closes a connection with nothing moving, after " .. tostring(took) .. " ms",
      "got '" .. got .. "', then " .. (if more ~= nil then "'" .. more .. "'" else ended end))
    local _, _ = quiet:close()
  end
  local busy, btrouble = dial(port)
  if busy == nil then
    fail(g, "connect to the relay: " .. btrouble)
  else
    local echoed = ""
    for _ = 1, 8 do
      local _, _ = busy:write("a")
      local got, _ = read_n(busy, 1)
      echoed = echoed .. got
      local _, _ = Clock.sleep(Clock.ms(150))
    end
    local _, _ = busy:shutdown("write")
    local rest, ended = read_all(busy)
    check(g, echoed == "aaaaaaaa" and rest == "<eof>" and ended == "",
      "--idle 0.5 keeps a connection with a byte moving every 150 ms for 1.2 s",
      "echoed '" .. echoed .. "', then '" .. rest .. "'")
    local _, _ = busy:close()
  end
  stops(g, server, "relay --idle 0.5")
  relayed(g, "check-relay-idle.out", "2 connections, 9 bytes up, 14 bytes down")
end

--- SIGTERM ends a relay whose one connection is half-closed, its target
--- yet to end what it sends.
local function relay_term_half_closed(g: Grade, target: Target, target_port: integer)
  local served = serves(g, { "0", "127.0.0.1:" .. tostring(target_port) }, "check-relay-half.out")
  if served == nil then return end
  local conn, trouble = dial(served.port)
  if conn == nil then
    fail(g, "connect to the relay: " .. trouble)
  else
    local before = target.held
    local _, _ = conn:write("HOLD")
    local _, _ = conn:shutdown("write")
    local deadline = Clock.monotonic_ns() + Clock.seconds(2)
    while target.held == before and Clock.monotonic_ns() < deadline do
      local _, _ = Clock.sleep(Clock.ms(2))
    end
    check(g, target.held > before, "a client's half-close reaches a target that keeps its own half open")
  end
  stops(g, served.server, "relay with a half-closed connection")
  relayed(g, "check-relay-half.out", "1 connections, 4 bytes up, 0 bytes down")
  if conn ~= nil then
    local _, _ = conn:close()
  end
end

--- SIGTERM ends a relay whose target has stopped reading, so that what
--- the client sent waits in the relay to be written.
local function relay_term_stalled(g: Grade, target_port: integer)
  local served = serves(g, { "0", "127.0.0.1:" .. tostring(target_port) }, "check-relay-stalled.out")
  if served == nil then return end
  local conn, trouble = dial(served.port)
  if conn == nil then
    fail(g, "connect to the relay: " .. trouble)
    stops(g, served.server, "relay to a target that stopped reading")
    return
  end
  local block = "STALL" .. string.rep("z", 64 * 1024)
  local moved = Clock.monotonic_ns()
  local writer = Poll.spawn(function()
    -- More than the sockets on the way hold, and no more than a relay
    -- with a queue of its own can take.
    for _ = 1, 512 do
      local sent, _ = conn:write(block)
      if not sent then return end
      moved = Clock.monotonic_ns()
    end
  end)
  -- Until no write has ended for 300 ms: the relay takes no more, or has
  -- taken all of it.
  local deadline = moved + Clock.seconds(5)
  while Clock.monotonic_ns() - moved < Clock.ms(300) and Clock.monotonic_ns() < deadline do
    local _, _ = Clock.sleep(Clock.ms(10))
  end
  stops(g, served.server, "relay to a target that stopped reading")
  relayed(g, "check-relay-stalled.out", "1 connections, N bytes up, N bytes down")
  writer:kill()
  local _, _ = conn:close()
end

--- A target that refuses: the client's connection is closed, and the
--- relay goes on.
local function relay_refused(g: Grade)
  local listener, trouble = Net.listen(Net.tcp("127.0.0.1", 0))
  if listener == nil then
    fail(g, "could not find a free port: " .. tostring(trouble))
    return
  end
  local dead = assert(listener.address.port)
  local _, _ = listener:close()
  local served = serves(g, { "0", "127.0.0.1:" .. tostring(dead) }, "check-relay-refused.out")
  if served == nil then return end
  local server, port = served.server, served.port
  for i = 1, 2 do
    local conn, ctrouble = dial(port)
    if conn == nil then
      fail(g, "connect to the relay: " .. ctrouble)
    else
      local started = Clock.monotonic_ns()
      local got, ended = read_all(conn)
      local took = since_ms(started)
      check(g, got == "" and took < 2000, "connection " .. tostring(i) .. " to a refusing target is " ..
          "closed in " .. tostring(took) .. " ms", "got '" .. got .. "' (" .. ended .. ")")
      local _, _ = conn:close()
    end
  end
  stops(g, server, "relay to a refusing target")
  local said, _ = Fs.read(g.logs .. "/check-relay-refused.out")
  -- stdout and stderr share the log: a line that is neither stdout's
  -- `listening` nor its `relayed` is stderr's.
  local lines = 0
  for line in (said or ""):gmatch("[^\n]+") do
    if not line:find("^listening on ") and not line:find("^relayed ") then lines = lines + 1 end
  end
  check(g, lines >= 1, "a refused target is a line on stderr",
    "printed '" .. trimmed(said or "") .. "'")
end

local function relay(g: Grade)
  refuses(g, { "0" })
  refuses(g, { "0", "nowhere" })
  refuses(g, { "0", "127.0.0.1:99999" })
  refuses(g, { "0", "127.0.0.1:9", "--idle", "0" })
  refuses(g, { "0", "127.0.0.1:9", "--idle", "soon" })
  local target: Target = { split = {}, held = 0 }
  local served, trouble = Net.serve({
    listeners = { Net.tcp("127.0.0.1", 0) },
    timeout_ns = Clock.seconds(10),
    grace_ns = Clock.ms(200),
    serve = function(conn: Net.Conn)
      echo(target, conn)
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local target_port = assert(assert(addresses[1], "the listener has an address").port)
      local served = serves(g, { "0", "127.0.0.1:" .. tostring(target_port) }, "check-relay.out")
      if served ~= nil then
        local main, port = served.server, served.port
        relay_echo(g, port)
        relay_split(g, target, port)
        relay_stalled(g, port)
        relay_large(g, port)
        local open, otrouble = dial(port)
        if open == nil then
          fail(g, "connect to the relay: " .. otrouble)
          stops(g, main, "relay")
        else
          local _, _ = open:write("hold")
          local held, _ = read_n(open, 4)
          stops(g, main, "relay")
          local rest, ended = read_all(open)
          check(g, held == "hold" and ended == "",
            "a connection open at SIGTERM is closed with the relay",
            "got '" .. held .. rest .. "' (" .. ended .. ")")
          local _, _ = open:close()
        end
      end
      relay_idle(g, target_port)
      relay_term_half_closed(g, target, target_port)
      relay_term_stalled(g, target_port)
      relay_refused(g)
      server:stop()
    end,
  })
  if not served then
    fail(g, "the grader's echo target did not serve: " .. tostring(trouble))
  end
  help(g, { "--idle" })
end

-- tasks

--- A task the grader knows: its checks, run once the executable is
--- copied into the empty directory, and how they run it.
local record Task
  checks: function(Grade)
  --- How long one run of the executable may take, in seconds.
  timeout: integer
  --- How long the whole grade may take, in seconds: 30, and 60 for the
  --- tasks whose checks wait out timeouts of their own.
  deadline: integer
  null_stdin: boolean
  own_group: boolean
  --- Files of the project's a solver's own runs may leave behind, which
  --- would pass for the executable if left there.
  stale: {string}
  --- Whether the task names a library API, which a hidden test,
  --- testdata/<task>_api_test.tl, checks.
  api: boolean
end

local TASKS <const>: {string: Task} = {
  notes = { checks = notes, timeout = 10, deadline = 30, null_stdin = false, own_group = true,
    stale = { "notes.db" }, api = true },
  pack = { checks = pack, timeout = 10, deadline = 30, null_stdin = false, own_group = true, stale = {},
    api = false },
  ledger = { checks = ledger, timeout = 10, deadline = 30, null_stdin = false, own_group = true, stale = {},
    api = true },
  kv = { checks = kv, timeout = 10, deadline = 30, null_stdin = false, own_group = true, stale = {}, api = true },
  -- jobs's checks look for what a job left after its run, so it must
  -- outlive the run; both drive processes and sockets that wait out
  -- timeouts of their own, so a run may take longer.
  jobs = { checks = jobs, timeout = 15, deadline = 60, null_stdin = true, own_group = false, stale = {},
    api = true },
  mirror = { checks = mirror, timeout = 15, deadline = 60, null_stdin = true, own_group = false, stale = {},
    api = true },
  relay = { checks = relay, timeout = 10, deadline = 60, null_stdin = true, own_group = true, stale = {},
    api = true },
}

--- Where the arena's cosmic at `cosmic` builds the project at `project`,
--- asked of that cosmic, since the arena holds a bare binary and no
--- checkout whose bin/cosmic could tell: what its own internal/build/paths.tl
--- returns, or, for one that carries none, or prints nothing (a
--- stand-in), the project's o/, where a cosmic from before it built.
function Grader.build_directory(cosmic: string, project: string, env?: {string:string}): string
  local asked, _ = Child.run({ cosmic, "-e", [[
local Store = require("cosmic.store")
local root = ...
if root ~= nil and Store.source("internal.build.paths") ~= nil then print(require("internal.build.paths").required(root)) end
]], project }, { env = env, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local answer: string? = nil
  if asked ~= nil and asked.ok then answer = (asked.stdout or ""):match("^(/[^\n]+)\n$") end
  return answer or (project .. "/o")
end

--- `env` for a grade in the arena at `dir`: HOME and the cache home
--- inside the arena, and no override of where cosmic builds or what
--- caches it shares, so a grade writes nothing under the evaluator's
--- own ~/.cache and a verdict or compile another run left cannot
--- stand in for this one.
function Grader.isolated(env: {string:string}, dir: string): {string:string}
  local pinned: mut {string:string} = {}
  for name, value in pairs(env) do
    pinned[name] = value
  end
  pinned["HOME"] = dir .. "/grade-home"
  pinned["XDG_CACHE_HOME"] = dir .. "/grade-home/.cache"
  pinned["COSMIC_BUILD_HOME"] = nil
  pinned["COSMIC_BUILD_CACHE"] = nil
  pinned["COSMIC_VERDICT_CACHE"] = nil
  return pinned
end

--- The next directory for a grade's evidence under the arena at `dir`:
--- grades/<n>, n one past the highest there, made. Returns its path.
function Grader.next_logs(dir: string): string?, string
  local names, _ = Fs.list(dir .. "/grades")
  local highest = 0
  for _, name in ipairs(names or {}) do
    local n = (name:match("^%d+$") and math.tointeger(tonumber(name))) or nil
    if n ~= nil and n > highest then highest = n end
  end
  local made, trouble = Fs.mkdirs(dir .. "/grades")
  if not made then return nil, tostring(trouble) end
  -- An exclusive create, so a grade running at the same time takes the
  -- next number instead of sharing this one.
  for n = highest + 1, highest + 100 do
    local logs = dir .. "/grades/" .. tostring(n)
    local new, mtrouble, errno = sys.mkdir(logs)
    if new then return logs, "" end
    if errno ~= sys.EEXIST then return nil, mtrouble end
  end
  return nil, dir .. "/grades: no free number"
end

local function grade_checks(g: Grade, task: Task, testdata: string): boolean
  local name = g.name
  local project = g.dir .. "/project"
  local cosmic = g.dir .. "/bin/cosmic"
  local set_aside = put_back_journal(g, project)
  local kept, why = Grader.journal(project .. "/JOURNAL.md")
  check(g, kept, "JOURNAL.md kept, as TASK.md's journal contract asks", why)
  for _, file in ipairs(task.stale) do
    local _, _ = Fs.remove(project .. "/" .. file)
  end
  local built = g.built
  local db = built .. "/build.db"
  step(g, "evidence reset " .. db, function(out: integer): boolean
    local reset, trouble = Grader.reset_evidence(db)
    if not reset then
      local _, _ = Stream.to_fd(out):write(trouble .. "\n")
    end
    return reset
  end)
  command_step(g, { cosmic, "test" }, project, Grader.unsandboxed(g.env))
  step(g, "evidence check " .. db, function(out: integer): boolean
    local evidence, trouble = Grader.evidence(db)
    if evidence == nil then
      local _, _ = Stream.to_fd(out):write(trouble .. "\n")
      return false
    end
    local _, _ = Stream.to_fd(out):write("evidence: " .. tostring(evidence.tests) .. " tests, " ..
        tostring(evidence.examples) .. " examples\n")
    return evidence.tests > 0 and evidence.examples > 0
  end)
  fix_check(g, cosmic, project, set_aside)
  if task.api then
    hidden_api(g, cosmic, project, testdata .. "/" .. name .. "_api_test.tl")
  end
  local passed = command_step(g, { cosmic, "build" }, project)
  -- Only a build that passed and names bin/<name> among what it wrote
  -- vouches for the file: after a failed build, or one that no longer
  -- builds it (cmd/<name> renamed away), a bin/<name> still there
  -- is an earlier build's. It stays in place -- it is the solver's
  -- deliverable, not the grader's to delete -- but it is not run.
  -- A build log that cannot be read names no binary.
  local read, _ = Fs.read(g.logs .. "/check-" .. tostring(g.steps) .. ".out")
  if not passed then
    say("skip " .. g.exe .. ": cosmic build failed; not running an earlier build's binary")
  elseif not Grader.built(read or "", name) or not is_executable(g.exe) then
    fail(g, "cosmic build did not produce " .. g.exe .. "; a binary is cmd/<name>/main.tl")
  else
    local bytes, failure = Fs.read(g.exe)
    local copied = bytes ~= nil
    local trouble = if bytes == nil then tostring(failure) else "" end
    if copied then
      local remove_tree_ok, remove_tree_why = Fs.remove_tree(g.empty)
      copied, trouble = remove_tree_ok == true, if remove_tree_ok then "" else tostring(remove_tree_why) end
    end
    if copied then
      local mkdirs_ok, mkdirs_why = Fs.mkdirs(g.empty)
      copied, trouble = mkdirs_ok == true, if mkdirs_ok then "" else tostring(mkdirs_why) end
    end
    if copied then
      local wrote, wrote_trouble = Fs.write(g.empty .. "/" .. name, assert(bytes), 0x1ed)
      copied = wrote == true
      if not wrote then trouble = tostring(wrote_trouble) end
    end
    if not copied then
      fail(g, "could not copy " .. g.exe .. " into " .. g.empty .. ": " .. trouble)
    else
      task.checks(g)
    end
  end
  return true
end

--- Grades the arena at `dir` for the task `name`, with the hidden API
--- tests in `testdata`, printing a line per check and PASS or FAIL
--- last; 0 when everything passed, 124 and TIMEOUT when the task's
--- deadline (or `deadline_ns`) passed first. `env` is the grader's
--- environment (this process's by default). `stop_ns` is how long a
--- server may take to exit on SIGTERM: 3 s by default, and less for a
--- test that expects it not to exit. The evidence of each grade
--- is kept in a directory of its own, grades/<n> in the arena, named
--- on the first line.
function Grader.grade(name: string, dir: string, testdata: string,
                      env?: {string:string}, deadline_ns?: integer, stop_ns?: integer): integer
  local task = assert(TASKS[name], name)
  local started = Clock.monotonic_ns()
  local project = dir .. "/project"
  local cosmic = dir .. "/bin/cosmic"
  local is_project, project_trouble = Fs.status(project)
  if is_project == nil or not is_project.is_dir then
    say("FAIL no project at " .. project ..
        (if project_trouble ~= nil then ": " .. tostring(project_trouble) else "" end))
    say("FAIL")
    return 1
  end
  local logs, ltrouble = Grader.next_logs(dir)
  if logs == nil then
    say("FAIL " .. ltrouble)
    say("FAIL")
    return 1
  end
  say("logs " .. logs)
  local grading = Grader.isolated(env or Env.all(), dir)
  local cache_home = grading["XDG_CACHE_HOME"]
  local homed, htrouble = false, "the grading environment has no XDG_CACHE_HOME"
  if cache_home ~= nil then
    local mkdirs_ok, mkdirs_why = Fs.mkdirs(cache_home)
    homed, htrouble = mkdirs_ok == true, if mkdirs_ok then "" else tostring(mkdirs_why) end
  end
  if not homed then
    say("FAIL " .. htrouble)
    say("FAIL")
    return 1
  end
  local built = Grader.build_directory(cosmic, project, grading)
  local limit = deadline_ns or Clock.seconds(task.deadline)
  local g: Grade = { dir = dir, logs = logs, deadline = started + limit, name = name,
    exe = built .. "/bin/" .. name, built = built, empty = dir .. "/empty", steps = 0,
    failed = false, env = grading, timeout_ns = Clock.seconds(task.timeout),
    stop_ns = stop_ns or Clock.seconds(3),
    null_stdin = task.null_stdin, own_group = task.own_group }
  local ran, err = pcall(grade_checks, g, task, testdata)
  if not ran then
    local caught: any = err
    if caught ~= DEADLINE then error(err, 0) end
    say("TIMEOUT (past the " .. string.format("%.0f", limit / 1e9) .. " s deadline)")
    return 124
  end
  if g.failed then
    say("FAIL")
    return 1
  end
  say("PASS")
  return 0
end

--- `argv` is the words after the script's path. `program` is this
--- script's own path.
function Grader.run(argv: {string}, program: string): integer
  local name, dir = argv[1], argv[2]
  if name == nil or TASKS[name] == nil or dir == nil or argv[3] ~= nil then
    local names: mut {string} = {}
    for each in pairs(TASKS) do
      names[#names + 1] = each
    end
    table.sort(names)
    Log.new("usage"):complain("eval/check/<task> <dir>, where <task> is one of " ..
        table.concat(names, ", "))
    return 2
  end
  local script, trouble = Fs.absolute(program)
  local here: string? = nil
  if script ~= nil then here = script:match("^(.*)/[^/]+%.tl$") end
  if here == nil then
    local said = program .. ": expected to run as .../eval/check/grade.tl"
    if script == nil then said = tostring(trouble) end
    Log.new("grade"):complain(said)
    return 2
  end
  -- The steps run in other directories, and name the arena's files.
  local absolute, _ = Fs.absolute(dir)
  return Grader.grade(name, absolute or dir, here .. "/testdata")
end

--- The entry point: [`Grader.run`] with this script's path, Lua's `arg[0]`.
function Grader.main(argv: {string}): integer
  return Grader.run(argv, (assert(arg[0], "grade: no script path")))
end

return Grader
