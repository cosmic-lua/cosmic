--- Building blocks for a test's fake main ([`cosmic.fake`]). Each step performs one action inside a child (such as
--- reading a file, creating a file, checking a limit, or testing a descriptor). A step returns nil to continue, or an
--- exit status to stop. When a step fails, it writes `fake: <what>: <why>` to stderr and returns 1.
---
--- A probe is a step that tests whether an operation is allowed (such as connecting, binding, or starting a child
--- under a policy). It writes the outcome (`connected` or the refusal reason) to stdout and returns nil, because
--- refusal is what the test checks rather than a fake failure. Steps that start a child keep its handle alive until
--- main ends. Call [`Steps.finish`] to exit via [`sys.exit`] so started children keep running.
---
---     local Steps = require("cosmic.fake.steps")
---     local function main(argv: {string}): integer
---       return Steps.cat(argv[2]) or Steps.print("read") or 0
---     end
---
--- @public

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local type Sandbox = require("cosmic.sandbox")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

local record Steps
  --- How [`Steps.swap`] swaps.
  record SwapOptions
    --- Whether to pause briefly between swaps so a multi-step walk can observe the tree whole.
    rests?: boolean
  end

  --- A case of a fake main: handed the words past its name, it returns
  --- the status to end with.
  type Case = function({string}): integer
end

--- Nesting depth of active [`Steps.attempt`] calls, which suppress failure messages.
local quiet = 0

--- Writes `fake: <what>: <why>` to stderr unless inside [`Steps.attempt`], and returns 1.
function Steps.fail(what: string, why: string): integer
  if quiet == 0 then
    local _, _ = Fs.stderr:write("fake: " .. what .. ": " .. why .. "\n")
  end
  return 1
end

--- Runs `step` while suppressing its failure output, and returns whether `step` returned nil. It works like `a || b`,
--- where `b` handles the failure.
function Steps.attempt(step: function(): integer?): boolean
  quiet = quiet + 1
  local ok, stopped = pcall(step)
  quiet = quiet - 1
  if not ok then error(stopped, 0) end
  return stopped == nil
end

--- Writes `data` to descriptor `fd`, as it is.
function Steps.put(fd: integer, data: string): integer?
  local ok, trouble = Fs.from_fd(fd):write(data)
  if not ok then return Steps.fail("write", tostring(trouble)) end
  return nil
end

--- Writes `text` and a newline to stdout.
function Steps.print(text: string): integer?
  return Steps.put(1, text .. "\n")
end

--- Writes file `path` to stdout, or copies stdin until EOF if `path` is nil.
function Steps.cat(path?: string): integer?
  if path ~= nil then
    local bytes, trouble = Fs.read(path)
    if bytes == nil then return Steps.fail(path, tostring(trouble)) end
    return Steps.put(1, bytes)
  end
  while true do
    local chunk, trouble = Fs.stdin:read(65536)
    if chunk == nil then return Steps.fail("stdin", tostring(trouble)) end
    if chunk == false then return nil end
    local stopped = Steps.put(1, chunk)
    if stopped ~= nil then return stopped end
  end
end

--- Writes `text` and a newline as the entire contents of `path`.
function Steps.write(path: string, text: string): integer?
  local ok, trouble = Fs.write(path, text .. "\n")
  if not ok then return Steps.fail(path, tostring(trouble)) end
  return nil
end

--- Creates a new file at `path` with `text` and a newline. Fails if `path` already exists.
function Steps.create(path: string, text: string): integer?
  local fd, trouble = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, 420)
  if fd == nil then return Steps.fail(path, trouble) end
  local written, write_trouble = sys.write(fd, text .. "\n")
  local _, _ = sys.close(fd)
  if written == nil then return Steps.fail(path, write_trouble) end
  return nil
end

--- Sets the mode bits of `path`, given in octal, as `chmod` does.
function Steps.chmod(path: string, octal: string): integer?
  local bits = math.tointeger(tonumber(octal, 8))
  if bits == nil or bits < 0 then return Steps.fail("chmod", "no mode " .. octal) end
  local ok, trouble = Fs.chmod(path, bits)
  if not ok then return Steps.fail(path, tostring(trouble)) end
  return nil
end

--- Writes `NAME=` and the variable's value, or `NAME unset`, followed by a newline, to stdout.
function Steps.env_of(name: string): integer?
  local value = Env.get(name)
  return Steps.print(if value ~= nil then name .. "=" .. value else name .. " unset" end)
end

local resources: {string:integer} = {
  nofile = sys.RLIMIT_NOFILE, fsize = sys.RLIMIT_FSIZE, cpu = sys.RLIMIT_CPU,
  core = sys.RLIMIT_CORE, nproc = sys.RLIMIT_NPROC,
}

--- Writes `<name> <soft> <hard>` and a newline to stdout for resource limit `name` (nofile, fsize, cpu, core, or
--- nproc).
function Steps.rlimit(name: string): integer?
  local resource = resources[name]
  if resource == nil then return Steps.fail("rlimit", "no resource " .. name) end
  local limits, trouble = sys.getrlimit(resource)
  if limits == nil then return Steps.fail("rlimit", trouble) end
  return Steps.print(name .. " " .. tostring(limits.soft) .. " " .. tostring(limits.hard))
end

--- Returns nil if descriptor `fd` is closed, or 1 if it is open.
function Steps.fd_closed(fd: integer): integer?
  if fd < 0 then return Steps.fail("fd-closed", "no descriptor " .. tostring(fd)) end
  local open, _ = sys.fstat(fd)
  if open ~= nil then return 1 end
  return nil
end

--- Writes the sorted entry names of directory `path` to stdout, one per line.
function Steps.list(path: string): integer?
  local names, trouble = Fs.list(path)
  if names == nil then return Steps.fail(path, tostring(trouble)) end
  local sorted: mut {string} = {}
  for _, name in ipairs(names) do
    sorted[#sorted + 1] = name
  end
  table.sort(sorted)
  local lines: mut {string} = {}
  for _, name in ipairs(sorted) do
    lines[#lines + 1] = name .. "\n"
  end
  return Steps.put(1, table.concat(lines))
end

--- Returns nil if `path` can be opened for appending without creating or modifying it.
function Steps.writable(path: string): integer?
  local fd, trouble = sys.open(path, sys.O_WRONLY | sys.O_APPEND)
  if fd == nil then return Steps.fail(path, trouble) end
  local _, _ = sys.close(fd)
  return nil
end

--- Empties `path` by opening it for writing with O_TRUNC.
function Steps.truncate(path: string): integer?
  local fd, trouble = sys.open(path, sys.O_WRONLY | sys.O_TRUNC)
  if fd == nil then return Steps.fail(path, trouble) end
  local _, _ = sys.close(fd)
  return nil
end

--- Empties `path` by opening it for reading with O_TRUNC, which requests no write permission.
function Steps.truncate_unwritten(path: string): integer?
  local fd, trouble = sys.open(path, sys.O_RDONLY | sys.O_TRUNC)
  if fd == nil then return Steps.fail(path, trouble) end
  local _, _ = sys.close(fd)
  return nil
end

--- Makes directory `path` and its parents.
function Steps.mkdirs(path: string): integer?
  local ok, trouble = Fs.mkdirs(path)
  if not ok then return Steps.fail(path, tostring(trouble)) end
  return nil
end

--- Makes a named pipe at `path`.
function Steps.mkfifo(path: string): integer?
  local ok, trouble = sys.mkfifo(path)
  if not ok then return Steps.fail(path, trouble) end
  return nil
end

--- Renames `from` to `to`.
function Steps.rename(from: string, to: string): integer?
  local ok, trouble = sys.rename(from, to)
  if not ok then return Steps.fail(from, trouble) end
  return nil
end

--- Makes a link to `target` at `path`.
function Steps.symlink(target: string, path: string): integer?
  local ok, trouble = sys.symlink(target, path)
  if not ok then return Steps.fail(path, trouble) end
  return nil
end

--- Removes the file `path`.
function Steps.remove(path: string): integer?
  local ok, trouble = sys.unlink(path)
  if not ok then return Steps.fail(path, trouble) end
  return nil
end

--- Removes the empty directory `path`.
function Steps.rmdir(path: string): integer?
  local ok, trouble = sys.rmdir(path)
  if not ok then return Steps.fail(path, trouble) end
  return nil
end

--- Runs `argv` and waits for it to exit. Returns nil on status 0, the exit status on failure (128 plus signal number
--- if signaled), or 127 if it could not start.
function Steps.run(argv: {string}): integer?
  local result, _ = Child.run(argv, { timeout_ns = Child.FOREVER, process_group = false })
  if result == nil then return 127 end
  if not result.ok then return Child.shell_status(result) end
  return nil
end

--- Handles started by [`Steps.start`], retained so garbage collection does not close them and kill their processes.
--- [`Steps.finish`] exits via [`sys.exit`] to keep them running.
local started: mut {Child.Handle} = {}

--- Starts `argv` and goes on, leaving it running.
function Steps.start(argv: {string}): integer?
  local handle, trouble = Child.start(argv, { timeout_ns = Child.FOREVER, process_group = false })
  if handle == nil then return Steps.fail("start", tostring(trouble)) end
  started[#started + 1] = handle
  return nil
end

--- Exits with `status` via [`sys.exit`] if any child was started, so started children keep running. Otherwise returns
--- `status`.
function Steps.finish(status: integer): integer
  if #started > 0 then sys.exit(status) end
  return status
end

--- Connects to the unix socket `path` and writes `connected` or the error to stdout.
function Steps.connect(path: string): integer?
  local conn, trouble = Net.connect(Net.unix(path), { timeout_ns = Clock.seconds(5) })
  if conn == nil then return Steps.print(tostring(trouble)) end
  local _, _ = conn:close()
  return Steps.print("connected")
end

--- Connects to `host`:`port` over TCP and writes `connected` or the error to stdout.
function Steps.connect_tcp(host: string, port: integer): integer?
  if port < 0 or port > 65535 then
    return Steps.fail("connect-tcp", "no port " .. tostring(port))
  end
  local conn, trouble = Net.connect(Net.tcp(host, port), { timeout_ns = Clock.seconds(5) })
  if conn == nil then return Steps.print(tostring(trouble)) end
  local _, _ = conn:close()
  return Steps.print("connected")
end

--- Writes this process's pid and a newline as the entire contents of `path`.
function Steps.write_pid(path: string): integer?
  return Steps.write(path, tostring(sys.getpid()))
end

--- Waits until `path` exists, a few milliseconds at a time.
function Steps.wait_for(path: string): integer?
  while true do
    local there, _ = Fs.status(path)
    if there ~= nil and there.exists then return nil end
    assert(Clock.sleep(Clock.ms(5)))
  end
end

--- Sleeps until it is ended.
function Steps.sleep_forever(): integer
  while true do assert(Clock.sleep(Clock.seconds(1))) end
end

local signals: {string:integer} = {
  TERM = sys.SIGTERM, INT = sys.SIGINT, KILL = sys.SIGKILL, HUP = sys.SIGHUP,
}

--- Sends signal `name` (TERM, INT, KILL, HUP) to `pid` (negative for a process group), or to itself if `pid` is nil.
--- When signaling itself, waits up to two seconds for the signal to end the process; otherwise reports the timeout
--- and returns 4. Fails if `pid` is 0 or -1, which name no single process or group.
function Steps.signal(name: string, pid?: integer): integer?
  local signal = signals[name]
  if signal == nil then return Steps.fail("signal", "no signal " .. name) end
  local target = pid or sys.getpid()
  if target == 0 or target == -1 then
    return Steps.fail("signal", "refusing pid " .. tostring(target) .. ", which names no one process or group")
  end
  local ok, trouble = sys.kill(target, signal)
  if not ok then return Steps.fail("signal", trouble) end
  if pid ~= nil then return nil end
  assert(Clock.sleep(Clock.seconds(2)))
  local _, _ = Fs.stderr:write("fake: signal: SIG" .. name .. " sent to itself did not end it in 2 s\n")
  sys.exit(4)
end

--- Returns the pid stored in `path`. Writes the error to stderr and returns nil if `path` cannot be read or holds no
--- pid.
function Steps.pid_in(path: string): integer?
  local held, trouble = Fs.read(path)
  if held == nil then
    Steps.fail(path, tostring(trouble))
    return nil
  end
  local pid = math.tointeger(tonumber(String.trim(held)))
  if pid == nil then Steps.fail(path, "no pid in it") end
  return pid
end

--- Appends `text` and a newline to `path`, creating the file if it does not exist.
function Steps.append(path: string, text: string): integer?
  local ok, trouble = Fs.append(path, text .. "\n")
  if not ok then return Steps.fail(path, tostring(trouble)) end
  return nil
end

--- Writes file `path` to stdout if readable. Does nothing and returns nil if it cannot be read.
function Steps.cat_quiet(path: string): integer?
  local bytes, _ = Fs.read(path)
  if bytes == nil then return nil end
  return Steps.put(1, bytes)
end

--- Returns true if `path` exists, treating stat errors as absence.
function Steps.exists(path: string): boolean
  local there, _ = Fs.status(path)
  return there ~= nil and there.exists == true
end

--- Returns nil if `path` exists, or fails if it does not.
function Steps.present(path: string): integer?
  if Steps.exists(path) then return nil end
  return Steps.fail(path, "not there")
end

--- Sleeps `ms` milliseconds.
function Steps.sleep(ms: integer): integer?
  if ms < 0 then return Steps.fail("sleep", "no time " .. tostring(ms)) end
  assert(Clock.sleep(Clock.ms(ms)))
  return nil
end

--- Copies file `from` to `to`.
function Steps.copy(from: string, to: string): integer?
  local bytes, trouble = Fs.read(from)
  if bytes == nil then return Steps.fail(from, tostring(trouble)) end
  local ok, write_trouble = Fs.write(to, bytes)
  if not ok then return Steps.fail(to, tostring(write_trouble)) end
  return nil
end

--- Writes the working directory and a newline to stdout if `path` is nil, or as the entire contents of `path`.
function Steps.cwd(path?: string): integer?
  local here, trouble = sys.getcwd()
  if here == nil then return Steps.fail("cwd", trouble) end
  if path == nil then return Steps.print(here) end
  return Steps.write(path, here)
end

--- Writes the count of lines in `path` containing `text`, followed by a newline, to stdout.
function Steps.grep_count(path: string, text: string): integer?
  local bytes, trouble = Fs.read(path)
  if bytes == nil then return Steps.fail(path, tostring(trouble)) end
  local count = 0
  for line in bytes:gmatch("[^\n]*") do
    if line ~= "" and line:find(text, 1, true) ~= nil then count = count + 1 end
  end
  return Steps.print(tostring(count))
end

--- Starts `argv` up to `count` times, leaving each child running. Writes `started <n>` to stdout, followed by
--- ` then <why>` if a start failed.
function Steps.start_count(count: integer, argv: {string}): integer?
  if count < 0 then return Steps.fail("start-count", "no count " .. tostring(count)) end
  local made = 0
  local refusal = ""
  for _ = 1, count do
    local handle, trouble = Child.start(argv, { timeout_ns = Child.FOREVER, process_group = false })
    if handle == nil then
      refusal = tostring(trouble)
      break
    end
    started[#started + 1] = handle
    made = made + 1
  end
  return Steps.print("started " .. tostring(made) .. (if refusal ~= "" then " then " .. refusal else "" end))
end

--- Sets both soft and hard limits of `name` (as in [`Steps.rlimit`]) to `limit`, and writes `set` to stdout.
function Steps.setrlimit(name: string, limit: integer): integer?
  local resource = resources[name]
  if resource == nil then return Steps.fail("setrlimit", "no resource " .. name) end
  if limit < 0 then return Steps.fail("setrlimit", "no limit " .. tostring(limit)) end
  local ok, trouble = sys.setrlimit(resource, limit, limit)
  if not ok then return Steps.fail("setrlimit", trouble) end
  return Steps.print("set")
end

--- Writes `pgid <n>` to stdout for the process group of `pid` (0 for this process).
function Steps.getpgid(pid: integer): integer?
  if pid < 0 then return Steps.fail("getpgid", "no pid " .. tostring(pid)) end
  local group, trouble = sys.getpgid(pid)
  if group == nil then return Steps.fail("getpgid", trouble) end
  return Steps.print("pgid " .. tostring(group))
end

local function round_trip(address: Net.Address): integer?
  local server, trouble = Net.listen(address, { timeout_ns = Clock.seconds(5) })
  if server == nil then return Steps.print(tostring(trouble)) end
  local to = if address.kind == "unix" then address else Net.tcp(assert(address.host), assert(server.address.port)) end
  local conn, connect_trouble = Net.connect(to, { timeout_ns = Clock.seconds(5) })
  if conn == nil then
    local _, _ = server:close()
    return Steps.print(tostring(connect_trouble))
  end
  local accepted, accept_trouble = server:accept()
  local _, _ = conn:close()
  local _, _ = server:close()
  if accepted == nil then return Steps.print(tostring(accept_trouble)) end
  local _, _ = accepted:close()
  return Steps.print("connected")
end

--- Listens over TCP on `host` at an ephemeral port, connects to it, and accepts the connection. Writes `connected` or
--- the error to stdout.
function Steps.loopback_tcp(host: string): integer?
  return round_trip(Net.tcp(host, 0))
end

--- Listens on the unix socket `path`, connects to it, and accepts the connection. Writes `connected` or the error to
--- stdout.
function Steps.loopback_unix(path: string): integer?
  return round_trip(Net.unix(path))
end

--- Listens on `host`:`port` over TCP and closes the listener. Writes `bound` or the error to stdout.
function Steps.bind_tcp(host: string, port: integer): integer?
  if port < 0 or port > 65535 then return Steps.fail("bind-tcp", "no port " .. tostring(port)) end
  local server, trouble = Net.listen(Net.tcp(host, port), { timeout_ns = Clock.seconds(5) })
  if server == nil then return Steps.print(tostring(trouble)) end
  local _, _ = server:close()
  return Steps.print("bound")
end

--- Repeats until file `stop` exists: moves `dir` to `aside`, puts a link to `target` at `dir`, and moves `aside`
--- back. This mimics a program writing beneath a grant while a sandbox starts. With `opts.rests`, it leaves `dir` in
--- place for one millisecond after every three milliseconds of swaps, so a multi-step walk sometimes sees it intact.
function Steps.swap(dir: string, aside: string, target: string, stop: string, opts?: Steps.SwapOptions): integer
  local rest = Clock.monotonic_ns() + Clock.ms(3)
  while true do
    local stopped, _, _ = sys.access(stop, 0)
    if stopped then break end
    assert(sys.rename(dir, aside))
    assert(sys.symlink(target, dir))
    assert(sys.unlink(dir))
    assert(sys.rename(aside, dir))
    if opts ~= nil and opts.rests == true and Clock.monotonic_ns() >= rest then
      assert(Clock.sleep(Clock.ms(1)))
      rest = Clock.monotonic_ns() + Clock.ms(3)
    end
  end
  return 0
end

--- Writes the octal permission bits of `path` and a newline to stdout.
function Steps.mode(path: string): integer?
  local st, trouble = sys.stat(path)
  if st == nil then return Steps.fail(path, trouble) end
  return Steps.print(string.format("%o", st.mode & 0xfff))
end

--- Writes the sorted paths of all writable files under `root` to stdout, one per line.
function Steps.find_writable(root: string): integer?
  local lines: mut {string} = {}
  local pending: mut {string} = { root }
  while #pending > 0 do
    local directory = assert(table.remove(pending), "pending is not empty")
    local entries, _ = sys.readdir(directory)
    if entries ~= nil then
      local names: mut {string} = {}
      for name in pairs(entries) do
        names[#names + 1] = name
      end
      table.sort(names)
      for _, name in ipairs(names) do
        local path = directory .. "/" .. name
        if entries[name] == "dir" then
          pending[#pending + 1] = path
        elseif entries[name] == "file" then
          -- A listing may take a device bound over an entry for the file it hides.
          local st, _ = sys.stat(path)
          local fd: integer? = nil
          if st ~= nil and st.kind == "file" then
            local opened, _ = sys.open(path, sys.O_WRONLY | sys.O_APPEND)
            fd = opened
          end
          if fd ~= nil then
            local _, _ = sys.close(fd)
            lines[#lines + 1] = path .. "\n"
          end
        end
      end
    end
  end
  return Steps.put(1, table.concat(lines))
end

--- Runs `argv` in a file-isolated child granted to execute `argv[1]`, `letters` on `.` ("r" if nil), and `loopback`
--- if given. Writes `exit <status>` and the child's output to stdout, or the error if it did not start.
function Steps.run_isolated(argv: {string}, loopback?: {string}, letters?: string): integer?
  if #argv == 0 then return Steps.fail("run-isolated", "no program") end
  local grants: mut {Sandbox.Grant} = { { path = argv[1]!, letters = "rx" }, { path = ".", letters = letters or "r" } }
  for _, address in ipairs(loopback or {}) do
    grants[#grants + 1] = { loopback = address }
  end
  local result, trouble = Child.run(argv, { timeout_ns = Child.FOREVER, policy = {
    isolate = { "file" }, grants = grants }, stdout = "capture", stderr = "stdout" })
  if result == nil then return Steps.print(tostring(trouble)) end
  return Steps.put(1, "exit " .. tostring(result.code) .. "\n" .. (result.stdout or ""))
end

--- Starts `program` with the same isolation as [`Steps.run_isolated`] and closes it. Writes `started` or the error to
--- stdout.
function Steps.start_isolated(program: string): integer?
  local handle, trouble = Child.start({ program }, { timeout_ns = Child.FOREVER, policy = {
    isolate = { "file" }, grants = { { path = program, letters = "rx" },
      { path = ".", letters = "r" } } } })
  if handle == nil then return Steps.print(tostring(trouble)) end
  local _, _ = handle:close()
  return Steps.print("started")
end

--- Writes `text` and a newline to descriptor `fd`.
function Steps.write_fd(fd: integer, text: string): integer?
  if fd < 0 then return Steps.fail("write-fd", "no descriptor " .. tostring(fd)) end
  return Steps.put(fd, text .. "\n")
end

--- Runs the entry in `cases` named by `argv[1]`, passing the remaining arguments. If no case matches, it fails and
--- reports that `fake` has no such case.
function Steps.dispatch(fake: string, cases: {string:Steps.Case}, argv: {string}): integer
  local name = argv[1] or ""
  local words: mut {string} = {}
  for i = 2, #argv do
    words[#words + 1] = argv[i]
  end
  local case = cases[name]
  if case == nil then return Steps.fail(fake, "no case " .. name) end
  return case(words)
end

--- Parses `word` as an integer, or returns -1 if invalid (which numeric steps reject).
function Steps.int(word: string): integer
  return math.tointeger(tonumber(word)) or -1
end

return Steps
