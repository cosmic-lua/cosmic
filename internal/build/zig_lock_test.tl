--- The bootstrap's lock against a SQLite-only older process. fcntl
--- locks belong to a process, so another handle here cannot prove that
--- the lock excludes an older tool or survives a handoff.

local Child = require("cosmic.child")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Clock = require("cosmic.clock")
local Zig = require("internal.build.zig")
local build_paths = require("internal.build.paths")
local support = require("internal.build.test_support_fixture")
local type _ = require("internal.build.standalone")

--- The next line of `lines`: raises where they ended or failed.
local function line_of(lines: Stream.Lines): string
  local line, why = lines:read()
  if line == nil then error(tostring(why), 2) end
  if line == false then error("the lines ended", 2) end
  return line
end

Test.policy{ profiles = { "cosmic" }, grants = { { path = "internal/build/paths.tl", letters = "r" } } }

--- An older tool takes only SQLite's transaction. A negative wait keeps
--- its hold until stdin closes; zero is a nonblocking probe.
local sql_tool = [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local db = assert(Sqlite.open(%q .. "/rebuild.lock", { writable = true }))
assert(db:exec("PRAGMA busy_timeout = 0"))
local begun, _ = db:exec("BEGIN IMMEDIATE")
if not begun then
  print("busy")
  return
end
print("held")
local wait = %d
if wait < 0 then local _, _ = Fs.take(Fs.stdin, 1) else local _, _ = Clock.sleep(wait) end
]]

local flock_tool = [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local fd = assert(sys.open(%q .. "/rebuild.lock", sys.O_RDWR | sys.O_CREAT, 0x1a4))
local locked, _ = sys.flock(fd, "exclusive", 0)
if not locked then
  print("busy")
  return
end
print("held")
local wait = %d
if wait < 0 then local _, _ = Fs.take(Fs.stdin, 1) else local _, _ = Clock.sleep(wait) end
]]

local function start(root: string, wait_ns: integer, flock?: boolean): Child.Handle, string
  local started = Test.cosmic({ "-e", (if flock == true then flock_tool else sql_tool end):format(support.build_dir(root), wait_ns) },
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream", stderr = "capture" })
  local child = assert(Child.start(started.argv, started.options))
  local line = line_of(Stream.lines(assert(child.stdout_stream)))
  return child, line
end

local function finish(child: Child.Handle)
  assert(assert(child.stdin_stream):close())
  local result = assert(child:wait(Clock.seconds(20)))
  assert(result.ok, result.stderr)
end

local function probe(root: string): string
  local child, said = start(root, 0)
  finish(child)
  return said
end

local function tree(tmp: string): string
  local root = tmp .. "/tree"
  assert(support.build_dir(root))
  return root
end

local function test_a_boot_excludes_a_sqlite_only_tool_and_releases_on_return(tmp: string)
  local root = tree(tmp)
  local env = { KEPT = "value", COSMIC_REBUILD_LOCK_HANDED = "/stale" }
  local status = Zig.with_lock(build_paths.required(root), env, function(handed: {string:string}): integer
    assert(probe(root) == "busy", "a SQL-only tool entered the boot's lock")
    assert(handed.KEPT == "value") -- checked: map_field
    assert(handed.COSMIC_REBUILD_LOCK_HANDED == support.build_dir(root) .. "/rebuild.lock") -- checked: map_field
    assert(assert(Fs.read(support.build_dir(root) .. "/rebuild.lock.pid")) == tostring(sys.getpid()) .. "\nrebuild\n")
    return 7
  end)
  assert(status == 7)
  assert(env["COSMIC_REBUILD_LOCK_HANDED"] == "/stale", "handoff changed its caller's environment")
  assert(probe(root) == "held", "the lock outlived the build")
end

local function test_a_boot_waits_for_a_sqlite_only_tool_even_with_a_wrong_handoff(tmp: string)
  local root = tree(tmp)
  assert(Fs.write(tmp .. "/other-lock", ""))
  local old, said = start(root, -1)
  assert(said == "held", said)
  local script = [[
local Fs = require("cosmic.fs")
local Zig = require("internal.build.zig")
Zig.with_lock(%q, { COSMIC_REBUILD_LOCK_HANDED = %q }, function(_: {string:string}): integer
  print("held")
  local _, _ = Fs.take(Fs.stdin, 1)
  return 0
end)
]]
  local started = Test.cosmic({ "-e", script:format(build_paths.required(root), tmp .. "/other-lock") },
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream", stderr = "stream" })
  local boot = assert(Child.start(started.argv, started.options))
  local waiting, _ = Stream.lines(assert(boot.stderr_stream)):read()
  finish(old)
  local entered, _ = Stream.lines(assert(boot.stdout_stream)):read()
  local held = probe(root)
  finish(boot)
  assert(waiting is string and waiting:find("waiting for it", 1, true) ~= nil, tostring(waiting))
  assert(entered == "held", tostring(entered))
  assert(held == "busy", "a waiting boot did not take the released lock")
  assert(probe(root) == "held")
end

local function test_a_handoff_uses_file_identity_and_keeps_the_parents_hold(tmp: string)
  local root = tree(tmp)
  local old, said = start(root, -1)
  assert(said == "held", said)
  local ok, trouble: boolean, any = pcall(function()
    assert(Zig.with_lock(build_paths.required(root), { COSMIC_REBUILD_LOCK_HANDED = support.build_dir(root) .. "/./rebuild.lock" },
      function(env: {string:string}): integer
        assert(env["COSMIC_REBUILD_LOCK_HANDED"] == support.build_dir(root) .. "/rebuild.lock")
        assert(probe(root) == "busy", "handoff released its parent's hold")
        return 0
      end) == 0)
    assert(probe(root) == "busy", "closing a handed build released its parent's hold")
  end)
  finish(old)
  assert(ok, trouble)
  assert(probe(root) == "held")
end

local function test_an_exception_releases_the_lock_before_it_is_rethrown(tmp: string)
  local root = tree(tmp)
  local marker = {} -- checked: literal_needs_type
  local ok, trouble: boolean, any = pcall(Zig.with_lock, build_paths.required(root), {}, function(): integer -- checked: overload_none
    assert(probe(root) == "busy")
    error(marker)
  end)
  assert(not ok and trouble == marker, "the build's exception changed")
  assert(probe(root) == "held", "an exceptional build retained its lock")
end

--- Acquisition writes its holder metadata after taking the transaction.
--- A failure there is covered by the same scope as the build itself.
local function test_an_exception_during_acquisition_releases_the_lock(tmp: string)
  local root = tree(tmp)
  local write = Fs.write
  Fs.write = function(): (true) | (nil, Failure) -- checked: field_fixed
    error("holder write failed", 0)
  end
  local ok, trouble: boolean, any = pcall(Zig.with_lock, build_paths.required(root), {}, function(): integer -- checked: overload_none
    error("a build ran after acquisition raised")
  end)
  Fs.write = write -- checked: field_fixed
  assert(not ok and trouble == "holder write failed", tostring(trouble))
  assert(probe(root) == "held", "exceptional acquisition retained its lock")
end

--- Exercise main's watched-build boundary, before it starts any child.
local function test_a_snapshot_exception_releases_mains_lock(tmp: string)
  local root = tree(tmp)
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/zig.tl", ""))
  assert(Fs.write(root .. "/internal/build/paths.tl", (assert(Fs.read("internal/build/paths.tl")))))
  local fake = tmp .. "/zig"
  assert(Fs.write(fake, "", 0x1ed))
  local get, snapshot = Env.read, Zig.snapshot
  Env.read = function(name: Env.Name): string? -- checked: field_fixed
    return if name == "COSMIC_ZIG" then fake else get(name) end
  end
  Zig.snapshot = function(): {string:string}?, string -- checked: field_fixed
    error("snapshot failed", 0)
  end
  local ok, trouble: boolean, any = pcall(Zig.enter,
    { "build", "boot" }, root .. "/internal/build/zig.tl")
  Env.read, Zig.snapshot = get, snapshot -- checked: field_fixed*2
  assert(not ok and trouble == "snapshot failed", tostring(trouble))
  assert(probe(root) == "held", "main retained its lock after a snapshot exception")
end

local function test_a_boot_holds_flock_and_releases_it_on_return(tmp: string)
  local root = tree(tmp)
  assert(Zig.with_lock(build_paths.required(root), {}, function(): integer
    local child, said = start(root, 0, true)
    finish(child)
    assert(said == "busy", "a flock-only process entered the boot's lock")
    return 0
  end) == 0)
  local child, said = start(root, 0, true)
  finish(child)
  assert(said == "held", "the bootstrap retained its flock")
end

local function test_a_handoff_keeps_a_flock_only_parents_hold(tmp: string)
  local root = tree(tmp)
  local old, said = start(root, -1, true)
  assert(said == "held")
  assert(Zig.with_lock(build_paths.required(root), { COSMIC_REBUILD_LOCK_HANDED = support.build_dir(root) .. "/./rebuild.lock" },
    function(): integer
      local child, probe_said = start(root, 0, true)
      finish(child)
      assert(probe_said == "busy")
      return 0
    end) == 0)
  finish(old)
end

local function test_a_wait_for_a_sql_only_tool_can_be_cancelled_without_consuming_the_guard(tmp: string)
  local root = tree(tmp)
  local fd = assert(sys.open(support.build_dir(root) .. "/rebuild.lock", sys.O_RDWR | sys.O_CREAT, 0x1a4))
  local kind, trouble = sys.flock_kind(fd)
  assert(sys.close(fd))
  assert(kind, trouble)
  local old <close>, held = start(root, -1)
  assert(held == "held")
  local script = [[
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
local Zig = require("internal.build.zig")

local guard = assert(Signal.guard())
local status = Zig.with_lock(%q, {}, function(_: {string:string}): integer
  error("entered a held lock")
end)
local signal = guard:take()
local _, _ = guard:release()
assert(status == 1 and signal == sys.SIGTERM)
print("cancelled")
local _, _ = Fs.take(Fs.stdin, 1)
]]
  local command = Test.cosmic({ "-e", script:format(build_paths.required(root)) },
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream", stderr = "stream" })
  local boot <close> = assert(Child.start(command.argv, command.options))
  local waiting, _ = Stream.lines(assert(boot.stderr_stream)):read()
  assert(waiting is string and waiting:find("waiting for it", 1, true) ~= nil, waiting)
  local began = Clock.monotonic_ns()
  assert(boot:stop(sys.SIGTERM))
  local cancelled, _ = Stream.lines(assert(boot.stdout_stream)):read()
  assert(cancelled == "cancelled", cancelled)
  assert(Clock.monotonic_ns() - began < Clock.seconds(2), "lock wait ignored cancellation")
  assert(not assert(boot:try_wait()).finished, "cancelled waiter exited before cleanup was probed")
  assert(probe(root) == "busy", "cancellation released the older tool's SQL lock")
  local probe_child, said = start(root, 0, true)
  finish(probe_child)
  -- A shared lock space keeps flock excluded by the older SQL holder.
  -- Apart locks must already be free, without process exit hiding a leak.
  assert(said == (if kind == "apart" then "held" else "busy" end), "cancellation changed the wrong flock hold")
  finish(old)
  local released, after = start(root, 0, true)
  finish(released)
  assert(after == "held", "cancelled waiter retained its flock descriptor")
  assert(probe(root) == "held", "cancelled waiter retained its SQL lock")
  assert(not assert(boot:try_wait()).finished, "cleanup relied on the cancelled waiter's exit")
  finish(boot)
end
