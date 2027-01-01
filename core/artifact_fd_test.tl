--- The descriptor a portable start retains on its artifact -- through
--- which core/vfs.c reads the database the program carries -- is no
--- Lua program's: every binding that takes a descriptor refuses it
--- (core/check.h's `cosmic_checkfd`), and so does an open that would
--- reach it through /proc/<pid>/fd or /dev/fd. Without that a test
--- would read every module the program carries, past every key.
---
--- The worker that runs these is itself such a start (`cosmic test`
--- relaunches this program), so each test here has the descriptor to
--- try; where it runs from no portable artifact, there is none, and
--- each returns unchecked.

local sys = require("cosmic.sys")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local gen_syscalls = require("internal.build.gen_syscalls")
local _child = require("cosmic.child")
local _net = require("cosmic.net")

--- The binding headers, read for which of their bindings take a
--- descriptor.
-- Declared for the program's descriptor, which only a worker that runs the
-- whole program holds: one on a sealed database has none, so each test here
-- would skip, and no test would enter the bindings it tries.
local root_fixture = require("internal.build.root_fixture")
Test.policy{
  grants = {
    { path = "core/syscalls.h", letters = "r" },
    { path = "core/process.h", letters = "r" },
    { path = "core/socket.h", letters = "r" },
    { path = "o/cosmic.db", letters = "r" },
  },
}

local process = require("internal.cosmic.process")
local socket = require("internal.cosmic.socket")

--- The descriptor this process retains on its artifact, or nil for a
--- start from none: the one [`Proc.relaunch`] hands a child as its own.
local function artifact_fd(): integer?
  local relaunch, _ = Proc.relaunch()
  if relaunch == nil then return nil end
  local slot = math.tointeger(tonumber(relaunch.env["COSMIC_PORTABLE_ARTIFACT_FD"]))
  local fd = if slot ~= nil then relaunch.fds[slot] else nil end
  -- A held (sandboxed) worker of a portable run has the descriptor; one
  -- on a sealed database does not, and would check nothing.
  if fd == nil and relaunch.argv[2] == "--database" then
    error("this worker runs on a sealed database, which has no artifact descriptor to try")
  end
  return fd
end

--- The retained artifact descriptor, skipping the test where this start
--- retains none (a host program, or a native start).
local function artifact_fd_or_skip(): integer
  local fd = artifact_fd()
  if fd == nil then Test.skip("this start retains no portable artifact descriptor") end
  local held = assert(fd, "Test.skip ends the test where this start retains no descriptor")
  return held
end

--- Asserts calling `fn` raises, naming the artifact's descriptor.
local function refused(what: string, fn: function())
  local ok, why = pcall(fn)
  assert(not ok, what .. " took the artifact's retained descriptor")
  assert(tostring(why):find("retained artifact descriptor", 1, true) ~= nil,
    what .. " raised for another reason: " .. tostring(why))
end

--- Each binding that takes a descriptor, as a call that puts `fd` at
--- argument `at`, one of the positions its declaration names a
--- descriptor (internal.build.gen_syscalls's `descriptor`). Each call is refused before it does
--- anything, so the other arguments need only be well formed.
local cases: {string: function(at: integer, fd: integer)} = {
  close = function(_: integer, fd: integer) local _, _ = sys.close(fd) end,
  read = function(_: integer, fd: integer) local _, _ = sys.read(fd, 1) end,
  pread = function(_: integer, fd: integer) local _, _ = sys.pread(fd, 1, 0) end,
  write = function(_: integer, fd: integer) local _, _ = sys.write(fd, "") end,
  copy_file_range = function(at: integer, fd: integer)
    if at == 1 then local _, _ = sys.copy_file_range(fd, 1, 0) else local _, _ = sys.copy_file_range(0, fd, 0) end
  end,
  lseek = function(_: integer, fd: integer) local _, _ = sys.lseek(fd, 0, sys.SEEK_CUR) end,
  fstat = function(_: integer, fd: integer) local _, _ = sys.fstat(fd) end,
  dup = function(_: integer, fd: integer) local _, _ = sys.dup(fd) end,
  dup2 = function(at: integer, fd: integer)
    if at == 1 then local _, _ = sys.dup2(fd, 0) else local _, _ = sys.dup2(0, fd) end
  end,
  execve = function(_: integer, fd: integer) local _, _ = sys.execve("/none", { "none" }, {}, { [3] = fd }) end,
  epoll_ctl = function(at: integer, fd: integer)
    if at == 1 then
      local _, _ = sys.epoll_ctl(fd, "add", 0, sys.POLLIN, 0)
    else
      local _, _ = sys.epoll_ctl(0, "add", fd, sys.POLLIN, 0)
    end
  end,
  epoll_wait = function(_: integer, fd: integer) local _, _ = sys.epoll_wait(fd, 0) end,
  fd_flags = function(_: integer, fd: integer) local _, _ = sys.fd_flags(fd) end,
  watch_add = function(_: integer, fd: integer) local _, _ = sys.watch_add(fd, "/", false) end,
  watch_remove = function(_: integer, fd: integer) local _, _ = sys.watch_remove(fd, 1) end,
  watch_read = function(_: integer, fd: integer) local _, _ = sys.watch_read(fd) end,
  isatty = function(_: integer, fd: integer) sys.isatty(fd) end,
  ttyname = function(_: integer, fd: integer) local _, _ = sys.ttyname(fd) end,
  tcgetattr = function(_: integer, fd: integer) local _, _ = sys.tcgetattr(fd) end,
  -- The descriptor is checked before the opaque terminal state's length.
  tcsetattr = function(_: integer, fd: integer) local _, _ = sys.tcsetattr(fd, "") end,
  tcraw = function(_: integer, fd: integer) local _, _ = sys.tcraw(fd) end,
  tcsilent = function(_: integer, fd: integer) local _, _ = sys.tcsilent(fd) end,
  tcflush = function(_: integer, fd: integer) local _, _ = sys.tcflush(fd) end,
  winsize = function(_: integer, fd: integer) local _, _ = sys.winsize(fd) end,
  setwinsize = function(_: integer, fd: integer) local _, _ = sys.setwinsize(fd, 24, 80) end,
  controlling_terminal = function(_: integer, fd: integer) local _, _ = sys.controlling_terminal(fd) end,
  fsync = function(_: integer, fd: integer) local _, _ = sys.fsync(fd) end,
  full_fsync = function(_: integer, fd: integer) local _, _ = sys.full_fsync(fd) end,
  ftruncate = function(_: integer, fd: integer) local _, _ = sys.ftruncate(fd, 0) end,
  fchmod = function(_: integer, fd: integer) local _, _ = sys.fchmod(fd, 384) end,
  remove_held = function(_: integer, fd: integer) local _, _ = sys.remove_held(fd, "/none") end,
  futimens = function(_: integer, fd: integer) local _, _ = sys.futimens(fd, nil, nil, 0) end,
  flock = function(_: integer, fd: integer) local _, _ = sys.flock(fd, "exclusive") end,
  flock_kind = function(_: integer, fd: integer) local _, _ = sys.flock_kind(fd) end,
  lock_bytes = function(_: integer, fd: integer) local _, _ = sys.lock_bytes(fd, "unlock", 0, 1) end,
  lock_holder = function(_: integer, fd: integer) local _, _ = sys.lock_holder(fd, 0, 1) end,
  set_nonblocking = function(_: integer, fd: integer) local _, _ = sys.set_nonblocking(fd, false) end,
  fd_status = function(_: integer, fd: integer) local _, _ = sys.fd_status(fd) end,
  accept = function(_: integer, fd: integer) local _, _ = socket.accept(fd) end,
  adopt = function(_: integer, fd: integer) local _, _ = socket.adopt(fd) end,
  send = function(_: integer, fd: integer) local _, _ = socket.send(fd, "") end,
  sendfds = function(at: integer, fd: integer)
    if at == 1 then local _, _ = socket.sendfds(fd, { 0 }) else local _, _ = socket.sendfds(0, { fd }) end
  end,
  recvfds = function(_: integer, fd: integer) local _, _ = socket.recvfds(fd, 1) end,
  sendto = function(_: integer, fd: integer)
    local _, _ = socket.sendto(fd, "", { kind = "udp", host = "127.0.0.1", port = 1 })
  end,
  recvfrom = function(_: integer, fd: integer) local _, _ = socket.recvfrom(fd, 1) end,
  membership = function(_: integer, fd: integer)
    local _, _ = socket.membership(fd, "239.255.77.30", "127.0.0.1", true)
  end,
  multicast_interface = function(_: integer, fd: integer)
    local _, _ = socket.multicast_interface(fd, "127.0.0.1")
  end,
  multicast_hops = function(_: integer, fd: integer) local _, _ = socket.multicast_hops(fd, 1) end,
  multicast_loop = function(_: integer, fd: integer) local _, _ = socket.multicast_loop(fd, true) end,
  multicast_settings = function(_: integer, fd: integer) local _, _ = socket.multicast_settings(fd) end,
  bound = function(_: integer, fd: integer) local _, _ = socket.bound(fd) end,
  peer = function(_: integer, fd: integer) local _, _ = socket.peer(fd) end,
  peer_gone = function(_: integer, fd: integer) socket.peer_gone(fd) end,
  peer_user = function(_: integer, fd: integer) local _, _ = socket.peer_user(fd, false) end,
  peer_process = function(_: integer, fd: integer) local _, _ = socket.peer_process(fd) end,
  connected = function(_: integer, fd: integer) local _, _ = socket.connected(fd) end,
  reset_on_close = function(_: integer, fd: integer) local _, _ = socket.reset_on_close(fd) end,
  keepalive = function(_: integer, fd: integer) local _, _ = socket.keepalive(fd, 60) end,
  keepalive_settings = function(_: integer, fd: integer) local _, _ = socket.keepalive_settings(fd) end,
  shutdown = function(_: integer, fd: integer) local _, _ = socket.shutdown(fd, "both") end,
  recv = function(_: integer, fd: integer) local _, _ = socket.recv(fd, 1) end,
  unix_stream = function(_: integer, fd: integer) local _, _ = socket.unix_stream(fd) end,
  adopt_unix = function(_: integer, fd: integer) local _, _ = socket.adopt_unix(fd) end,
  poll = function(_: integer, fd: integer) local _, _ = sys.poll({ fd }, { sys.POLLIN }, 0) end,
  restrict_self = function(_: integer, fd: integer)
    local _, _ = process.restrict_self({ grants = {}, promises = {}, rlimits = {} }, { fd })
  end,
}

--- The bindings whose parameters `descriptor` names but that are
--- no descriptors of this process, as internal/build/c/rules.tl exempts them.
local not_descriptors: {string: boolean} = {
  relaunch = true, -- the numbers the child is to see its descriptors as
}

--- Every binding core/syscalls.h, core/process.h and core/socket.h declare to take a
--- descriptor refuses the artifact's at each such argument -- and one
--- declared from here on fails this test until it has a case above.
local function test_every_descriptor_argument_refuses_the_artifact_descriptor()
  local fd = artifact_fd_or_skip()
  local missing: mut {string} = {}
  local tried = 0
  for _, derivation in ipairs(gen_syscalls.targets) do
    local header = assert(Fs.read(derivation.target.header))
    local found = assert(gen_syscalls.read(header))
    for _, call in ipairs(found.calls) do
      for at, parameter in ipairs(call.parameters) do
        if gen_syscalls.descriptor(parameter) and
            not_descriptors[call.name] ~= true then
          local case = cases[call.name]
          if case == nil then
            missing[#missing + 1] = call.name
          else
            refused(call.name .. "'s argument " .. tostring(at), function() case(at, fd) end)
            tried = tried + 1
          end
        end
      end
    end
  end
  assert(#missing == 0, "bindings that take a descriptor with no case here: " ..
      table.concat(missing, ", "))
  assert(tried >= 18, "only " .. tostring(tried) .. " descriptor arguments were tried")
end

--- Each class whose descriptor fields a binding reads out of a table
--- (internal.build.gen_syscalls's `descriptor_field`), as a call that puts `fd` in
--- field `field` of one. Each call is refused before it does anything,
--- so the rest need only be well formed; a field with no case raises
--- naming itself, which fails the test.
local field_cases: {string: function(field: string, fd: integer)} = {
  SpawnOptions = function(field: string, fd: integer)
    local program, argv = "/nonexistent/program", { "program" }
    if field == "fds" then
      local _, _ = process.spawn({ path = program, argv = argv, fds = { [3] = fd } })
    elseif field == "stdin" or field == "stdout" or field == "stderr" then
      local _, _ = process.spawn({ path = program, argv = argv, stdin = if field == "stdin" then fd else nil end,
        stdout = if field == "stdout" then fd else nil end, stderr = if field == "stderr" then fd else nil end })
    else
      error("no case sets SpawnOptions." .. field)
    end
  end,
  Bind = function(field: string, fd: integer)
    assert(field == "fd", "no case sets Bind." .. field)
    local _, _ = process.spawn({ path = "/nonexistent/program", argv = { "program" },
      sandbox = { unveil = root_fixture.of { reads = {}, writes = {}, binds = { { path = "/nonexistent/bound", fd = fd, idmap = false } } } } })
  end,
  Relay = function(field: string, fd: integer)
    assert(field == "fd", "no case sets Relay." .. field)
    local _, _ = process.spawn({ path = "/nonexistent/program", argv = { "program" },
      sandbox = { offline = true, relay = { fd = fd } } })
  end,
}

--- The classes whose fields `descriptor_field` names but no binding
--- reads as a descriptor: answers, whose descriptors are this process's
--- to use, and constants.
local unread_classes: {string: boolean} = {
  Relaunch = true, -- Proc.relaunch's answer: its descriptors reach spawn only through `fds`
  TemporaryFile = true, -- mkstemp's answer
  Constants = true, -- EBADF, "the descriptor is not open", is an errno
}

--- Every class core/syscalls.h, core/process.h and core/socket.h declare
--- with a descriptor field: each such field, set to the artifact's
--- descriptor, is refused by the call that reads it (`field_cases`).
local function test_each_descriptor_field_refuses_the_artifact_descriptor()
  local fd = artifact_fd_or_skip()
  local missing: mut {string} = {}
  local tried = 0
  for _, derivation in ipairs(gen_syscalls.targets) do
    local header = assert(Fs.read(derivation.target.header))
    local found = assert(gen_syscalls.read(header))
    for _, class in ipairs(found.classes) do
      if unread_classes[class.name] ~= true then
        for _, field in ipairs(class.fields) do
          if gen_syscalls.descriptor_field(field) then
            local case = field_cases[class.name]
            if case == nil then
              missing[#missing + 1] = class.name .. "." .. field.name
            else
              refused(class.name .. "." .. field.name, function() case(field.name, fd) end)
              tried = tried + 1
            end
          end
        end
      end
    end
  end
  assert(#missing == 0, "descriptor fields with no case here: " .. table.concat(missing, ", "))
  assert(tried >= 6, "only " .. tostring(tried) .. " descriptor fields were tried")
end

local function test_a_descriptor_batch_refuses_the_retained_artifact_as_payload()
  local fd = artifact_fd_or_skip()
  refused("a descriptor batch payload", function() local _, _ = socket.sendfds(0, { fd }) end)
end

--- The artifact's descriptor is handed on only as [`Proc.relaunch`] hands
--- it: as the descriptor the child's environment names its artifact's
--- -- elsewhere in the map, or with no such environment, it is refused
--- -- and only by a process that may still run this program: a
--- sandboxed worker whose module does not declare `tool`, as this one
--- does not, is held from running it (internal/build/test_hold.tl), and refused
--- it even so. That a relaunch's own map
--- is taken, every start of this program through [`Test.cosmic`]
--- shows -- core/syscalls_test.tl hands one to [`process.spawn`] itself,
--- a `#!` line and `setsid` among them -- and every worker `cosmic test`
--- starts.
local function test_spawn_hands_the_artifact_descriptor_on_only_to_a_relaunch()
  local fd = artifact_fd_or_skip()
  local relaunch = Test.relaunch()
  local core = assert(relaunch.argv[1])
  local env: mut {string: string} = {}
  for name, value in pairs(relaunch.env) do env[name] = value end
  local slot = math.tointeger(tonumber(env["COSMIC_PORTABLE_ARTIFACT_FD"])) as integer -- checked: cast_refused
  refused("a map to another slot", function()
    local _, _ = process.spawn({ path = core, argv = { core }, environment = env, fds = { [slot - 1] = fd } })
  end)
  refused("a map with no environment", function()
    local _, _ = process.spawn({ path = core, argv = { core }, fds = { [slot] = fd } })
  end)
  if sys.getcwd() == "/tree" then
    refused("a relaunch's map, held from running the program", function()
      local _, _ = process.spawn({ path = core, argv = { core }, environment = env, fds = { [slot] = fd } })
    end)
  end
end

--- An open that reaches the artifact through a descriptor link --
--- /proc/self/fd/<it>, /dev/fd/<it>, or a link to either -- is refused
--- as a permission; one of any other descriptor still opens.
local function test_an_open_through_the_artifact_descriptor_is_refused(tmp: string)
  local fd = artifact_fd_or_skip()
  local plain = tmp .. "/plain"
  assert(Fs.write(plain, "text"))
  local other = assert(sys.open(plain, sys.O_RDONLY))
  for _, dir in ipairs({ "/proc/self/fd/", "/dev/fd/" }) do
    if sys.stat(dir .. tostring(other)) ~= nil then
      -- As given, spelled otherwise, through a link to it or to its
      -- directory: each refused, EACCES.
      local link, directory = tmp .. "/link", tmp .. "/directory"
      local _, _ = sys.unlink(link)
      local _, _ = sys.unlink(directory)
      assert(sys.symlink(dir .. tostring(fd), link))
      assert(sys.symlink(dir:sub(1, -2), directory))
      for _, name in ipairs({ dir .. tostring(fd), "/" .. dir .. tostring(fd), "/." .. dir .. tostring(fd), link,
          directory .. "/" .. tostring(fd) }) do
        local opened, trouble, errno = sys.open(name, sys.O_RDONLY)
        if opened ~= nil then local _, _ = sys.close(opened) end
        assert(opened == nil and errno == sys.EACCES, name .. " opened the artifact: " ..
            tostring(opened) .. " " .. tostring(trouble))
      end
      -- Through a thread's own descriptors, by name and relative to its
      -- directory.
      local pid = tostring(sys.getpid())
      if dir == "/proc/self/fd/" then
        for _, name in ipairs({ "/proc/thread-self/fd/" .. tostring(fd),
            "/proc/" .. pid .. "/task/" .. pid .. "/fd/" .. tostring(fd) }) do
          if sys.stat(name) ~= nil then
            local opened, trouble, errno = sys.open(name, sys.O_RDONLY)
            if opened ~= nil then local _, _ = sys.close(opened) end
            assert(opened == nil and errno == sys.EACCES, name .. " opened the artifact: " ..
                tostring(opened) .. " " .. tostring(trouble))
          end
        end
        local here, _ = sys.getcwd()
        local entered, _ = sys.chdir("/proc/" .. pid .. "/task/" .. pid)
        if entered then
          local task, _, task_errno = sys.open("fd/" .. tostring(fd), sys.O_RDONLY)
          if task ~= nil then local _, _ = sys.close(task) end
          assert(sys.chdir(assert(here)))
          assert(task == nil and task_errno == sys.EACCES,
            "a name relative to a task opened the artifact")
        end
      end
      local moved, _ = sys.getcwd()
      local entered, _ = sys.chdir(dir)
      if entered then
        local relative, _, relative_errno = sys.open(tostring(fd), sys.O_RDONLY)
        if relative ~= nil then local _, _ = sys.close(relative) end
        assert(sys.chdir(assert(moved)))
        assert(relative == nil and relative_errno == sys.EACCES,
          "a name relative to " .. dir .. " opened the artifact")
      end
      local again = assert(sys.open(dir .. tostring(other), sys.O_RDONLY))
      assert(sys.read(again, 16) == "text")
      assert(sys.close(again))
    end
  end
  assert(sys.close(other))
end

--- A call that would change the program through a descriptor link --
--- an open to write, chmod -- is tried in core/artifact_fd_tool_test.tl,
--- on a child whose artifact is a copy, so a regression damages only
--- the copy.

--- Every other descriptor is used as before.
local function test_other_descriptors_still_work(tmp: string)
  local path = tmp .. "/file"
  local fd = assert(sys.open(path, sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  assert(sys.write(fd, "hello") == 5)
  assert(sys.lseek(fd, 0, sys.SEEK_SET) == 0)
  assert(sys.read(fd, 16) == "hello")
  assert(sys.pread(fd, 3, 1) == "ell")
  assert(assert(sys.fstat(fd)).size == 5)
  local copy = assert(sys.dup(fd))
  assert(sys.fd_flags(copy) ~= nil)
  assert(sys.dup2(fd, copy))
  assert(sys.fsync(copy))
  assert(sys.ftruncate(copy, 2))
  assert(sys.pread(fd, 16, 0) == "he")
  assert(not sys.isatty(fd))
  assert(sys.set_nonblocking(fd, true))
  assert(((assert(sys.fd_status(fd))) & sys.O_NONBLOCK) ~= 0)
  assert(#assert(sys.poll({ fd }, { sys.POLLIN }, 0)) == 1)
  assert(sys.close(copy))
  assert(sys.close(fd))
end

--- A sandboxed worker whose test does not declare `tool`, as this one's
--- does not, has no name to read the program by: only its core, which
--- carries no database (internal/build/confine.tl's `worker_unveil`).
local function test_a_worker_that_is_not_a_tool_cannot_open_the_program()
  artifact_fd_or_skip()
  if sys.getcwd() ~= "/tree" then Test.skip("this worker's root is not the sandbox's /tree") end
  local program = assert(Proc.executable())
  local opened, _ = sys.open(program, sys.O_RDONLY)
  assert(opened == nil, "a worker that is not a tool opened " .. program)
end

--- `path` as a `file:` URI's path: every byte but an unreserved one or a
--- slash percent-escaped.
local function escaped(path: string): string
  return (path:gsub("[^%w/%-%._~]", function(c: string): string
    return string.format("%%%02X", (assert(c:byte(), "a matched byte")))
  end))
end

--- The program's database opens through core/vfs.c once, at start: a
--- later connection naming the program's path through that VFS -- raw
--- SQL's ATTACH, which reads a `file:` URI's `vfs=` on a connection
--- opened for URIs, as an immutable one is -- is refused every time, so
--- a test reads no module past internal/build/test_worker.tl's hold on the
--- store. An ordinary database still attaches on the same connection.
local function test_the_program_s_database_cannot_be_reopened(tmp: string)
  artifact_fd_or_skip()
  local program = assert(Proc.executable())
  local path = tmp .. "/plain.db"
  local writer = assert(Sqlite.open(path, { writable = true }))
  assert(writer:exec("CREATE TABLE t (v TEXT)"))
  assert(writer:close())
  local db = assert(Sqlite.open(path, { immutable = true }))
  local uri = "file:" .. escaped(program) .. "?vfs=cosmic&mode=ro&immutable=1"
  for _ = 1, 2 do
    local ok, trouble = db:exec("ATTACH '" .. uri .. "' AS program")
    assert(not ok, "reopened the program's database through " .. uri)
    assert(tostring(trouble) ~= "", "a refusal says why")
  end
  assert(db:exec("ATTACH 'file:" .. escaped(path) .. "?mode=ro' AS ordinary"))
  assert(db:exec("SELECT count(*) FROM ordinary.t"))
  assert(db:close())
end
