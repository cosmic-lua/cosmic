--- What the tests of a sealed program (cosmic/child_policy_database_test.tl
--- and cosmic/child_policy_database_sandboxed_test.tl) share: a database
--- sealed by [`Store.seal`] whose main is a fixture module of the test's, and
--- the reading of what that program prints.

local Compiled = require("internal.cosmic.compiled")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Proc = require("cosmic.proc")

local record child_policy_database_fixture
end

local function text(value: string): Sqlite.Value
  return { text = value }
end

--- What the sealed program says of itself: its `main`, the context it
--- runs in, whether a module outside the sealed set loads, whether the
--- file named by its first argument (this program's own) reads, and the
--- command that starts it again.
local MAIN <const> = [==[
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Store = require("cosmic.store")
local Child = require("cosmic.child")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")
local function say(name, value) print(name .. "\t" .. tostring(value)) end
-- "ok" where `path` opens for writing, else the errno.
local function writes(path)
  local fd, _, errno = sys.open(path, sys.O_WRONLY)
  if fd ~= nil then local _, _ = sys.close(fd) return "ok" end
  return tostring(errno)
end
-- With a mode (args[2]): what it can write of its core and database, by
-- path and through its own descriptors, and then by mode: "child" starts a
-- child on that database, "relay" one with no database of its policy's
-- (so on the core and database this process runs on), "remount" makes a
-- user and mount namespace of its own and tries to remount the database
-- writable in it, "swap" renames args[3] over the database and starts
-- this program again by [`Proc.relaunch`], and "kids" says what a child
-- that is not a relaunch inherits of the database's descriptor (by
-- starting this core in "report" mode). args[3]
-- is otherwise a directory the root of a child is built in.
local function probe(mode, scratch, beside)
  local core = assert(Proc.executable())
  local db = assert(Proc.relaunch()).argv[3]
  say("db_write", writes(db))
  -- args[4]: a file beside the database, which exists, and a name there
  -- that does not, which a write and a create must both be refused.
  if beside ~= nil then
    say("beside_write", writes(beside))
    local fd, _, errno = sys.open(beside .. ".new", sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL)
    if fd ~= nil then local _, _ = sys.close(fd) end
    say("beside_create", fd ~= nil and "ok" or tostring(errno))
  end
  say("core_write", writes(core))
  say("exe_write", writes("/proc/self/exe"))
  local through = 0
  for n = 0, 63 do
    local target = sys.readlink("/proc/self/fd/" .. n)
    if target == db or target == core then
      through = through + 1
      say("fd_write_" .. n, writes("/proc/self/fd/" .. n))
    end
  end
  say("fds_into_them", through)
  local function below(policy, next_mode)
    local r, why = Child.run({ core, "x", next_mode, scratch }, { timeout_ns = Child.FOREVER, policy = policy,
      stdout = "capture", stderr = "capture" })
    if r == nil then say("grand_refused", why) return end
    say("grand_code", r.code)
    say("grand_stderr", r.stderr)
    for line in r.stdout:gmatch("[^\n]+") do print("g_" .. line) end
  end
  if mode == "swap" then
    local again = assert(Proc.relaunch())
    say("relaunch_env", again.env.COSMIC_PORTABLE_DATABASE_FD)
    say("relaunch_fd", again.fds[253] ~= nil)
    assert(sys.rename(scratch, db))
    local argv = {}
    for i, word in ipairs(again.argv) do argv[i] = word end
    argv[#argv + 1] = "/nowhere"
    local r = assert(Child.run(argv, { env = again.env, fds = again.fds, timeout_ns = Child.FOREVER,
      stdout = "capture", stderr = "capture" }))
    say("again_code", r.code)
    say("again_stderr", (r.stderr:gsub("\n", " ")))
    return
  elseif mode == "kids" then
    -- The descriptor this process was handed (args[3]) and the variable
    -- that named it, in a child of its own that is not a relaunch: this
    -- core again, started on the path, which says what it inherited.
    say("own_env", Env.read("COSMIC_PORTABLE_DATABASE_FD") or "none")
    local r = assert(Child.run({ core, "--database", db, "x", "report", scratch },
      { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture" }))
    for line in r.stdout:gmatch("[^\n]+") do
      if line:sub(1, 4) == "kid_" then print(line) end
    end
    return
  elseif mode == "report" then
    say("kid_env", Env.read("COSMIC_PORTABLE_DATABASE_FD") or "none")
    say("kid_fd", sys.fstat(math.tointeger(tonumber(scratch))) ~= nil and "open" or "closed")
    return
  elseif mode == "child" then
    below({ setup = { database = { path = db } }, isolate = { "file" } }, "plain")
  elseif mode == "relay" then
    below({ isolate = { "file" }, setup = { set_env = { TMPDIR = scratch } },
      grants = { { path = scratch, letters = "rwc" }, { path = core, letters = "rx" }, { calls = "fork" },
        { calls = "nest" } } }, "plain")
  elseif mode == "remount" then
    -- CLONE_NEWUSER 0x10000000, CLONE_NEWNS 0x20000; MS_BIND 4096,
    -- MS_REMOUNT 32, and MS_RDONLY (1) left out, which is what makes the
    -- bind writable. This process makes the namespace, and goes on to say
    -- what `main` does below, which needs nothing of the old one.
    local uid, gid = sys.getuid(), sys.getgid()
    -- "unshare" and "mapped" say "ok", or the errno of the first refusal.
    local made, _, refused = testing.unshare(0x10000000 | 0x20000)
    say("unshare", made and "ok" or refused)
    local mapped = "ok"
    if made then
      -- A /proc file takes one write through one descriptor.
      for _, f in ipairs({ { "setgroups", "deny" },
          { "uid_map", "0 " .. uid .. " 1\n" },
          { "gid_map", "0 " .. gid .. " 1\n" } }) do
        local fd, _, open_errno = sys.open("/proc/self/" .. f[1], sys.O_WRONLY)
        if fd == nil then mapped = tostring(open_errno) break end
        local n, _, write_errno = sys.write(fd, f[2])
        local _, _ = sys.close(fd)
        if n ~= #f[2] then mapped = tostring(write_errno or 0) break end
      end
      say("mapped", mapped)
    end
    if made and mapped == "ok" then
      local ok, message, errno = testing.mount(nil, db, nil, 32 | 4096)
      say("remount", ok and "ok" or tostring(errno))
      say("remount_why", message)
    end
  end
end
return function(args)
  if args[2] ~= nil then probe(args[2], args[3], args[4]) end
  say("main", Store.meta("main"))
  say("context", Store.meta("runtime_context"))
  say("databases", #Store.databases())
  say("outside", (pcall(require, "cosmic.archive")))
  say("own_file", Fs.read(args[1]) ~= nil)
  say("relaunch", table.concat(assert(Proc.relaunch()).argv, "|"))
  return 0
end
]==]

--- `chunk`'s bytecode, with what a stripped dump drops.
local function dumped(chunk: function(...: any): any...): string
  return (string.dump(chunk, false)) -- checked: not_assignable
end

local attached: boolean = false

--- Attaches a database holding `fixture.main`, which requires two modules
--- of the binary, once; a fixture module is never in the binary.
local function attach(tmp: string)
  if attached == true then return end
  local path = tmp .. "/fixture.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  for _, statement in ipairs({
      "CREATE TABLE meta (key TEXT PRIMARY KEY, value BLOB) WITHOUT ROWID",
      [[CREATE TABLE modules (path TEXT PRIMARY KEY NOT NULL, file TEXT NOT NULL,
      kind TEXT NOT NULL, source_hash BLOB NOT NULL, key BLOB NOT NULL,
      bytecode BLOB NOT NULL, tests TEXT NOT NULL, source BLOB NOT NULL)]],
      [[CREATE TABLE imports (path TEXT NOT NULL, requires TEXT NOT NULL,
      PRIMARY KEY (path, requires)) WITHOUT ROWID]],
  }) do
    assert(db:exec(statement))
  end
  -- Named with '@' and dumped with its source: the core refuses `internal.cosmic` to a chunk the global `load` built
  -- or whose source a stripped dump dropped (core/surface.c).
  local chunk = assert(Compiled.load(MAIN, "@fixture.main", {}))
  assert(db:run("INSERT INTO modules VALUES ('fixture.main', 'fixture.main.tl', 'main', " ..
      "X'00', X'', deflate(?1), '', X'')", { { blob = dumped(chunk) } }))
  for _, name in ipairs({ "cosmic.env", "cosmic.fs", "cosmic.proc", "cosmic.store", "cosmic.child" }) do
    assert(db:run("INSERT INTO imports VALUES ('fixture.main', ?1)", { text(name) }))
  end
  assert(db:close())
  assert(Store.attach(path, { unchecked_bytecode = true }))
  attached = true
end

--- The program sealed at `path`: the closure of `fixture.main`.
--- @param tmp the test's directory
--- @param path where the sealed database is written
--- @return the names of the modules it holds
function child_policy_database_fixture.seal(tmp: string, path: string): {string}
  attach(tmp)
  local names = Store.closure({ "fixture.main" })
  assert(Store.seal(names, path, { main = "fixture.main" }))
  return names
end

--- A program of a test's own, sealed as `client.db` in `tmp` with the modules it requires, for this program's core to
--- run. Its text is Lua, which the test worker's hooks for declared types leave as it is.
--- @param tmp the test's directory
--- @param name the program's module name
--- @param source its Lua, which returns the program's main
--- @param requires the modules of the binary it requires
--- @return the database's path
function child_policy_database_fixture.seal_client(tmp: string, name: string, source: string, requires: {string}): string
  local path = tmp .. "/client.db"
  assert(Store.seal(Store.closure(requires), path, { unchecked_bytecode = true, extra = { name = name,
    bytecode = dumped((assert(load(source, "=" .. name)))), source = source, requires = requires } }))
  return path
end

--- The core to start bare: what [`Proc.relaunch`] starts, which a module
--- that calls this requires (`relaunch`), so its absence is a defect.
--- @return the core's path
function child_policy_database_fixture.core_path(): string
  local relaunch, trouble = Proc.relaunch()
  if relaunch == nil then error("no core to start bare: " .. tostring(trouble), 2) end
  return relaunch.argv[1]!
end

--- The program's output as the lines `name<TAB>value` it prints.
--- @param output what the program printed
--- @return its fields by name
function child_policy_database_fixture.fields(output: string): {string:string}
  local out: mut {string:string} = {}
  for line in output:gmatch("([^\n]*)\n") do
    local name, value = line:match("^([^\t]+)\t(.*)$")
    if name ~= nil and value ~= nil then out[name] = value end
  end
  return out
end

return child_policy_database_fixture
