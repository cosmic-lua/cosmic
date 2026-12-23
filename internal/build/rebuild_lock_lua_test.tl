--- The rebuild lock between processes, as two runs in one checkout meet
--- it: another process of this program holds or asks for it, the way a
--- tool from before the flock does (its SQLite half alone) or the way
--- this one does ([`rebuild_lock.take`]), and a child a holder hands it
--- to goes on under it. A process's own fcntl locks never conflict with
--- one another, and closing any descriptor of the file drops them, so
--- these ask from another process, this program running a chunk; those
--- where `cosmic test`, or a write of the projection, takes it are
--- internal/build/rebuild_lock_tool_test.tl's, and the rest
--- `rebuild_lock_test.tl`'s.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Clock = require("cosmic.clock")
local Zig = require("internal.build.zig")
local rebuild_lock = require("internal.build.rebuild_lock")
local support = require("internal.build.test_support_fixture")
local await = require("internal.build.await_fixture").await

--- The program itself, which holds the lock against this process,
--- started only to run a chunk (`lua`).
Test.policy{ profiles = { "cosmic" } }

--- Asks for the lock of the tree at the first `%q` as a tool from
--- before the flock does, and prints "held" or "busy". A holder keeps
--- it for the `%d` nanoseconds, or until its standard input ends when
--- that is negative, then writes let-go in its build directory, still
--- holding it, and exits.
local old_tool = [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local root = %q
local dir = require("internal.build.paths").required(root)
local db = assert(Sqlite.open(dir .. "/rebuild.lock", { writable = true }))
assert(db:exec("PRAGMA busy_timeout = 0"))
local begun, _ = db:exec("BEGIN IMMEDIATE")
if not begun then
  print("busy")
  return
end
print("held")
local hold_ns = %d
if hold_ns < 0 then local _, _ = Fs.take(Fs.stdin, 1) else local _, _ = Clock.sleep(hold_ns) end
assert(Fs.write(dir .. "/let-go", ""))
]]

--- The same, as this tool does.
local new_tool = [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local root = %q
local dir = require("internal.build.paths").required(root)
local taken = require("internal.build.rebuild_lock").take(root, 0)
print(taken)
if taken ~= "held" then return end
local hold_ns = %d
if hold_ns < 0 then local _, _ = Fs.take(Fs.stdin, 1) else local _, _ = Clock.sleep(hold_ns) end
assert(Fs.write(dir .. "/let-go", ""))
]]

--- Waits for the lock of the tree at `%q`, having said that it asks, and prints what it took.
local waiter = [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local root = %q
local lock = require("internal.build.rebuild_lock")
print("asking")
print((lock.take(root, Clock.seconds(20))))
local _, _ = Fs.take(Fs.stdin, 1)
]]

--- Takes the lock of the tree at `%q`, sets its build directory aside once another run has had time to wait, as
--- `cosmic cache clean` does, and where `%s` is true makes another, with a lock file.
local cleaner = [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local root = %q
local dir = require("internal.build.paths").required(root)
assert(require("internal.build.rebuild_lock").take(root, 0) == "held")
print("held")
assert(Clock.sleep(Clock.ms(300)))
assert(Fs.mkdirs(dir .. ".next"))
assert(Fs.write(dir .. ".next/rebuild.lock", ""))
assert(Fs.rename(dir, dir .. ".pruning-1"))
-- A run that asks only now may have made the directory first.
if %s then local _, _ = Fs.rename(dir .. ".next", dir) end
]]

--- Asks once for the flock of the lock file of the tree at `%q`, as a
--- run taking the lock asks first, and prints "taken" or "refused".
local probe = [[
local sys = require("cosmic.sys")
local fd = assert(sys.open(require("internal.build.paths").required(%q) .. "/rebuild.lock", sys.O_RDWR, 0))
local locked, _ = sys.flock(fd, "exclusive")
if locked then print("taken") else print("refused") end
]]

--- A process of this program running `script` against the tree at
--- `root`, holding what it takes for `hold_ns` (until its standard input
--- ends, by default), and the first line it printed.
local function start(script: string, root: string, hold_ns?: integer): Child.Handle, string
  local started = Test.cosmic({ "-e", script:format(root, hold_ns or -1) },
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
  local child = assert(Child.start(started.argv, started.options))
  local line, trouble = Stream.lines(assert(child.stdout_stream)):next()
  if line == nil or line == false then error(tostring(trouble)) end
  return child, line
end

--- Lets `child` go and waits for it to exit.
local function finish(child: Child.Handle)
  assert(assert(child.stdin_stream):close())
  local result = assert(child:wait(Clock.seconds(30)))
  assert(result.ok, result.stderr)
end

--- What `probe` printed.
local function probed(root: string): string
  local child, said = start(probe, root)
  finish(child)
  return said
end

local function tree(tmp: string): string
  local root = tmp .. "/tree"
  assert(support.build_dir(root))
  return root
end

--- A tool from before the flock takes only the SQLite half, an fcntl
--- lock: this tool still waits for it, letting its own flock go when it
--- gives up, and keeps that tool out once it holds the lock itself.
local function test_a_tool_holding_only_the_sqlite_lock_is_excluded(tmp: string)
  local root = tree(tmp)
  local old, said = start(old_tool, root)
  assert(said == "held", said)
  local taken, trouble = rebuild_lock.take(root, 0)
  assert(taken == "busy", tostring(taken) .. " " .. trouble)
  taken, trouble = rebuild_lock.take(root, 50)
  assert(taken == "busy", tostring(taken) .. " " .. trouble)
  finish(old)
  local other, other_said = start(new_tool, root)
  finish(other)
  assert(other_said == "held", "a run kept out still holds the lock: " .. other_said)
  taken, trouble = rebuild_lock.take(root, 0)
  assert(taken == "held", tostring(taken) .. " " .. trouble)
  local late, late_said = start(old_tool, root)
  finish(late)
  local flock = probed(root)
  rebuild_lock.release()
  assert(late_said == "busy", "a tool from before the flock took the lock " ..
      "this one held")
  assert(flock == "refused", "the holder does not hold the flock")
  assert(probed(root) == "taken", "the flock outlived the release")
end

--- Two runs of this tool exclude one another, whichever holds the lock.
local function test_two_holders_exclude_one_another(tmp: string)
  local root = tree(tmp)
  local other, said = start(new_tool, root)
  assert(said == "held", said)
  local taken, trouble = rebuild_lock.take(root, 0)
  assert(taken == "busy", tostring(taken) .. " " .. trouble)
  finish(other)
  taken, trouble = rebuild_lock.take(root, 0)
  assert(taken == "held", tostring(taken) .. " " .. trouble)
  local late, late_said = start(new_tool, root)
  finish(late)
  rebuild_lock.release()
  assert(late_said == "busy", "another run took the lock this one held")
end

--- A run waiting for the lock takes it once its holder lets go, of
--- either kind, before the wait is out, and not before: the holder's
--- let-go, written before it lets go, is there by then.
local function test_a_waiting_run_takes_the_lock_once_let_go(tmp: string)
  local root = tree(tmp)
  for _, script in ipairs({ old_tool, new_tool }) do
    local holder, said = start(script, root, Clock.seconds(1))
    assert(said == "held", said)
    local taken, trouble = rebuild_lock.take(root, Clock.seconds(20))
    local let_go = assert(Fs.status(support.build_dir(root) .. "/let-go")).exists
    rebuild_lock.release()
    finish(holder)
    assert(taken == "held", tostring(taken) .. " " .. trouble)
    assert(let_go == true, "took the lock while its holder held it")
    assert(Fs.remove(support.build_dir(root) .. "/let-go"))
  end
end

--- Asks for the lock of the tree at the first `%q` by [`rebuild_lock.hold`]
--- as the role `%q`, and prints what it returned.
local holding = [[
local held, trouble = require("internal.build.rebuild_lock").hold(%q, %q, "probe")

print(tostring(held) .. " " .. trouble)
]]

--- A process asking for the lock by `hold` as `role`, with the lock of
--- `root` handed to it, its stdout and stderr to `output`.
local function start_handed(root: string, role: string, output: string): Child.Handle
  local fd = assert(Fs.open_write(output)):release()
  local env = Test.environment()
  env.COSMIC_REBUILD_LOCK_HANDED = support.build_dir(root) .. "/./rebuild.lock" -- checked: map_field
  local started = Test.cosmic({ "-e", holding:format(root, role) },
    { timeout_ns = Child.FOREVER, env = env, stdout = fd, stderr = fd, process_group = true })
  local h = assert(Child.start(started.argv, started.options))
  assert(Fs.close(fd))
  return h
end

--- A write of the projection by a child of the lock's holder, handed
--- the lock (as a boot's bridge is by the boot), goes on at once under
--- its parent's hold, which it could never take itself; a `cosmic test`
--- run handed it waits all the same, so a variable a user set, or one
--- left over, never lets two runs of the tests in at once.
local function test_a_handed_lock_lets_a_write_on_but_not_a_test_run(tmp: string)
  local root = tree(tmp)
  assert(rebuild_lock.take(root, 0, "test") == "held")
  local write = start_handed(root, "write", tmp .. "/write.out")
  local written, write_trouble = write:wait(Clock.seconds(20))
  local test_run = start_handed(root, "test", tmp .. "/test.out")
  local ok, failure = pcall(await, "the test run to wait", function(): boolean
    local got, _ = Fs.read(tmp .. "/test.out")
    local text = got or ""
    return text:find("waiting for it", 1, true) ~= nil
  end, Clock.seconds(20))
  local running, _ = test_run:try_wait()
  rebuild_lock.release()
  local ran = assert(test_run:wait(Clock.seconds(20)))
  local write_text = tostring((assert(Fs.read(tmp .. "/write.out"))))
  local test_text = tostring((assert(Fs.read(tmp .. "/test.out"))))
  assert(written ~= nil and written.ok, tostring(write_trouble) .. "\n" .. write_text)
  assert(write_text == "false \n", write_text)
  assert(ok, tostring(failure) .. "\n" .. test_text)
  assert(running ~= nil and not running.finished, "a handed test run went on:\n" .. test_text)
  assert(ran.ok and test_text:find("\ntrue \n$") ~= nil, test_text)
end

--- A run whose build directory is set aside while it waits for the lock holds the lock of the directory that is there
--- after: one it makes, or one another run made. Where it is slow to ask, it asks in that directory, and the wait is not
--- tested.
local function test_a_wait_that_ends_in_a_removed_directory_takes_the_lock_of_the_next(tmp: string)
  for _, remade in ipairs({ false, true }) do
    local root = tree(tmp .. "/" .. tostring(remade))
    local dir = support.build_dir(root)
    assert(rebuild_lock.take(root, 0) == "held")
    local started = Test.cosmic({ "-e", waiter:format(root) },
      { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
    local child = assert(Child.start(started.argv, started.options))
    local said = Stream.lines(assert(child.stdout_stream))
    assert(said:next() == "asking")
    assert(Clock.sleep(Clock.ms(300)))
    assert(Fs.mkdirs(dir .. ".next"))
    assert(Fs.write(dir .. ".next/rebuild.lock", ""))
    assert(Fs.rename(dir, dir .. ".pruning-1"))
    -- A child that asks only now may have made the directory first.
    if remade then local _, _ = Fs.rename(dir .. ".next", dir) end
    rebuild_lock.release()
    local line, trouble = said:next()
    assert(line is string and line:find("^held") ~= nil, tostring(line) .. " " .. tostring(trouble))
    assert(assert(Fs.status(dir .. "/rebuild.lock.pid")).exists, "no holder is named in the directory")
    assert(probed(root) == "refused", "the lock is held on a file that is gone")
    finish(child)
  end
end

--- So does a boot.
local function test_a_boot_s_wait_that_ends_in_a_removed_directory_takes_the_lock_of_the_next(tmp: string)
  for _, remade in ipairs({ false, true }) do
    local root = tree(tmp .. "/" .. tostring(remade))
    local dir = support.build_dir(root)
    local started = Test.cosmic({ "-e", cleaner:format(root, tostring(remade)) },
      { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
    local child = assert(Child.start(started.argv, started.options))
    assert(Stream.lines(assert(child.stdout_stream)):next() == "held")
    local found = ""
    local status = Zig.with_lock(dir, {}, function(_env: {string:string}): integer
      found = probed(root)
      return 7
    end)
    assert(status == 7 and found == "refused", tostring(status) .. " " .. found)
    finish(child)
  end
end
