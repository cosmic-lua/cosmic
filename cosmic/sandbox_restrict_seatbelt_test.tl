--- [`Sandbox.restrict`] on macOS (cosmic/sandbox/init.tl), which holds the
--- running process by a Seatbelt profile ([`Seatbelt.compile`]) applied in
--- it (core/sandbox_rules.c's `restrict_self`). Restricting is for good, so every
--- case restricts a child of this program (`cosmic -e`, started past its
--- launcher), which prints what it could and could not do and ends; the
--- test reads that. macOS alone has Seatbelt, and no `requires` name stands
--- for it, so every case but that of a store in WAL mode calls
--- [`Test.skip`] on any other host, where Landlock and seccomp hold the
--- process (cosmic/sandbox_restrict_test.tl). The chunk a case gives a child
--- is checked there first.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local build_paths = require("internal.build.paths")
local Net = require("cosmic.net")
local sys = require("cosmic.sys")
local Proc = require("cosmic.proc")
-- The child loads these from the store; cosmic.csv, which only the child below requires, in its body and after the
-- restriction, is in the closure all the same.
local Sandbox = require("cosmic.sandbox")
local _sqlite = require("cosmic.sqlite")
local _store = require("cosmic.store")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")
local Test = require("cosmic.test")
local SeatbeltFixture = require("internal.build.seatbelt_fixture")
local Fake = require("cosmic.fake")
-- The fake a case leaves running.
local _ = require("internal.build.sandbox_restrict_fake")

--- The program is this one, which a test starts only with `tool`; its
--- temporary directory is the test's own.
Test.policy{
  profiles = { "cosmic", "system" },
  grants = { { path = "o/bin", letters = "rx" } },
  env = { "HOME", "TMPDIR" },
}

--- What a restriction of a process a profile holds already returns.
local HELD <const> = "nil sandbox: restrict: this process is held by a Seatbelt profile " ..
  "already, one it applied or was started under: macOS applies one profile to a process " ..
  "and refuses a second"

--- What a refused path fails with under Seatbelt: EPERM.
local DENIED <const> = "Operation not permitted"

--- What the child runs first: the modules it uses, loaded before it is
--- restricted, and the helpers that report. `say(name, ...)` prints
--- `name=` and its values; `reads(path)` is what a file holds or why it
--- cannot be read.
local PRELUDE <const> = [[
local sys = require("cosmic.sys")
local Sandbox = require("cosmic.sandbox")
local Child = require("cosmic.child")
local Store = require("cosmic.store")
local function say(name: string, ...: any)
  local words: mut {string} = {}
  for i = 1, select("#", ...) do words[#words + 1] = tostring((select(i, ...))) end
  print(name .. "=" .. table.concat(words, " "))
end
local function reads(path: string): string
  local fd, why = sys.open(path, sys.O_RDONLY)
  if fd == nil then return "denied: " .. why end
  local data, _ = sys.read(fd, 100)
  local _, _ = sys.close(fd)
  return data or ""
end
--- A limit as "soft hard", or "none" where it cannot be read.
local function limit(resource: integer): string
  local held = sys.getrlimit(resource)
  if held == nil then return "none" end
  return tostring(held.soft) .. " " .. tostring(held.hard)
end
local _, _, _, _ = Child, Store.alone, reads, limit
]]

--- What a child said: its lines, `name=value`, by name, and all of it.
local record Said
  lines: mut {string:string}
  raw: string
end

--- Runs `chunk`, after `PRELUDE`, in a child of this program, and returns
--- what it printed, once it has ended well.
local function in_child(chunk: string): Said
  local started = Test.cosmic({ "-e", PRELUDE .. chunk }, {
    env = Test.environment(), stdout = "capture", stderr = "stdout",
    timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  local said: Said = { lines = {}, raw = result.stdout or "" }
  for line in said.raw:gmatch("[^\n]+") do
    local name, value = line:match("^([%w_]+)=(.*)$")
    if name ~= nil and value ~= nil then said.lines[name] = value end
  end
  assert(result.code == 0, "the child exited with code " .. tostring(result.code) .. ": " .. said.raw)
  return said
end

--- [`in_child`] on macOS; elsewhere the chunk is checked and the test ends.
local function held_child(chunk: string): Said
  SeatbeltFixture.macos_only_chunk(PRELUDE .. chunk, "a process")
  return in_child(chunk)
end

local function test_a_granted_file_is_read_and_another_is_refused(tmp: string)
  assert(Fs.mkdirs(tmp .. "/granted"))
  assert(Fs.mkdirs(tmp .. "/other"))
  assert(Fs.write(tmp .. "/granted/a", "alpha"))
  assert(Fs.write(tmp .. "/other/b", "beta"))
  local said = held_child(string.format([[
do local ok, trouble = Sandbox.restrict({ grants = { { path = %q, letters = "r" } } }); say("restrict", ok, if trouble == nil then "" else tostring(trouble) end) end
say("granted", reads(%q))
say("other", reads(%q))
]], tmp .. "/granted", tmp .. "/granted/a", tmp .. "/other/b"))
  assert(said.lines["restrict"] == "true ", said.raw)
  assert(said.lines["granted"] == "alpha", said.raw)
  assert(said.lines["other"] == "denied: " .. DENIED, said.raw)
end

--- A `u` grant lets the restricted process connect to the socket it names,
--- and to no other socket.
--- The sockets are in a directory of /private/tmp: a test's own under
--- /private/var/folders can pass the 103 bytes a socket's path may take.
local function test_a_u_grant_connects_to_its_socket_and_no_other()
  local function chunk(real: string): string
    return string.format([[
local Net = require("cosmic.net")
local function reach(path: string): string
  local conn, why = Net.connect(Net.unix(path))
  if conn == nil then return "refused: " .. tostring(why) end
  local _, _ = conn:close()
  return "connected"
end
do local ok, trouble = Sandbox.restrict({ grants = { { path = %q, letters = "u" } } }); say("restrict", ok, if trouble == nil then "" else tostring(trouble) end) end
say("granted", reach(%q))
say("linked", reach(%q))
say("other", reach(%q))
]], real .. "/a.sock", real .. "/a.sock", real:sub(9) .. "/a.sock", real .. "/b.sock")
  end
  SeatbeltFixture.macos_only_chunk(PRELUDE .. chunk("/private/tmp"), "a process")
  local real = assert(sys.mkdtemp("/private/tmp/u-grant-XXXXXX"))
  local granted = assert(Net.listen(Net.unix(real .. "/a.sock"), { timeout_ns = Clock.seconds(1) }))
  local other = assert(Net.listen(Net.unix(real .. "/b.sock"), { timeout_ns = Clock.seconds(1) }))
  local said = in_child(chunk(real))
  assert(granted:close())
  assert(other:close())
  assert(Fs.remove_tree(real))
  assert(said.lines["restrict"] == "true ", said.raw)
  assert(said.lines["granted"] == "connected", said.raw)
  assert(said.lines["linked"] == "connected", said.raw)
  assert(assert(said.lines["other"]):find("^refused: ") ~= nil and assert(said.lines["other"]):find(DENIED, 1, true) ~= nil, said.raw)
end

--- A restricted process starts this program again: its file and, for a portable start, the core unpacked from it
--- ([`sys.core_path`]) are granted beside the policy, read and run. The second start goes through the launcher, a
--- shell script ("programs" runs /bin/sh), which
--- runs the core from the cache by name only where its default leaf under HOME is warm and stamped (as the first
--- start just left it); a start that is no portable one runs as its own core and is skipped.
local function test_the_restricted_process_starts_this_program_again()
  local said = held_child([[
local Proc = require("cosmic.proc")
local program = assert(Proc.executable())
say("core", sys.core_path() ~= program)
do local ok, trouble = Sandbox.restrict({ grants = { { profile = "system" }, { profile = "programs" }, { calls = "fork" } } }); say("restrict", ok, if trouble == nil then "" else tostring(trouble) end) end
local result, why = Child.run({ program, "-e", "print(6 * 7)" }, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture" })
if result ~= nil then say("again", result.ok, result.stdout, result.stderr) else say("again", nil, tostring(why)) end
]])
  if said.lines["core"] ~= "true" then
    Test.skip("this program runs as its own core: no portable start")
  end
  assert(said.lines["restrict"] == "true ", said.raw)
  assert(assert(said.lines["again"]):find("^true 42") ~= nil, said.raw)
end

--- The child of the test below: restricted, it loads a module from the store, which it had not loaded before. A module of
--- this one's closure that nothing at its top level requires, so that the check that it is not loaded yet cannot pass
--- vacuously.
test_child.register("store after restriction", function(_args: {string}): integer
  print("before=" .. tostring(package.loaded["cosmic.csv"] == nil))
  local restricted, why = Sandbox.restrict({})
  print("restrict=" .. tostring(restricted) .. " " .. (if why == nil then "" else tostring(why) end))
  local Csv = require("cosmic.csv")
  local rows = assert(Csv.decode("a,b"))
  print("loaded=true " .. assert(assert(rows[1])[2]))
  return 0
end)

local function test_the_store_loads_a_module_after_the_restriction(tmp: string)
  SeatbeltFixture.macos_only("a process")
  local started = Test.cosmic(test_child.words(tmp, "cosmic.sandbox_restrict_seatbelt_test", "store after restriction"), {
    env = Test.environment(), stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  local out = result.stdout or ""
  assert(result.code == 0, out)
  assert(out:find("before=true\n", 1, true) ~= nil and out:find("restrict=true \n", 1, true) ~= nil, out)
  assert(out:find("loaded=true b\n", 1, true) ~= nil, out)
end

--- The child of the test below: what it learns of the test's process, whose pid it is given, before and after it is
--- restricted, and of its own after.
test_child.register("process seen", function(args: {string}): integer
  local parent = assert(math.tointeger(tonumber(args[1])))
  local function seen(name: string, pid: integer)
    local path, _, errno, listed = testing.process_seen(pid)
    print(name .. "=" .. tostring(path ~= nil) .. " " .. tostring(errno) .. " " .. tostring(listed))
  end
  seen("before", parent)
  local restricted, why = Sandbox.restrict({})
  print("restrict=" .. tostring(restricted) .. " " .. (if why == nil then "" else tostring(why) end))
  seen("other", parent)
  seen("own", Proc.pid())
  return 0
end)

--- A restricted process is refused the path of another process's program (proc_pidpath) and finds it in no list of
--- every pid (proc_listallpids), though it found both before: the profile denies `process-info*` but for itself
--- (cosmic/sandbox/seatbelt.tl), which `(deny default)` alone does not.
local function test_another_process_is_not_seen_by_a_restricted_process(tmp: string)
  SeatbeltFixture.macos_only("a process")
  local started = Test.cosmic(test_child.words(tmp, "cosmic.sandbox_restrict_seatbelt_test", "process seen",
    { tostring(Proc.pid()) }), { env = Test.environment(), stdout = "capture", stderr = "stdout",
      timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  local out = result.stdout or ""
  assert(result.code == 0, out)
  assert(out:find("before=true nil true\n", 1, true) ~= nil and out:find("restrict=true \n", 1, true) ~= nil, out)
  -- EPERM: the profile's refusal, not a pid that is gone, which `before` rules out.
  assert(out:find("other=false 1 false\n", 1, true) ~= nil, out)
  assert(out:find("own=true nil", 1, true) ~= nil, out)
end

--- A process that restricts itself with a mark is found by it, as a
--- program started under a policy is.
local function test_a_mark_finds_a_process_that_restricted_itself()
  local mark = assert(Sandbox.mark())
  local chunk = PRELUDE .. string.format([[
assert(Sandbox.restrict({ setup = { mark = %q } }))
assert(require("cosmic.clock").sleep(60000000000))
]], mark)
  SeatbeltFixture.macos_only_chunk(chunk, "a process")
  local started = Test.cosmic({ "-e", chunk }, { env = Test.environment(), stdout = "capture", stderr = "stdout",
    timeout_ns = Clock.seconds(20) })
  local child = assert(Child.start(started.argv, started.options))
  local ended = 0
  local deadline = Clock.monotonic_ns() + Clock.seconds(20)
  while ended == 0 and Clock.monotonic_ns() < deadline do
    ended = assert(Sandbox.end_marked(mark))
    if ended == 0 then assert(Clock.sleep(Clock.ms(20))) end
  end
  local result = assert(child:wait())
  assert(ended > 0 and result.signal == sys.SIGKILL, tostring(ended) .. " ended: " .. (result.stdout or ""))
end

local function test_a_second_restriction_is_refused()
  local said = held_child([[
do local ok, trouble = Sandbox.restrict({}); say("first", ok, if trouble == nil then "" else tostring(trouble) end) end
do local ok, trouble = Sandbox.restrict({}); say("second", ok, if trouble == nil then "" else tostring(trouble) end) end
]])
  assert(said.lines["first"] == "true ", said.raw)
  assert(said.lines["second"] == HELD, said.raw)
end

local function test_a_child_under_a_policy_is_refused_after_the_restriction()
  local said = held_child([[
do local ok, trouble = Sandbox.restrict({ grants = { { profile = "system" } } }); say("restrict", ok, if trouble == nil then "" else tostring(trouble) end) end
local started, why = Child.start({ "/bin/cat" }, { timeout_ns = Child.FOREVER, policy = { grants = { { profile = "system" } } },
  stdin = "null" })
say("policy", started ~= nil, why)
]])
  assert(said.lines["restrict"] == "true ", said.raw)
  assert(assert(said.lines["policy"]):find("^false ") and assert(said.lines["policy"]):find(
    "this process is held by a Seatbelt profile, one it applied (Sandbox.restrict)", 1, true), said.raw)
end

--- Every refusal comes before anything is applied: each child here is
--- refused and never restricted, so a later restriction still holds, and a
--- file no grant names is still read until then.
local function test_what_cannot_be_held_is_refused_before_anything_is_applied(tmp: string)
  assert(Fs.write(tmp .. "/free", "free"))
  assert(Fs.write(tmp .. "/held", "held"))
  local said = held_child(string.format([[
do local ok, trouble = Sandbox.restrict({ grants = { { calls = "nest" } } }); say("nest", ok, if trouble == nil then "" else tostring(trouble) end) end
say("free", reads(%q))
local fd = assert(sys.open(%q, sys.O_RDONLY))
say("fd", fd)
do local ok, trouble = Sandbox.restrict({}); say("unnamed", ok, if trouble == nil then "" else tostring(trouble) end) end
assert(sys.close(fd))
local running = assert(Child.start({ "/bin/sleep", "30" }, { timeout_ns = Child.FOREVER, process_group = false }))
do local ok, trouble = Sandbox.restrict({}); say("child", ok, if trouble == nil then "" else tostring(trouble) end) end
assert(running:close())
say("still", reads(%q))
]], tmp .. "/free", tmp .. "/held", tmp .. "/free"))
  assert(assert(said.lines["nest"]):find("^nil sandbox: restrict: calls \"nest\""), said.raw)
  assert(said.lines["free"] == "free" and said.lines["still"] == "free", said.raw)
  assert(said.lines["unnamed"] == "nil sandbox: restrict: descriptor " .. assert(said.lines["fd"]) ..
      " is open and not named in fds: close it, or name it to keep it", said.raw)
  assert(assert(said.lines["child"]):find("^nil sandbox: restrict: this process has a child, pid %d+, not waited for"),
    said.raw)
end

local function test_a_named_descriptor_is_kept_and_its_path_is_not(tmp: string)
  assert(Fs.write(tmp .. "/f", "held"))
  local said = held_child(string.format([[
local fd = assert(sys.open(%q, sys.O_RDONLY))
do local ok, trouble = Sandbox.restrict({}, { fds = { fd } }); say("named", ok, if trouble == nil then "" else tostring(trouble) end) end
say("through", assert(sys.read(fd, 10)))
say("after", reads(%q))
]], tmp .. "/f", tmp .. "/f"))
  assert(said.lines["named"] == "true ", said.raw)
  assert(said.lines["through"] == "held", said.raw)
  assert(said.lines["after"] == "denied: " .. DENIED, said.raw)
end

--- A database in WAL mode, attached and searched first, keeps its log
--- open for writing: the restriction is refused, on every platform, before
--- anything is applied, and the store still reads it.
local function test_an_attached_database_in_wal_mode_refuses_the_restriction(tmp: string)
  local said = in_child(string.format([[
local Sqlite = require("cosmic.sqlite")
local copy = %q .. "/copy.db"
local source = assert(sys.open(%q, sys.O_RDONLY))
local target = assert(sys.open(copy, sys.O_WRONLY | sys.O_CREAT, 420))
while true do
  local piece, _ = sys.read(source, 65536)
  if piece == nil or piece == "" then break end
  assert(sys.write(target, piece))
end
local _, _ = sys.close(source)
local _, _ = sys.close(target)
local db = assert(Sqlite.open(copy, { writable = true }))
local rows = assert(db:rows("PRAGMA journal_mode=WAL"))
say("mode", assert(rows[1]):text(1))
assert(db:close())
assert(Store.attach(copy, { unchecked_bytecode = true }))
do local ok, trouble = Sandbox.restrict({}); say("restrict", ok, if trouble == nil then "" else tostring(trouble) end) end
local Csv = require("cosmic.csv")
say("loaded", true, assert(assert(Csv.decode("a,b"))[1])[2])
]], tmp, build_paths.resolve(".").projection))
  assert(said.lines["mode"] == "wal", said.raw)
  assert(assert(said.lines["restrict"]):find("^nil sandbox: restrict: the store's database .*copy%.db " ..
      "is in WAL mode"), said.raw)
  assert(said.lines["loaded"] == "true b", said.raw)
end

--- A process a policy's profile holds, started by [`Child.start`], is
--- refused a restriction before any limit of it is lowered.
local function test_a_child_under_a_policy_is_refused_a_restriction()
  local chunk = [[
local sys = require("cosmic.sys")
local Sandbox = require("cosmic.sandbox")
local function soft(): integer
  local held = sys.getrlimit(sys.RLIMIT_NOFILE)
  if held == nil then return -1 end
  return held.soft
end
local before = soft()
local ok, why = Sandbox.restrict({ limits = { open_files = 17 } })
print(tostring(ok) .. " " .. (if why == nil then "" else tostring(why) end))
print(soft() == before)
]]
  SeatbeltFixture.macos_only_chunk(chunk, "a process")
  local result, why = Child.run({ (assert(Proc.executable())), "-e", chunk }, {
    policy = { grants = { { profile = "system" } } }, stdout = "capture", stderr = "capture",
    stdin = "null", timeout_ns = Clock.seconds(60) })
  assert(result, why)
  assert(result.ok and result.stdout == HELD .. "\ntrue\n",
    string.format("%q %q", result.stdout or "", result.stderr or ""))
end

--- A program started without a policy after the restriction is held by
--- the process's own profile.
local function test_a_child_started_without_a_policy_is_held_by_the_profile(tmp: string)
  assert(Fs.write(tmp .. "/granted", "granted-bytes"))
  assert(Fs.write(tmp .. "/other", "other-bytes"))
  local said = held_child(string.format([[
do local ok, trouble = Sandbox.restrict({
  grants = { { profile = "system" }, { profile = "programs" }, { path = %q, letters = "r" }, { calls = "fork" } } }); say("restrict", ok, if trouble == nil then "" else tostring(trouble) end) end
local granted, _ = Child.run({ "/bin/cat", %q }, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture" })
if granted ~= nil then say("granted", granted.ok, granted.stdout) else say("granted", nil, nil) end
local other, _ = Child.run({ "/bin/cat", %q }, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture" })
if other ~= nil then say("other", other.ok, other.stdout, other.stderr) else say("other", nil, nil, nil) end
]], tmp .. "/granted", tmp .. "/granted", tmp .. "/other"))
  assert(said.lines["restrict"] == "true ", said.raw)
  assert(said.lines["granted"] == "true granted-bytes", said.raw)
  assert(assert(said.lines["other"]):find("^false ") ~= nil and assert(said.lines["other"]):find(DENIED, 1, true) ~= nil and
      not assert(said.lines["other"]):find("other-bytes", 1, true), said.raw)
end

--- Puts a copy of ps that runs at `path`. macOS 27 kills one that has the
--- system's own signature, and macOS 15 one that is signed anew: so the copy
--- is signed anew only where the plain one does not run.
local function copy_ps(path: string)
  local program = assert(Fs.read("/bin/ps"))
  assert(Fs.write(path, program, tonumber("755", 8)))
  local plain, _ = Child.run({ path, "-p", tostring(Proc.pid()) }, {
    timeout_ns = Child.FOREVER, stdout = "null", stderr = "null" })
  if plain ~= nil and plain.ok then return end
  -- The write puts a new file there: the kernel remembers what it refused of the old one.
  assert(Fs.write(path, program, tonumber("755", 8)))
  local signed = assert(Child.run({ "/usr/bin/codesign", "--force", "--sign", "-", path }, {
    timeout_ns = Child.FOREVER, stdout = "null", stderr = "capture" }))
  assert(signed.ok, signed.stderr)
end

--- A restricted process cannot list, or read the command line of, any
--- process but its own: a copy of ps (a setuid one does not run under a
--- profile) reads its own line through kern.proc and finds nothing for
--- the test's pid, which it read before, or for the list of all.
local function test_other_processes_are_hidden_from_a_restricted_process(tmp: string)
  local chunk = string.format([[
local function ps(argv: {string}): string
  local got, why = Child.run(argv, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture" })
  if got == nil then return "failed " .. tostring(why) end
  return tostring(got.code) .. " " .. ((got.stdout or ""):gsub("%%s+", " "))
end
say("before", ps({ %q, "-p", %q, "-o", "pid=" }))
do local ok, trouble = Sandbox.restrict({
  grants = { { profile = "system" }, { profile = "programs" }, { path = %q, letters = "rx" }, { calls = "fork" } } }); say("restrict", ok, if trouble == nil then "" else tostring(trouble) end) end
say("other", ps({ %q, "-p", %q, "-o", "pid=,command=" }))
say("all", ps({ %q, "-A", "-o", "pid=" }))
say("own", ps({ "/bin/sh", "-c", "exec " .. %q .. " -p $$ -o comm=" }))
]], tmp .. "/ps", tostring(Proc.pid()), tmp, tmp .. "/ps", tostring(Proc.pid()), tmp .. "/ps", tmp .. "/ps")
  SeatbeltFixture.macos_only_chunk(PRELUDE .. chunk, "a process")
  copy_ps(tmp .. "/ps")
  local said = in_child(chunk)
  local pid = tostring(Proc.pid())
  assert(said.lines["before"] == "0  " .. pid .. " " or said.lines["before"] == "0 " .. pid .. " ", said.raw)
  assert(said.lines["restrict"] == "true ", said.raw)
  local other, all, own = assert(said.lines["other"]), assert(said.lines["all"]), assert(said.lines["own"])
  -- ps finds no process it may read, and prints nothing; it ends 0.
  assert(other:find("^%d+ $") ~= nil, said.raw)
  assert(all:find("^%d+ $") ~= nil, said.raw)
  assert(own:find("^0 .*ps $") ~= nil, said.raw)
end

--- A restricted process cannot read the environment another process of
--- its user started with, where a key the other has not yet moved off
--- that memory sits (Env.hide; the agent moves its keys only once its
--- code runs). A copy of ps reads a process's start through
--- kern.procargs2, `-ww` so no width cuts the line: before the
--- restriction it finds the key in the environment of a fake started
--- with it, and after, nothing; it still finds the key in its own.
local function test_another_process_s_environment_is_hidden_from_a_restricted_process(tmp: string)
  local key = "sk-cosmic-test-" .. tostring(Proc.pid())
  local function chunk(pid: integer): string
    return string.format([[
local function ps(argv: {string}): string
  local got, why = Child.run(argv, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture" })
  if got == nil then return "failed " .. tostring(why) end
  return tostring(got.code) .. " " .. ((got.stdout or ""):gsub("%%s+", " "))
end
local key, program, pid = %q, %q, %q
local function finds(line: string): string return tostring(line:find(key, 1, true) ~= nil) .. " " .. line end
say("before", finds(ps({ program, "-E", "-ww", "-p", pid, "-o", "command=" })))
do local ok, trouble = Sandbox.restrict({
  grants = { { profile = "system" }, { profile = "programs" }, { path = %q, letters = "rx" }, { calls = "fork" } } }); say("restrict", ok, if trouble == nil then "" else tostring(trouble) end) end
say("after", finds(ps({ program, "-E", "-ww", "-p", pid, "-o", "command=" })))
say("own", finds(ps({ "/bin/sh", "-c", "COSMIC_TEST_KEY=" .. key .. " exec " .. program .. " -E -ww -p $$ -o command=" })))
]], key, tmp .. "/ps", tostring(pid), tmp)
  end
  SeatbeltFixture.macos_only_chunk(PRELUDE .. chunk(Proc.pid()), "a process")
  copy_ps(tmp .. "/ps")
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.sandbox_restrict_fake"))
  local sleeper <close> = assert(Child.start({ probe, "sleep-forever" }, { timeout_ns = Child.FOREVER,
    env = { COSMIC_TEST_KEY = key } }))
  local said = in_child(chunk(sleeper.pid))
  local _, _ = sleeper:stop(sys.SIGKILL)
  local _, _ = sleeper:wait()
  -- The read works unheld, and on itself held, so its failure on the
  -- other process after is the restriction's.
  assert(assert(said.lines["before"]):find("^true 0 ") ~= nil, said.raw)
  assert(said.lines["restrict"] == "true ", said.raw)
  assert(assert(said.lines["after"]):find("^false %d+ ") ~= nil, said.raw)
  assert(assert(said.lines["own"]):find("^true 0 ") ~= nil, said.raw)
end

--- A policy with no limits is given a child's defaults: 1024 open files and
--- no core dump, each only ever lowered.
local function test_a_child_s_default_limits_hold_the_process()
  local said = held_child([[
local nofile = assert(sys.getrlimit(sys.RLIMIT_NOFILE))
say("before", nofile.soft >= 1024 and nofile.hard >= 1024)
do local ok, trouble = Sandbox.restrict({}); say("restrict", ok, if trouble == nil then "" else tostring(trouble) end) end
say("nofile", limit(sys.RLIMIT_NOFILE))
say("core", limit(sys.RLIMIT_CORE))
]])
  assert(said.lines["restrict"] == "true ", said.raw)
  if said.lines["before"] == "true" then
    assert(said.lines["nofile"] == "1024 1024", said.raw)
  end
  assert(said.lines["core"] == "0 0", said.raw)
end
