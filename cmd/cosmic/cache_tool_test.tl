--- Bare maintenance and help must not inspect or rebuild a candidate project.
local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local build_paths = require("internal.build.paths")
local type _ = require("cmd.cosmic.cache")
local type _ = require("cosmic.proc")
local Clock = require("cosmic.clock")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function run(dir: string, words: {string}): Child.Result
  local env = Test.environment()
  env.COSMIC_TREE = dir .. "/does-not-exist" -- checked: map_field
  local started = Test.cosmic(words, { cwd = dir, env = env,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(10) })
  return (assert(Child.run(started.argv, started.options)))
end

local function test_bare_success_usage_and_help_ignore_broken_project(tmp: string)
  assert(Fs.write(tmp .. "/cosmic.tl", "this is not a valid project"))
  assert(Fs.mkdirs(tmp .. "/internal/build"))
  assert(Fs.write(tmp .. "/internal/build/boot.tl", "syntax nonsense"))
  local result = run(tmp, { "cache", "trim", "compiles", tmp .. "/missing", "--since-ns", "0", "--json" })
  assert(result.code == 0, result.stderr)
  assert((result.stdout or ""):find('"state":"missing"', 1, true), result.stdout)
  local group = run(tmp, { "cache", "trim", "help" })
  assert(group.code == 0 and (group.stdout or ""):find("usage: cosmic cache trim ", 1, true) ~= nil, group.stderr)
  for _, words in ipairs({ { "cache", "--help" }, { "help", "cache" } }) do
    local help = run(tmp, words)
    assert(help.code == 0 and (help.stdout or ""):find("usage: cosmic cache [--json | clean [name...]]", 1, true) ~= nil, help.stderr)
  end
  for _, words in ipairs({ { "cache", "trim", "verdicts", "--help" }, { "help", "cache", "trim", "verdicts" },
      { "cache", "trim", "help", "verdicts" } }) do
    local help = run(tmp, words)
    assert(help.code == 0 and (help.stdout or ""):find("usage: cosmic cache trim verdicts", 1, true) ~= nil,
      help.stderr)
    assert(not (help.stderr or ""):find("stale", 1, true), help.stderr)
  end
  local usage = run(tmp, { "cache", "trim", "verdicts", "relative", "--whole" })
  assert(usage.code == 2 and not (usage.stderr or ""):find("stale", 1, true), usage.stderr)
  assert((usage.stderr or ""):find("; usage: cosmic cache trim verdicts (--since-ns N | --whole) [--json] PATH...\n",
    1, true) ~= nil, usage.stderr)
  local none = run(tmp, { "cache", "trim" })
  assert(none.code == 2 and (none.stderr or ""):find("; usage: cosmic cache trim <compiles|verdicts> ...\n", 1, true) ~=
      nil, none.stderr)
  assert(not assert(Fs.status(tmp .. "/o")).exists and not assert(Fs.status(tmp .. "/missing")).exists)
end

local function test_busy_cache_cancellation_is_prompt_and_preserves_file(tmp: string)
  local path = tmp .. "/cache.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE untouched (value TEXT); INSERT INTO untouched VALUES ('keep'); BEGIN IMMEDIATE"))
  local started = Test.cosmic({ "cache", "trim", "compiles", path, "--since-ns", "0", "--json" },
    { cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(0.2) })
  local result = assert(Child.run(started.argv, started.options))
  assert(db:exec("ROLLBACK"))
  assert(db:close())
  assert(result.timed_out, "the live writer must block maintenance")
  assert(assert(Fs.status(path)).exists)
  db = assert(Sqlite.open(path))
  local untouched = assert(db:rows("SELECT value FROM untouched"))
  assert(#untouched == 1, "the table holds its one row")
  assert(Array.at(untouched, 1):text(1) == "keep")
  assert(db:close())
end

local function test_long_lived_reader_prevents_a_save_ready_wal_snapshot(tmp: string)
  local path = tmp .. "/verdicts.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("PRAGMA journal_mode=WAL; CREATE TABLE keep (value TEXT); INSERT INTO keep VALUES ('first')"))
  local script = 'local Sqlite = require("cosmic.sqlite") local Fs = require("cosmic.fs") ' ..
    'local db = assert(Sqlite.open(' .. string.format("%q", path) .. ')) ' ..
    'assert(db:exec("BEGIN")) assert(db:rows("SELECT * FROM keep")) ' ..
    'assert(Fs.stdout:write("r")) local _ = Fs.stdin:read(1)! assert(db:exec("ROLLBACK")) assert(db:close())'
  local reader_start = Test.cosmic({ "-e", script }, { timeout_ns = Child.FOREVER, cwd = tmp,
    stdin = "stream", stdout = "stream", stderr = "capture" })
  local reader <close> = assert(Child.start(reader_start.argv, reader_start.options))
  assert(Test.chunk(assert(reader.stdout_stream), 1) == "r")
  assert(db:exec("INSERT INTO keep VALUES ('later')"))
  local started = Test.cosmic({ "cache", "trim", "verdicts", path, "--whole", "--json" },
    { cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = Clock.ms(200) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.timed_out and not (result.stdout or ""):find('"digest"', 1, true))
  assert(assert(Fs.status(path .. "-wal")).exists, "maintenance must never unlink a live WAL")
  assert(assert(reader.stdin_stream):close())
  assert(assert(reader:wait(Clock.seconds(5))).code == 0)
  assert(#assert(db:rows("SELECT * FROM keep")) == 2)
  assert(db:close())
end

--- Readiness is the actual command's open of the database, seen as the descriptor it holds on the file. The
--- parent holds its write lock until the child has reported cooperative failure.
local function test_signal_exits_cooperatively_with_an_incomplete_json_report(tmp: string)
  if sys.stat("/proc/self/fd") == nil then
    Test.skip("this host has no /proc to read the descriptors the command holds from")
    return
  end
  local path = tmp .. "/cache.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE untouched (value TEXT); BEGIN IMMEDIATE"))
  local started = Test.cosmic({ "cache", "trim", "compiles", path, "--since-ns", "0", "--json" },
    { timeout_ns = Child.FOREVER, cwd = tmp, stdout = "stream", stderr = "capture", process_group = false })
  local child <close> = assert(Child.start(started.argv, started.options))
  local output = assert(child.stdout_stream)
  local real = assert(sys.realpath(path))
  local opened = false
  local give_up = Clock.monotonic_ns() + Clock.seconds(5)
  while not opened and Clock.monotonic_ns() < give_up do
    for fd = 3, 40 do
      local target, _ = sys.readlink("/proc/" .. tostring(child.pid) .. "/fd/" .. tostring(fd))
      if target == real then opened = true end
    end
    if not opened then Poll.run(function() assert(Clock.sleep(Clock.ms(10))) end) end
  end
  if not opened then
    local stopped = assert(child:wait(Clock.seconds(5)))
    error("the command never opened the database: " .. (stopped.stderr or ""))
  end
  Poll.run(function() assert(Clock.sleep(Clock.ms(20))) end)
  local before = Clock.monotonic_ns()
  assert(child:stop())
  local result = assert(child:wait(Clock.seconds(5)))
  local elapsed = Clock.monotonic_ns() - before
  local report = assert(Stream.read_all(output))
  assert(result.code == 5 and not result.timed_out and elapsed < Clock.seconds(2), result.stderr)
  assert(assert(Json.check(report)) and report:find('"state":"failed"', 1, true) ~= nil, report)
  assert(not report:find('"digest"', 1, true) and not report:find('"fresh"', 1, true), report)
  assert(db:exec("ROLLBACK"))
  assert(db:close())
  assert(assert(Fs.status(path)).exists)
end

--- The project's build directory and the shared caches are listed with their paths and sizes, and `clean` removes
--- them, whether or not the project builds. `clean` leaves what cosmic did not make, and a path the user chose.
local function test_the_caches_are_listed_and_removed(tmp: string)
  local project, xdg = tmp .. "/project", assert(Fs.absolute(tmp)) .. "/xdg"
  local cosmic = xdg .. "/cosmic"
  assert(Fs.mkdirs(project))
  assert(Fs.write(project .. "/broken.tl", "this is not Teal"))
  for _, file in ipairs({ "zig/0.17.1-x86_64-linux-3581863e3cbcfd0f/zig", "zig-global/h/x", "notes/file" }) do
    assert(Fs.mkdirs(Fs.dirname(cosmic .. "/" .. file)))
    assert(Fs.write(cosmic .. "/" .. file, ("x"):rep(4096)))
  end
  assert(Fs.mkdirs(tmp .. "/chosen"))
  assert(Fs.write(tmp .. "/chosen/keep", "keep"))
  local env = Test.environment()
  env["XDG_CACHE_HOME"] = xdg
  env["COSMIC_BUILD_HOME"] = nil
  env["COSMIC_TREE"] = nil
  env["COSMIC_VERDICT_CACHE"] = assert(Fs.absolute(tmp .. "/chosen"))
  local own = assert(build_paths.directory(project, env))
  assert(Fs.mkdirs(own))
  assert(Fs.write(own .. "/build.db", ("y"):rep(2048)))
  local function ran(words: {string}): Child.Result
    local started = Test.cosmic(words, { cwd = project, env = env, stdout = "capture", stderr = "capture",
      timeout_ns = Clock.seconds(30) })
    return (assert(Child.run(started.argv, started.options)))
  end
  local listed = ran({ "cache" })
  local out = listed.stdout or ""
  assert(listed.code == 0, listed.stderr)
  assert(out:find("2 KiB  tree             " .. own .. "\n", 1, true) ~= nil, out)
  assert(out:find("2 KiB  tree/build.db    " .. own .. "/build.db\n", 1, true) ~= nil, out)
  assert(out:find("4 KiB  zig              " .. cosmic .. "/zig\n", 1, true) ~= nil, out)
  assert(out:find("$COSMIC_VERDICT_CACHE", 1, true) ~= nil and out:find("notes", 1, true) == nil, out)
  local json = ran({ "cache", "--json" })
  assert(json.code == 0 and (json.stdout or ""):find('{"bytes":2048,"name":"tree/build.db","path":' ..
      Json.quote(own .. "/build.db") .. "}\n", 1, true) ~= nil, json.stdout)
  local late = ran({ "cache", "--json", "clean" })
  assert(late.code == 2 and (late.stderr or ""):find("name the command first", 1, true) ~= nil, late.stderr)
  local wrong = ran({ "cache", "clean", "notes" })
  assert(wrong.code == 2 and (wrong.stderr or ""):find("no such cache: notes", 1, true) ~= nil, wrong.stderr)
  local near = ran({ "cache", "clean", "vendr" })
  assert(near.code == 2 and (near.stderr or ""):find("no such cache: vendr; did you mean vendor?; it takes tree, ", 1, true) ~= nil,
    near.stderr)
  -- While another run holds the build directory, nothing goes.
  local holding = assert(sys.open(own .. "/rebuild.lock", sys.O_RDWR | sys.O_CREAT, 0x180))
  assert(sys.flock(holding, "exclusive"))
  local busy = ran({ "cache", "clean" })
  assert(busy.code == 5 and busy.stdout == "" and (busy.stderr or ""):find("nothing was removed", 1, true) ~= nil, busy.stderr)
  assert(assert(Fs.status(cosmic .. "/zig")).exists)
  assert(sys.close(holding))
  -- Nor does one that a process has open, with no lock on it, as a tool left running does.
  local reading = assert(sys.open(own .. "/build.db", sys.O_RDONLY))
  local used = ran({ "cache", "clean", "tree" })
  assert((used.stderr or ""):find("the running process " .. tostring(sys.getpid()) .. " uses it, so it stays", 1, true) ~= nil, used.stderr)
  assert(assert(Fs.status(own .. "/build.db")).exists)
  assert(sys.close(reading))
  local cleaned = ran({ "cache", "clean" })
  assert(cleaned.code == 0, cleaned.stderr)
  assert((cleaned.stdout or ""):find("removed " .. own .. "\n", 1, true) ~= nil, cleaned.stdout)
  assert(not assert(Fs.status(own)).exists and not assert(Fs.status(cosmic .. "/zig")).exists)
  assert(assert(Fs.read(cosmic .. "/notes/file")) == ("x"):rep(4096))
  assert(assert(Fs.read(tmp .. "/chosen/keep")) == "keep")
  assert(assert(Fs.status(project .. "/broken.tl")).exists)
end
