--- `spawn`'s `grants` (core/process.h) on a live child: the kernel's own
--- verdict on the Landlock ruleset `grants_ruleset` (core/sandbox_rules.c)
--- builds from each grant's descriptor. The child is a fake built from
--- internal/build/grants_child_fake.tl, which runs the case its args name, so a path the
--- ruleset refuses shows as a command that fails, with Landlock's
--- errno. Where the platform has no Landlock they are not applicable, and
--- where this host's kernel gives none they are skipped (`requires`). What
--- a start refuses of a grant before any ruleset is made is
--- core/grants_refused_test.tl's, which needs none.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")
local sys = require("cosmic.sys")
local Fake = require("cosmic.fake")
local _ = require("internal.build.grants_child_fake")
local type raw_process = require("internal.cosmic.process")
-- Required, so the module whose loader is handed the raw table is of this
-- test's import closure, and the store has it to hand it from.
local type _ = require("cosmic.child")

--- A listener's socket is a unix one in the test's own directory; the
--- loopback is for the connections to a port nothing listens on, which a
--- child with no grants must find refused. Nothing else is read beyond the
--- closure.
Test.policy{
  loopback = { "127.0.0.1" },
  requires = { "landlock" },
}

local process = require("internal.cosmic.process")
local testing = require("internal.cosmic.testing")

--- What a case left on stdout and stderr, and how its program ended.
local record Outcome
  code: integer
  signal: integer
  said: string
  --- Why the start was refused, when it was.
  refused?: string
  errno?: integer
end

--- What a start gives the child besides its grants and promises.
local record Beside
  --- A descriptor the child gets as its 3.
  handed?: integer
  --- Whether the start must be held whole (`spawn`'s sandbox `whole`).
  whole?: boolean
end

--- Starts `program` on the case `args` under `grants` and `promises` (the
--- basics alone where nil: `spawn` takes no grants without them), in
--- `tmp`'s directory: its output and how it ended, or, when the start
--- fails, why.
local function start(tmp: string, program: string, grants: {raw_process.Grant}, args: {string},
                     promises?: {string}, beside?: Beside): Outcome
  local path = tmp .. "/said"
  local output = assert(sys.open(path, sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  local argv: mut {string} = { program }
  for _, word in ipairs(args) do argv[#argv + 1] = word end
  local handed = beside and beside.handed
  local pid, trouble, number = process.spawn({ path = program, argv = argv, stdout = output,
    stderr = output, fds = if handed ~= nil then { [3] = handed } else nil end,
    sandbox = { grants = grants, promises = promises or {}, whole = beside and beside.whole } })
  if pid == nil then
    local _, _ = sys.close(output)
    return { code = -1, signal = -1, said = "", refused = trouble, errno = number }
  end
  local status = assert(process.waitpid(pid, false))
  local _, _ = sys.close(output)
  local got, _ = Fs.read(path)
  return { code = status.code, signal = status.signal, said = (got) or "" }
end

--- Whether `outcome` is a start refused for want of a sandbox: no Landlock
--- on this kernel, or none on this platform (ENOSYS).
local function unsandboxable(outcome: Outcome): boolean
  local refused = outcome.refused
  return refused ~= nil and (outcome.errno == sys.ENOSYS or
    refused:find("Landlock is not available", 1, true) ~= nil)
end

--- The kernel's Landlock ABI, skipping the test where the call, which alone
--- can tell, finds none.
local function abi_or_skip(): integer
  local abi, trouble = process.landlock_abi()
  if abi == nil then Test.skip("no Landlock here: " .. tostring(trouble)) end
  local found = assert(abi, "Test.skip ends the test where the call found no Landlock")
  return found
end

--- The same, held to the grants of `program` itself (`rx`, which a
--- child needs to run at all) and `more`, and the `fork` promise, which a
--- case that runs a program needs. Skips the test where the start is
--- refused for want of Landlock.
local function under(tmp: string, program: string, more: {raw_process.Grant}, args: {string},
                     beside?: Beside): Outcome
  local grants: mut {raw_process.Grant} = { { path = program, access = "rx" } }
  for _, grant in ipairs(more) do grants[#grants + 1] = grant end
  local outcome = start(tmp, program, grants, args, { "fork" }, beside)
  if unsandboxable(outcome) then Test.skip(assert(outcome.refused)) end
  assert(outcome.refused == nil, "the start was refused: " .. tostring(outcome.refused))
  return outcome
end

local DENIED <const> = "Permission denied"

local function test_a_granted_path_is_read_and_its_sibling_is_not(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  assert(Fs.mkdirs(tmp .. "/ro"))
  assert(Fs.mkdirs(tmp .. "/other"))
  assert(Fs.write(tmp .. "/ro/a", "alpha\n"))
  assert(Fs.write(tmp .. "/other/b", "beta\n"))
  local read = under(tmp, probe, { { path = tmp .. "/ro", access = "r" } },
    { "cat-ls", tmp .. "/ro/a", tmp .. "/ro" })
  assert(read.code == 0 and read.said == "alpha\na\n", tostring(read.code) .. ": " .. read.said)
  local sibling = under(tmp, probe, { { path = tmp .. "/ro", access = "r" } },
    { "cat", tmp .. "/other/b" })
  assert(sibling.code == 1 and sibling.said:find(DENIED, 1, true) ~= nil, "refused: " .. sibling.said)
  local listing = under(tmp, probe, { { path = tmp .. "/ro", access = "r" } }, { "ls", tmp .. "/other" })
  assert(listing.code == 1 and listing.said:find(DENIED, 1, true) ~= nil, "refused: " .. listing.said)
  -- A grant on one file reaches that file and not its sibling.
  local file = under(tmp, probe, { { path = tmp .. "/ro/a", access = "r" } },
    { "cat", tmp .. "/ro/a" })
  assert(file.code == 0 and file.said == "alpha\n", file.said)
  local beside = under(tmp, probe, { { path = tmp .. "/other/b", access = "r" } },
    { "cat", tmp .. "/ro/a" })
  assert(beside.code == 1 and beside.said:find(DENIED, 1, true) ~= nil, beside.said)
  -- Without `r`, a write grant does not read.
  local blind = under(tmp, probe, { { path = tmp .. "/ro/a", access = "w" } },
    { "cat", tmp .. "/ro/a" })
  assert(blind.code == 1 and blind.said:find(DENIED, 1, true) ~= nil, blind.said)
end

local function test_a_write_needs_w_and_a_truncate_too(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  local file = tmp .. "/f"
  assert(Fs.write(file, "kept"))
  local without = under(tmp, probe, { { path = file, access = "r" } },
    { "writable", file })
  assert(without.code == 1 and without.said:find(DENIED, 1, true) ~= nil, "refused: " .. without.said)
  local blocked = under(tmp, probe, { { path = file, access = "r" } }, { "truncate", file })
  assert(blocked.code == 1 and blocked.said:find(DENIED, 1, true) ~= nil, "refused: " .. blocked.said)
  assert(assert(Fs.read(file)) == "kept")
  local with = under(tmp, probe, { { path = file, access = "w" } },
    { "writable-truncate", file })
  assert(with.code == 0, with.said)
  assert(assert(Fs.read(file)) == "")
  -- `w` writes what is there; it makes nothing, in a directory it is given.
  assert(Fs.mkdirs(tmp .. "/d"))
  local made = under(tmp, probe, { { path = tmp .. "/d", access = "rw" } },
    { "create", tmp .. "/d/new", "x" })
  assert(made.code == 1 and made.said:find(DENIED, 1, true) ~= nil, "refused: " .. made.said)
end

--- An open with O_TRUNC that writes nothing asks a ruleset below Landlock
--- ABI 3 for no write right, yet empties the file. Wherever the ruleset
--- does not handle truncation (below ABI 3) the child's promises filter
--- refuses it, and truncate. Where the grants' ruleset handles it (ABI 3),
--- Landlock's verdict decides.
local function test_a_truncation_that_writes_nothing_is_held_on_every_abi(tmp: string)
  local abi = abi_or_skip()
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  local file = tmp .. "/f"
  local args = { "truncate-unwritten", file }
  local refusal = if abi >= 3 then DENIED else "not permitted" end
  assert(Fs.write(file, "kept"))
  local read = start(tmp, probe, { { path = probe, access = "rx" }, { path = file, access = "r" } }, args)
  if unsandboxable(read) then Test.skip(assert(read.refused)) end
  assert(read.code == 1 and read.said:find(refusal, 1, true) ~= nil,
    "refused: " .. tostring(read.refused) .. " " .. read.said)
  assert(assert(Fs.read(file)) == "kept")
  local written = start(tmp, probe, { { path = probe, access = "rx" }, { path = file, access = "rw" } }, args)
  if abi >= 3 then
    assert(written.code == 0, "a `w` grant truncates: " .. written.said)
    assert(assert(Fs.read(file)) == "")
  else
    assert(written.code == 1 and written.said:find("not permitted", 1, true) ~= nil, written.said)
    assert(assert(Fs.read(file)) == "kept")
  end
end

local function test_c_creates_and_removes_where_granted_and_nowhere_else(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  assert(Fs.mkdirs(tmp .. "/open"))
  assert(Fs.mkdirs(tmp .. "/shut"))
  assert(Fs.write(tmp .. "/shut/old", "x"))
  local grants: {raw_process.Grant} = { { path = tmp .. "/open", access = "cw" } }
  local made = under(tmp, probe, grants,
    { "make-and-remove", tmp .. "/open" })
  assert(made.code == 0, "created and removed: " .. made.said)
  assert(not assert(Fs.status(tmp .. "/open/new")).exists and not assert(Fs.status(tmp .. "/open/renamed")).exists)
  assert(assert(Fs.status(tmp .. "/open/fifo")).exists and assert(Fs.status(tmp .. "/open/sub")).is_dir)
  for _, args in ipairs({
      { "create", tmp .. "/shut/new", "x" }, { "mkdirs", tmp .. "/shut/sub" }, { "rm", tmp .. "/shut/old" },
      { "mkfifo", tmp .. "/shut/fifo" },
  }) do
    local refused = under(tmp, probe, grants, args)
    assert(refused.code == 1 and refused.said:find(DENIED, 1, true) ~= nil, table.concat(args, " ") .. ": " .. refused.said)
  end
  assert(assert(Fs.status(tmp .. "/shut/old")).exists and not assert(Fs.status(tmp .. "/shut/new")).exists)
end

local function test_a_rename_between_grants_needs_c_on_both(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  assert(Fs.mkdirs(tmp .. "/a"))
  assert(Fs.mkdirs(tmp .. "/b"))
  assert(Fs.mkdirs(tmp .. "/c"))
  assert(Fs.write(tmp .. "/a/f", "x"))
  assert(Fs.write(tmp .. "/a/g", "y"))
  local both: {raw_process.Grant} = { { path = tmp .. "/a", access = "c" }, { path = tmp .. "/b", access = "c" } }
  local moved = under(tmp, probe, both, { "rename", tmp .. "/a/f", tmp .. "/b/f" })
  assert(moved.code == 0, "renamed: " .. moved.said)
  assert(assert(Fs.status(tmp .. "/b/f")).exists and not assert(Fs.status(tmp .. "/a/f")).exists)
  -- Into a directory granted to read alone: refused, as any creation there is.
  local read_only: {raw_process.Grant} = { { path = tmp .. "/a", access = "c" }, { path = tmp .. "/c", access = "r" } }
  local refused = under(tmp, probe, read_only, { "rename", tmp .. "/a/g", tmp .. "/c/g" })
  assert(refused.code == 1 and refused.said:find(DENIED, 1, true) ~= nil, "refused: " .. refused.said)
  -- A file may not move to where it would gain rights it has not where it is
  -- (no read in a, one in b): Landlock refuses it with EXDEV.
  local more: {raw_process.Grant} = { { path = tmp .. "/a", access = "c" }, { path = tmp .. "/b", access = "rc" } }
  local gained = under(tmp, probe, more, { "rename", tmp .. "/a/g", tmp .. "/b/g" })
  assert(gained.code == 1 and gained.said:find("Cross-device link", 1, true) ~= nil, "EXDEV: " .. gained.said)
  do
    assert(assert(Fs.status(tmp .. "/a/g")).exists)
  end
end

local function test_x_runs_a_granted_program_and_no_other(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  assert(Fs.mkdirs(tmp .. "/bin"))
  local other = assert(Fake.build(tmp .. "/bin/other", "internal.build.grants_child_fake"))
  local args = { "run", other, "print", "inner" }
  local without = under(tmp, probe, { { path = other, access = "r" } }, args)
  assert(without.code == 127 and without.said == "", "not run: " .. tostring(without.code) .. " " .. without.said)
  local with = under(tmp, probe, { { path = other, access = "rx" } }, args)
  assert(with.code == 0 and with.said == "inner\n", "run: " .. tostring(with.code) .. " " .. with.said)
end

local function test_a_grant_that_does_not_exist_fails_the_start_naming_it(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  local missing = tmp .. "/missing"
  local outcome = start(tmp, probe, { { path = probe, access = "rx" }, { path = missing, access = "r" } },
    { "print", "never" })
  if unsandboxable(outcome) then Test.skip(assert(outcome.refused)) end
  local refused = outcome.refused
  assert(refused ~= nil and refused:find(missing, 1, true) ~= nil, "names the path: " .. tostring(refused))
  assert(outcome.errno == sys.ENOENT, "ENOENT: " .. tostring(outcome.errno))
  assert(outcome.said == "")
end

local function test_a_link_is_followed_to_its_target(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  assert(Fs.mkdirs(tmp .. "/real"))
  assert(Fs.write(tmp .. "/real/a", "alpha\n"))
  assert(sys.symlink(tmp .. "/real", tmp .. "/link"))
  local through = under(tmp, probe, { { path = tmp .. "/link", access = "r" } },
    { "cat", tmp .. "/real/a" })
  assert(through.code == 0 and through.said == "alpha\n", through.said)
end

local function test_u_connects_to_a_granted_socket_where_the_kernel_can_hold_it(tmp: string)
  local abi = abi_or_skip()
  unix_socket.skip_if_refused(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  assert(Fs.mkdirs(tmp .. "/s"))
  local socket = tmp .. "/s/sock"
  local _listener <close> = assert(Net.listen(Net.unix(socket), { timeout_ns = Clock.seconds(5) }))
  local args = { "connect-handed", socket }
  local grants: {raw_process.Grant} = { { path = probe, access = "rx" }, { path = socket, access = "u" } }
  -- The filter lets a child in the host's network namespace make no unix
  -- socket, so it is handed one, which Landlock holds by path.
  local handed = assert(testing.unbound_socket("unix"))
  local with = start(tmp, probe, grants, args, nil, { handed = handed })
  if abi < 9 then
    local _, _ = sys.close(handed)
    local refused = with.refused
    -- Below ABI 9 the start fails, naming the ABI that is needed and the one given.
    assert(refused ~= nil and with.errno == sys.EOPNOTSUPP, "EOPNOTSUPP: " .. tostring(refused))
    assert(refused:find("Landlock ABI 9 is needed", 1, true) and
        refused:find("this kernel gives " .. tostring(abi), 1, true), refused)
    return
  end
  assert(with.refused == nil, "the start was refused: " .. tostring(with.refused))
  assert(with.code == 0 and with.said == "connected\n", "connects: " .. with.said)
  local _, _ = sys.close(handed)
  local unconnected = assert(testing.unbound_socket("unix"))
  local without = under(tmp, probe, { { path = tmp .. "/s", access = "r" } }, args, { handed = unconnected })
  local _, _ = sys.close(unconnected)
  assert(without.said:find("(" .. tostring(sys.EACCES) .. ")", 1, true), "refused: " .. without.said)
end

--- A start held whole is refused a socket handed in that this kernel's
--- Landlock cannot hold: an unbound TCP one below ABI 4, a UDP one below
--- ABI 10, a unix one below ABI 9 (the host's root shows the host's
--- socket files). Where the kernel holds it, the start goes on; without
--- `whole` it goes on in any case, held as well as the kernel can.
local function test_a_start_held_whole_is_refused_a_socket_the_kernel_cannot_hold(tmp: string)
  local abi = abi_or_skip()
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  local needs: {string:integer} = { tcp = 4, udp = 10, unix = 9 }
  for _, kind in ipairs({ "tcp", "udp", "unix" }) do
    local socket, why, number = testing.unbound_socket(kind)
    if socket == nil and number == sys.EPERM then Test.skip("this worker makes no " .. kind .. " socket: " .. why) end
    local fd = assert(socket, why)
    local grants: {raw_process.Grant} = { { path = probe, access = "rx" } }
    local whole = start(tmp, probe, grants, { "print", "ran" }, nil, { handed = fd, whole = true })
    local plain = start(tmp, probe, grants, { "print", "ran" }, nil, { handed = fd })
    local _, _ = sys.close(fd)
    assert(plain.refused == nil and plain.said == "ran\n", kind .. " unwhole: " .. tostring(plain.refused) .. plain.said)
    if abi < assert(needs[kind]) then
      local refused = whole.refused
      assert(refused ~= nil and whole.errno == sys.EOPNOTSUPP, kind .. ": " .. tostring(refused))
      assert(refused:find("descriptor 3 is a", 1, true) and refused:find("setup.whole", 1, true) and
          refused:find("ABI " .. tostring(abi), 1, true), refused)
    else
      assert(whole.refused == nil and whole.said == "ran\n", kind .. ": " .. tostring(whole.refused) .. whole.said)
    end
  end
  -- A connected unix stream reaches no new address, on any kernel.
  local pair = assert(process.stream_pair())
  local grants: {raw_process.Grant} = { { path = probe, access = "rx" } }
  local connected = start(tmp, probe, grants, { "print", "ran" }, nil, { handed = assert(pair[1]), whole = true })
  local _, _ = sys.close(assert(pair[1]))
  local _, _ = sys.close(assert(pair[2]))
  assert(connected.refused == nil and connected.said == "ran\n", tostring(connected.refused) .. connected.said)
end

--- Reaches port 9 of 127.0.0.1 through an unbound socket of `kind` the
--- child is handed, held by its grants: the filter lets a held child make
--- no IPv4 socket, so one handed in is what Landlock alone holds. Skips
--- the test where this worker makes none.
local function reach_handed(tmp: string, probe: string, kind: string): Outcome
  local socket, why, number = testing.unbound_socket(kind)
  if socket == nil and number == sys.EPERM then Test.skip("this worker makes no " .. kind .. " socket: " .. why) end
  local fd = assert(socket, why)
  local outcome = under(tmp, probe, {}, { "reach-handed", "9" }, { handed = fd })
  local _, _ = sys.close(fd)
  return outcome
end

--- The same, unheld: no grants and no promises.
local function reach_unheld(tmp: string, probe: string, kind: string): string
  local fd = assert(testing.unbound_socket(kind))
  local plain = assert(sys.open(tmp .. "/plain", sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  local pid = assert(process.spawn({ path = probe, argv = { probe, "reach-handed", "9" }, stdout = plain,
    stderr = plain, fds = { [3] = fd } }))
  local _, _ = sys.close(fd)
  assert(assert(process.waitpid(pid, false)).code == 0)
  local _, _ = sys.close(plain)
  return assert(Fs.read(tmp .. "/plain"))
end

local function test_the_child_is_held_to_no_tcp_where_the_kernel_can(tmp: string)
  local abi = abi_or_skip()
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  local tcp = reach_handed(tmp, probe, "tcp")
  -- ABI 4 refuses a connect outright, whatever the port, and no grant gives
  -- one; below it the connection reaches the stack and is refused as nothing
  -- listens there.
  if abi >= 4 then
    assert(tcp.said:find("(" .. tostring(sys.EACCES) .. ")", 1, true), "held: " .. tcp.said)
  else
    assert(tcp.said:find("refused", 1, true), "unheld: " .. tcp.said)
  end
  local unheld = reach_unheld(tmp, probe, "tcp")
  assert(unheld:find("refused", 1, true), "unheld, it reaches the stack: " .. unheld)
end

local function test_the_child_is_held_to_no_udp_where_the_kernel_can(tmp: string)
  local abi = abi_or_skip()
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  local udp = reach_handed(tmp, probe, "udp")
  -- ABI 10 refuses the send, and no grant gives one; below it the datagram
  -- leaves, as nothing holds UDP.
  if abi >= 10 then
    assert(udp.said:find("(" .. tostring(sys.EACCES) .. ")", 1, true), "held: " .. udp.said)
  else
    assert(udp.code == 0 and udp.said == "reached\n", "unheld: " .. udp.said)
  end
  assert(reach_unheld(tmp, probe, "udp") == "reached\n", "unheld, the datagram leaves")
end

local function test_a_signal_to_a_process_outside_is_refused(tmp: string)
  abi_or_skip()
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  local sleeper = assert(process.spawn({ path = probe, argv = { probe, "sleep-forever" } }))
  -- The start may skip the test, which must not leave the sleeper running.
  local sent: Outcome? = nil
  local started, result = pcall(function()
    sent = under(tmp, probe, {}, { "signal", "KILL", tostring(sleeper) })
  end)
  local _, _ = sys.kill(sleeper, sys.SIGKILL)
  assert(assert(process.waitpid(sleeper, false)).signal == sys.SIGKILL)
  if not started then error(result, 0) end
  local landed = assert(sent, "pcall ran `under` to its end")
  -- From ABI 6 Landlock's scope refuses it; below, the filter holds the
  -- child's signals to its own pid.
  assert(landed.code == 1 and landed.said:find("not permitted", 1, true) ~= nil,
    "refused: " .. landed.said)
end

--- An abstract unix name is a host's service (D-Bus, X11) where the child
--- shares its network namespace. The filter lets a held child make no unix
--- socket there, and Landlock's scope (ABI 6) holds one it is handed:
--- held, its connect to the name the test listens on is refused; unheld,
--- it connects.
local function test_an_abstract_socket_outside_is_refused_where_the_kernel_scopes_it(tmp: string)
  local abi = abi_or_skip()
  if abi < 6 then Test.skip("Landlock ABI " .. tostring(abi) .. " scopes no abstract socket") end
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  local name = "cosmic-grants-child-test-" .. tostring(sys.getpid())
  local listener, why, number = testing.abstract_listen(name)
  if listener == nil and number == sys.EPERM then Test.skip("this worker makes no unix socket: " .. why) end
  local fd = assert(listener, why)
  local plain = assert(sys.open(tmp .. "/plain", sys.O_CREAT | sys.O_RDWR, 420))
  local pid = assert(process.spawn({ path = probe, argv = { probe, "connect-abstract", name }, stdout = plain,
    stderr = plain }))
  local unheld = assert(process.waitpid(pid, false))
  local _, _ = sys.close(plain)
  -- A skip of the held start, or a failed assert, leaves only the listener and
  -- the socket, which go with the worker.
  local handed = assert(testing.unbound_socket("unix"))
  local held = under(tmp, probe, {}, { "connect-abstract-handed", name }, { handed = handed })
  local _, _ = sys.close(handed)
  local _, _ = sys.close(fd)
  assert(held.code == 0 and held.said:find("^connect: .*%(" .. tostring(sys.EPERM) .. "%)\n$") ~= nil, "scoped: " .. held.said)
  assert(unheld.code == 0 and assert(Fs.read(tmp .. "/plain")) == "connected\n", "unheld, it connects")
end

--- Starts `program` on the case `args` held to `grants` and the `fork` promise,
--- whose filter takes the scope of the ruleset the grants make: the grants
--- are `program` itself (`rx`) and `tmp`, which the case may write.
local function forking(tmp: string, program: string, args: {string}): Outcome
  local outcome = start(tmp, program, { { path = program, access = "rx" },
    { path = tmp, access = "rwcx" } }, args, { "fork" })
  if unsandboxable(outcome) then Test.skip(assert(outcome.refused)) end
  assert(outcome.refused == nil, "the start was refused: " .. tostring(outcome.refused))
  return outcome
end

--- Ends the process whose pid file `path` holds, if there is one: a
--- grandchild a refused signal left running.
local function end_left_by(path: string)
  local held, _ = Fs.read(path)
  local pid = held and math.tointeger(held:match("^(%d+)"))
  if pid ~= nil then local _, _ = sys.kill(pid, sys.SIGKILL) end
end

local function test_a_forked_process_signals_itself_where_the_kernel_scopes_signals(tmp: string)
  local abi = abi_or_skip()
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  -- The grandchild's pid is not the one the filter was built for.
  local own = forking(tmp, probe, { "run", probe, "signal", "TERM" })
  if abi >= 6 then
    assert(own.code == 128 + sys.SIGTERM, "its own signal lands: " .. tostring(own.code) .. " " .. own.said)
  else
    assert(own.code == 1 and own.said:find("not permitted", 1, true) ~= nil,
      "below ABI 6 the filter keeps it to the starting pid: " .. tostring(own.code) .. " " .. own.said)
  end
end

local function test_a_process_signals_what_it_forked_where_the_kernel_scopes_signals(tmp: string)
  local abi = abi_or_skip()
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  local pidfile = tmp .. "/grandchild.pid"
  local killed = forking(tmp, probe, { "start-and-kill", probe, pidfile })
  end_left_by(pidfile)
  if abi >= 6 then
    assert(killed.code == 0, "its child is its to signal: " .. tostring(killed.code) .. " " .. killed.said)
  else
    assert(killed.code == 1 and killed.said:find("not permitted", 1, true) ~= nil,
      "below ABI 6 the filter refuses it: " .. tostring(killed.code) .. " " .. killed.said)
  end
end

local function test_a_signal_outside_the_domain_is_refused_though_the_filter_lets_it_pass(tmp: string)
  abi_or_skip()
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  local sleeper = assert(process.spawn({ path = probe, argv = { probe, "sleep-forever" } }))
  -- The start may skip the test, which must not leave the sleeper running.
  local sent: Outcome? = nil
  local started, result = pcall(function()
    sent = forking(tmp, probe, { "signal", "KILL", tostring(sleeper) })
  end)
  local alive, _ = sys.kill(sleeper, 0)
  local _, _ = sys.kill(sleeper, sys.SIGKILL)
  assert(assert(process.waitpid(sleeper, false)).signal == sys.SIGKILL)
  if not started then error(result, 0) end
  local refused = assert(sent, "pcall ran `forking` to its end")
  -- Above ABI 6 the filter takes any pid and Landlock's EPERM is what fails it;
  -- below, the filter's own is.
  assert(refused.code == 1 and refused.said:find("not permitted", 1, true) ~= nil,
    "refused: " .. refused.said)
  assert(alive, "the process outside the sandbox was not signalled")
end

local function test_no_grants_grant_nothing_and_the_program_needs_its_own(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  local none = start(tmp, probe, {}, { "print", "never" })
  if unsandboxable(none) then Test.skip(assert(none.refused)) end
  local refused = none.refused
  -- Held to nothing, the child cannot run its own program: the start fails, and says why.
  assert(refused ~= nil and none.errno == sys.EACCES, "EACCES: " .. tostring(refused))
  assert(refused:find("`rx` grant", 1, true), refused)
  local read_only = start(tmp, probe, { { path = probe, access = "r" } }, { "print", "never" })
  assert(read_only.errno == sys.EACCES, "execute is its own letter: " .. tostring(read_only.refused))
end

local function test_c_on_a_file_grants_nothing(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.grants_child_fake"))
  local file = tmp .. "/f"
  assert(Fs.write(file, "kept\n"))
  -- A file takes no creation right, so the grant adds no rule: the start goes on and
  -- the file is as ungranted as if it were not named.
  local read = under(tmp, probe, { { path = file, access = "c" } }, { "cat", file })
  assert(read.code == 1 and read.said:find(DENIED, 1, true) ~= nil, "not read: " .. read.said)
  local removed = under(tmp, probe, { { path = file, access = "c" } }, { "rm", file })
  assert(removed.code == 1 and removed.said:find(DENIED, 1, true) ~= nil, "not removed: " .. removed.said)
  assert(assert(Fs.read(file)) == "kept\n")
end

--- `n` holds a grant to its name: a path that leads elsewhere through a link fails the start, and the real one does not.
local function test_n_refuses_a_grant_that_a_link_leads_elsewhere(tmp: string)
  local real = assert(Fs.absolute(tmp))
  local probe = assert(Fake.build(real .. "/fake", "internal.build.grants_child_fake"))
  assert(Fs.mkdirs(real .. "/dir"))
  assert(Fs.write(real .. "/dir/f", "kept\n"))
  assert(sys.symlink(real .. "/dir", real .. "/way"))
  local named = under(real, probe, { { path = real .. "/dir", access = "rn" } }, { "cat", real .. "/dir/f" })
  assert(named.code == 0 and named.said == "kept\n", named.said)
  local followed = start(real, probe, { { path = probe, access = "rx" }, { path = real .. "/way", access = "rn" } },
    { "print", "never" })
  assert(tostring(followed.refused):lower():find("stale", 1, true) ~= nil, tostring(followed.refused))
end
