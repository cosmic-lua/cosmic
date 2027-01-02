--- @public
--- The worker for `cosmic agent`'s `run` tool: one `cosmic agent worker` process per session. It checks and runs the
--- Teal snippets the model sends, one after another, under the same sandbox as the other tools. It starts on the
--- first `run` call and lives until the session ends. A timed-out snippet or a user-stopped turn ends the worker, and
--- the next `run` starts a new one. Its checker lives as long as the worker does, so a snippet that requires modules
--- from an earlier snippet checks in a few milliseconds.
---
---     local w = Worker.new()
---     local answer = assert(Worker.run(w, "print(1)", { cwd = "/work", seconds = 30 }))
---     print(answer["output"]) -- 1
---     Worker.close(w)
---
--- The worker reads requests as one JSON object per line (`{"id":1,"code":"..."}`). Each response line holds the
--- request's `id` and one of:
--- - `refused`: the checker's lines, when the snippet did not run.
--- - `ok` true and `value`: the JSON of what the snippet returned (if any), at most 64KB.
--- - `ok` false and `error`: when the snippet raised.
--- - `error` alone: when the worker could not read the request.
---
--- A response for a snippet that ran may also hold `changes`, the files changed through Host.edit and Host.write, for
--- a person to see.
---
--- A snippet's standard output and standard error go to the worker's standard error. This module reads that pipe
--- while the snippet runs, between the request's marks ([`Worker.mark`]). An `ok` response gains `bytes` (total bytes
--- written) and `output`. If output is 64KB or less, `output` holds all of it as UTF-8. Otherwise `output` holds the
--- first 16KB and last 48KB with a line between them showing how many bytes were cut, and the response also sets
--- `cut` to true, and `head_bytes` and `tail_bytes` to the length of each part. Only the start and end are held, so a
--- snippet that prints without end fills no file.
---
--- Before its response line, a snippet may call the agent ([`cosmic.agent.host`]) with
--- `{"id":1,"call":"history","call_id":1,"args":{...}}`. [`Worker.Options.serve`] handles the call in the agent and
--- writes the reply back to the worker's input with the same `call_id`: `{"call_id":1,"reply":...}` or
--- `{"call_id":1,"failed":"..."}`.
---
--- The checker refuses globals, so a snippet writes to a file to keep state for the next one. Its standard input is
--- /dev/null.
---
--- Under a policy, the worker uses the same sandbox as Host.bash's programs, with these changes. When
--- [`Worker.Options.commands`] is false, no grant keeps `x` and it has no fork promise, so no program can run (on
--- macOS, `r` still lets dyld map a library, as the profile allows). It also starts as this program, with no grant on
--- its own file. It does not get a nest promise that the policy holds, because this program cannot be started again
--- under nest. Without nest, Landlock holds its files too. Its environment comes from the policy alone, so none of
--- the user's keys reach it. With no policy (`--sandbox off`), it inherits the agent's whole environment, including
--- the API key, and so does anything it runs.
---
--- With commands enabled, under a policy whose HOME it may write and run in (cosmic.agent.policy's kept home), its
--- TMPDIR is a private directory there, `agent-tmp.XXXXXX/tmp`, open to its user alone (0700). A test or build that
--- writes a program to its temporary directory can run it, which the sandbox's /tmp refuses. The directory is removed
--- with the worker; one left behind by a killed agent is removed when the next worker starts.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local String = require("cosmic.string")
local Sandbox = require("cosmic.sandbox")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

local record Worker
  --- The maximum bytes of a snippet's output that a result holds: 64KB.
  OUTPUT_BYTES: integer
  --- The maximum bytes a program given an input returns ([`Worker.program`]): 512 MiB.
  ANSWER_BYTES: integer

  --- Returns the mark the worker writes to its output before (`kind` "start") and after ("end") the output of request
  --- `id`. Output before the start mark does not belong to that request, because a program started by an earlier
  --- snippet may still write. The id keeps one request's marks from ending another's. A snippet that prints its own
  --- end mark ends its own output.
  mark: function(kind: string, id: integer): string

  --- Returns the last `most` bytes of `text` ([`Worker.OUTPUT_BYTES`] by default), starting at a UTF-8 character
  --- boundary.
  tail: function(text: string, most?: integer): string

  --- Options for running one snippet.
  record Options
    --- Where the worker starts: the session's working directory.
    cwd: string
    --- The sandbox policy (cosmic.agent.policy), or nil for no policy.
    policy?: Sandbox.Policy
    --- Maximum run time for the snippet in seconds, or nil or 0 for no limit. Time spent waiting on `ask_connect`
    --- does not count, up to five minutes.
    seconds?: integer
    --- Returns whether the user stopped the turn. Returning true ends the worker like a timeout.
    stopped?: function(): boolean
    --- Handles a call the snippet makes ([`cosmic.agent.host`]), returning a reply or a failure; nil serves no calls.
    --- Runs in the agent outside the sandbox, so it validates its input as a tool does.
    serve?: Worker.Serve
    --- Whether a snippet may run programs (Host.bash, cosmic.child). When false, the policy blocks new processes and
    --- program execution, so the snippet can only use what the agent serves and what its grants allow. That holds under
    --- a policy on Linux and macOS; with no policy, a snippet may still run programs. On macOS, a start that cannot
    --- boot its core restricted ([`Child.start`]'s `booted`, when the core is under a `w` or `c` grant) grants the core
    --- `rx`, so the worker can still run its core there. A run whose commands differ from the running worker's starts a
    --- new worker. Defaults to false.
    commands?: boolean
    --- Sources a snippet may load code from, beside Host and its MCP modules: "cosmic" for the standard library, and
    --- a directory for the modules in that tree (for example, `require("util")` reads its `util.tl`, and "." is the
    --- working directory). `NAME=MODULE` names a module of these sources, not of an MCP server, that each
    --- snippet has without a require: with "Window=lib.window", `Window.list()` calls that module's function. A file
    --- still requires it. {} loads no modules and no other code, since a snippet never has `load`, `loadfile` or
    --- `dofile`. Defaults to [`Worker.MODULES`]. A run whose modules differ from the running worker's starts a new
    --- worker.
    modules?: {string}
  end

  --- Default module sources when [`Worker.Options`] lists none: the standard library and the working directory's
  --- tree.
  MODULES: {string}

  --- Tells a model how to give a snippet more time.
  LONGER: string

  --- Time budget for a call a snippet makes. A long call checks it and stops when time runs out.
  record Budget
    --- Returns true if the snippet's time ran out or the user stopped the turn.
    over: function(): boolean
    --- Returns the time left for the snippet in nanoseconds, 0 if time ran out, or nil if there is no limit.
    left: function(): integer?
    --- As `left`, for a program that the snippet waits for. It ends a little before the snippet's own time
    --- ([`HAND_OVER`]), so that the snippet can still tell what the program wrote.
    program_left: function(): integer?
  end

  --- Serves a snippet's call `name` with `args`.
  type Serve = function(name: string, args: Json.Value, budget: Budget): (Json.Value) | (nil, Failure)

  --- A worker's temporary directory in the commands' home.
  record Temp
    --- Real path of the directory inside the home.
    path: string
    --- Open file descriptor for the directory, locked while the worker runs so another agent's sweep does not remove
    --- it.
    fd: integer
  end

  --- A session's worker state. No worker runs until the first snippet.
  record Set
    --- Command that starts the worker. Defaults to `cosmic agent worker` using this executable.
    argv: {string}
    --- Optional start options beside its pipes: `env` and `fds` (for tests), and `ask_connect`. Under a policy,
    --- `ask_connect` is called for a target that no grant names, in a run ([`Poll.run`]) that ends after the worker.
    base?: Child.Options
    --- The running worker handle, or nil when no worker is running.
    mut handle?: Child.Handle
    --- Its response lines.
    mut lines?: Stream.Lines
    --- Its requests.
    mut writer?: Stream.Writer
    --- The output of its snippets.
    mut output?: Stream.Reader
    --- Policy the running worker started under. A run with a different policy starts a new worker.
    mut held?: Sandbox.Policy
    --- Whether the running worker started with commands enabled. A run with a different setting starts a new worker.
    mut held_commands?: boolean
    --- Module sources the running worker loads code from, joined by commas ([`Worker.Options`] `modules`).
    mut held_modules?: string
    --- The id the next request is sent with.
    mut next: integer
    --- Temporary directory of the running worker, or nil when it uses the sandbox's own.
    mut temp?: Worker.Temp
    --- Number of connections waiting for `base`'s `ask_connect` to reply.
    mut asking: integer
    --- How many such waits there were ([`Worker.asked`]).
    mut asks: integer
    --- How many workers it started.
    mut started: integer
  end

  --- The worker's result for a snippet: its response line combined with the output the agent read (see above).
  type Answer = {string: Json.Value}
end

--- How often a response wait checks whether the user stopped the turn.
local STOP_CHECK <const> = Clock.ms(100)

--- Minimum wait time to read a response that may already be ready, even after the snippet times out.
local LAST_LOOK <const> = Clock.ms(10)

--- Maximum total time added to a snippet's deadline while its connections wait for a user's reply.
local MOST_ASKED <const> = Clock.minutes(5)

--- Maximum time to wait for a finished snippet's output to end.
local OUTPUT_WAIT <const> = Clock.seconds(5)

Worker.MODULES = { "cosmic", "." }

--- Returns the name and the module of `source` if it is a `NAME=MODULE` of [`Worker.Options`] `modules`, or nil.
function Worker.named(source: string): (string, string) | (nil, nil)
  local name, module = source:match("^([%a_][%w_]*)=([%w_.]+)$")
  if name == nil or module == nil then return nil, nil end
  return name, module
end

--- Returns a new set with no running worker. When started, the worker runs `argv` (if given) with `env`, `fds` and
--- `ask_connect` from `base`.
function Worker.new(argv?: {string}, base?: Child.Options): Worker.Set
  local command = argv
  if command == nil then
    local self, _ = Proc.executable()
    command = { self or "cosmic", "agent", "worker" }
  end
  return { argv = command, base = base, next = 1, asking = 0, asks = 0, started = 0 }
end

--- Prefix for a worker's temporary directory name, followed by six random characters.
local TEMP <const> = "agent-tmp."

--- Subdirectory used as TMPDIR, so a command that removes and recreates TMPDIR leaves the lock on the parent
--- directory in place.
local TEMP_DIR <const> = "tmp"

--- How long a new temporary directory waits for another agent's sweep to finish checking it, in ms.
local TEMP_WAIT_MS <const> = 2000

--- Timeout for reopening a directory that a command made inaccessible.
local OPEN_UP <const> = Clock.seconds(5)

--- Time budget for sweeping stale temporary directories, regardless of how many a command created.
local SWEEP <const> = Clock.seconds(5)

--- Restores user rwx permissions on temporary directory `path` (recursively when `whole` is true) if a command
--- removed them. Runs chmod in a sandbox limited to `home` and system programs. Another session's command could plant
--- a symlink at `path` that chmod follows, so the sandbox limits chmod to what any session's commands can already
--- change.
local function open_up(path: string, home: string, whole: boolean)
  local argv: mut {string} = { "/bin/chmod", "u+rwx", path }
  if whole then table.insert(argv, 2, "-R") end
  local policy: Sandbox.Policy = { isolate = if Sandbox.on_macos() then nil else { "file" } end,
    grants = { { profile = "system" }, { path = home, letters = "rwc" }, { calls = "fattr" } } }
  local _, _ = Child.run(argv, { cwd = home, policy = policy, stdin = "null", stdout = "null", stderr = "null",
    timeout_ns = OPEN_UP })
end

--- Removes the temporary directory `path` in `home`, restoring permissions first if a command made it unwritable or
--- unreadable. Anything that still fails to remove is left for the next worker's sweep.
local function remove_temp(path: string, home: string)
  local removed, _ = Fs.remove_tree(path)
  if removed then return end
  open_up(path, home, true)
  local _, _ = Fs.remove_tree(path)
end

--- Removes `temp` and closes its lock descriptor.
local function drop_temp(temp: Worker.Temp)
  remove_temp(temp.path, Fs.dirname(temp.path))
  local _, _ = sys.close(temp.fd)
end

--- Returns the HOME directory that `held` grants all four letters to. Returns nil if there is none, such as in read
--- mode, without commands, or when HOME is the sandbox's own /tmp.
local function running_home(held: Sandbox.Policy): string?
  local home = ((held.setup or {}).set_env or {})["HOME"]
  if home == nil then return nil end
  for _, grant in ipairs(Sandbox.paths(held)) do
    if grant.path == home and grant.from == nil and grant.letters == "rwxc" then return home end
  end
  return nil
end

--- Opens the temporary directory `path` to lock it. Because a command may have replaced `path`, symlinks are not
--- followed and a FIFO does not block.
local function open_temp(path: string): (integer) | (nil, Failure)
  local fd, why, errno = sys.open(path, sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_NONBLOCK)
  if fd == nil then return nil, Failure.of_errno(errno, why, path) end
  return fd
end

--- Removes temporary directories in `home` that no live agent holds, stopping after [`SWEEP`] elapses. Any remaining
--- directories wait for the next worker's sweep.
local function sweep_temps(home: string)
  local names, _ = Fs.list(home)
  local over = Clock.monotonic_ns() + SWEEP
  for _, name in ipairs(names or {}) do
    if Clock.monotonic_ns() > over then return end
    if name:match("^agent%-tmp%.%w%w%w%w%w%w$") then
      local path = home .. "/" .. name
      local fd, _ = open_temp(path)
      local st, _ = sys.lstat(path)
      if fd == nil and st ~= nil and st.kind == "dir" then
        -- A directory inaccessible to its owner cannot be locked. Reopening it does not disturb a live agent holding
        -- it.
        open_up(path, home, false)
        local opened, _ = open_temp(path)
        fd = opened
      end
      if fd ~= nil then
        local dead, _ = sys.flock(fd, "exclusive", 0)
        if dead then remove_temp(path, home) end
        local _, _ = sys.close(fd)
      end
    end
  end
end

--- Creates a new temporary directory in `home` without following symlinks, since a command can write `home`. If the
--- file system cannot lock it, the directory is kept unlocked; a sweep's lock will likely fail there too and remove
--- nothing. TODO: keep a sweep off a live worker's directory when two hosts share the home and keep directory locks
--- local (as Linux's NFS client does), once an agent's home is meant to be shared across hosts.
local function new_temp(home: string): (Worker.Temp) | (nil, Failure)
  sweep_temps(home)
  -- Another agent's sweep may lock and remove the new directory before this worker locks it, so retry with a new one.
  local why: Failure = Failure.new("another agent took each directory made there", home)
  for _ = 1, 8 do
    local path, made_why, made_errno = sys.mkdtemp(home .. "/" .. TEMP .. "XXXXXX")
    if path == nil then return nil, Failure.of_errno(made_errno, made_why, home) end
    local fd, open_why = open_temp(path)
    if fd == nil then
      why = open_why
    else
      local locked, lock_why, lock_errno = sys.flock(fd, "exclusive", TEMP_WAIT_MS)
      local lock_error = if locked then "" else sys.errno_name(lock_errno) end
      local taken = lock_error == "ETIMEDOUT" or lock_error == "EINTR"
      local there, _ = sys.lstat(path)
      if there ~= nil and not taken then
        -- Create inside the locked directory regardless of path changes, and require it to be new so a command cannot
        -- pre-create it.
        local made, inner_why, inner_errno = sys.mkdirat(fd, TEMP_DIR, 0x1c0)
        if made then return { path = path, fd = fd } end
        why = Failure.of_errno(inner_errno, inner_why, path .. "/" .. TEMP_DIR)
      elseif not locked then
        why = Failure.of_errno(lock_errno, lock_why, path)
      end
      local _, _ = sys.close(fd)
    end
    -- Still empty, or owned by another agent to remove.
    local _, _ = sys.rmdir(path)
  end
  return nil, why
end

--- Stops the worker in `set`, if one is running, and removes its temporary directory. The next snippet starts a new
--- worker.
function Worker.close(set: Worker.Set)
  local writer, handle, temp = set.writer, set.handle, set.temp
  set.writer, set.lines, set.handle, set.output, set.temp = nil, nil, nil, nil, nil
  if writer ~= nil then local _, _ = writer:close() end
  if handle ~= nil then local _, _ = handle:close() end
  if temp ~= nil then drop_temp(temp) end
end

--- Returns the policy derived from `given` for the worker or a program ([`Worker.program`]). Without `runs`
--- (commands), fork and all `x` grants are stripped. With `program`, fork is allowed and only that file gets `x`, so
--- only it can run. With `core` too, the program is this program running as that core: `core` gets `x` and `program`
--- is read-only.
local function held_to(given: Sandbox.Policy, runs: boolean, program?: string,
                       core?: string): (Sandbox.Policy) | (nil, Failure)
  local run = core or program
  local merged, why = Sandbox.union(given)
  if merged == nil then return nil, Failure.new("worker: " .. tostring(why)) end
  local grants: mut {Sandbox.Grant} = {}
  -- On macOS too, the profile lets dyld map any readable library (`r` includes file-map-executable in
  -- [`Seatbelt.compile`]), so stripping `x` still loads libraries while blocking execution.
  local strip = not runs or program ~= nil
  for _, grant in ipairs(merged.grants or {}) do
    if grant is Sandbox.Calls then
      if grant.calls ~= "nest" and (runs or program ~= nil or grant.calls ~= "fork") then
        grants[#grants + 1] = grant
      end
      continue
    end
    if not grant is Sandbox.Path then
      -- Keep all other grant kinds as-is, so a cap still protects paths beneath a writable grant (such as the binary
      -- running the agent).
      grants[#grants + 1] = grant
      continue
    end
    -- Without commands, no grant may execute a file. The worker starts as this program's core regardless of the
    -- policy, then applies its policy again at boot, without the `rx` that its start had on the core (under `isolate`
    -- file, using the root-bound names). With no `x` grant left, the exec filter also holds, so the worker cannot
    -- exec another program or itself. A grant of `x` alone is dropped.
    local letters = if not strip then grant.letters else (grant.letters:gsub("x", "")) end
    if run ~= nil and letters:find("w", 1, true) ~= nil then
      -- Compare real paths, as the kernel does: a symlink from elsewhere into the grant resolves to the file it
      -- names. Under `isolate`, a grant's `from` is the path it reaches, and its path is the name there.
      local over = false
      for _, place in ipairs({ grant.path, grant.from or grant.path }) do
        local reach, _ = Fs.absolute(place)
        if reach ~= nil then
          local real, _ = sys.realpath(reach)
          if Fs.within(run, real or reach) then over = true end
        end
      end
      -- A cap covering the program blocks `w` regardless of the grant.
      for _, cap in ipairs(Sandbox.caps(merged)) do
        if Fs.within(run, cap.at_most) then over = false end
      end
      if over then
        -- A snippet that could write the program could run what it wrote.
        return nil, Failure.new("worker: " .. run .. " lies where a snippet may write (" .. grant.path ..
            "): start cosmic agent with a cosmic outside it, such as one on PATH")
      end
    end
    if letters ~= "" then
      grants[#grants + 1] = { ...grant, letters = letters }
    end
  end
  if core ~= nil and program ~= nil then
    grants[#grants + 1] = { path = core, letters = "rx" }
    grants[#grants + 1] = { path = program, letters = "r" }
  elseif program ~= nil then
    grants[#grants + 1] = { path = program, letters = "rx" }
  end
  return { ...merged, grants = grants }
end

--- Returns the response stream for `set`'s worker, starting a new worker under `opts` if none is running or the
--- settings changed.
local function started(set: Worker.Set, opts: Worker.Options): (Stream.Lines) | (nil, Failure)
  local lines = set.lines
  local commands = opts.commands == true
  local modules = table.concat(opts.modules or Worker.MODULES, ",")
  if lines ~= nil and set.held == opts.policy and set.held_commands == commands and set.held_modules == modules then
    return lines
  end
  -- Close a worker running under another policy so a sandbox narrowed between runs applies to the next run.
  if lines ~= nil then Worker.close(set) end
  local argv: mut {string} = {}
  for _, word in ipairs(set.argv) do
    argv[#argv + 1] = word
  end
  argv[#argv + 1] = "--modules"
  argv[#argv + 1] = if modules == "" then "none" else modules end
  local policy: Sandbox.Policy? = nil
  local temp: Worker.Temp? = nil
  local given = opts.policy
  if given ~= nil then
    local held, why = held_to(given, commands, nil)
    if held == nil then return nil, why end
    policy = held
    local home = running_home(held)
    if home ~= nil then
      local made, made_why = new_temp(home)
      if made == nil then
        return nil, Failure.within(made_why, "worker: its temporary directory")
      end
      temp = made
      local setup = held.setup or {}
      local set_env: mut {string: string} = { TMPDIR = made.path .. "/" .. TEMP_DIR }
      for name, value in pairs(setup.set_env or {}) do
        if name ~= "TMPDIR" then set_env[name] = value end
      end
      policy = { ...held, setup = { ...setup, set_env = set_env } }
    end
  end
  local base = set.base
  local ask = if base ~= nil and policy ~= nil then base.ask_connect else nil end
  set.asking = 0
  local handle, why = Child.start(argv, { cwd = opts.cwd, stdin = "stream", stdout = "stream", stderr = "stream",
    policy = policy, timeout_ns = Child.FOREVER, ends_with_parent = true,
    ask_connect = if ask == nil then nil else function(host: string, port: integer): Child.Approval?
      local answer: Child.Approval? = nil
      Worker.asked(set, function() answer = ask(host, port) end)
      return answer
    end end,
    env = if base ~= nil then base.env else nil end,
    fds = if base ~= nil then base.fds else nil end })
  if handle == nil then
    if temp ~= nil then drop_temp(temp) end
    return nil, Failure.new("worker: starting it: " .. tostring(why))
  end
  local reader, writer, output = handle.stdout_stream, handle.stdin_stream, handle.stderr_stream
  if reader == nil or writer == nil or output == nil then
    local _, _ = handle:close()
    if temp ~= nil then drop_temp(temp) end
    return nil, Failure.new("worker: it has no pipes")
  end
  lines = Stream.lines(reader)
  set.handle, set.writer, set.lines, set.output, set.temp = handle, writer, lines, output, temp
  set.held, set.held_commands, set.held_modules = opts.policy, commands, modules
  set.started = set.started + 1
  return lines
end

--- Calls `ask` while waiting for a person's answer. The snippet running in `set` gets that wait time added to its
--- deadline, up to a total limit across all questions.
function Worker.asked(set: Worker.Set, ask: function())
  set.asking = set.asking + 1
  set.asks = set.asks + 1
  ask()
  set.asking = set.asking - 1
end

--- Returns the JSON reply to `message` as `{"reply":...}` or `{"failed":"..."}` with the call's `call_id`, using the
--- result of `serve`.
local function reply_to(message: {string: Json.Value}, serve: Worker.Serve?, budget: Worker.Budget): string
  local call = message["call"]
  local reply: mut {string: Json.Value}
  if not (call is string) then
    reply = { failed = "a call is named by a string" }
  elseif serve == nil then
    reply = { failed = "the agent serves no call to this worker" }
  else
    local args = message["args"]
    local value, why = serve(call, if args == nil then Json.null else args end, budget)
    reply = if value == nil then { failed = tostring(why) } else { reply = value } end
  end
  local call_id = message["call_id"]
  if call_id ~= nil then reply["call_id"] = call_id end
  local text, encode_why = Json.encode(reply)
  if text == nil then
    local failed: mut {string: Json.Value} = { failed = "the reply is not JSON: " .. tostring(encode_why) }
    if call_id ~= nil then failed["call_id"] = call_id end
    text = assert(Json.encode(failed))
  end
  return text
end

--- Reads from `lines` until the worker responds to request `id`, returning the response or a reason why there is none
--- (which ends the worker). Calls made before the response are served by `serve` and replied to on `writer`. Each
--- call runs in its own task so calls from concurrent snippet tasks run at once, and each reply is written whole, one
--- at a time.
local function answer_of(lines: Stream.Lines, writer: Stream.Writer, id: integer, serve: Worker.Serve?,
                         budget: Worker.Budget): Worker.Answer?, string
  local answer: Worker.Answer? = nil
  local trouble = ""
  Poll.within(function()
    local serving: mut {Poll.Task} = {}
    local writing = false
    local done = false
    local written = Poll.notifier()
    while true do
      local line, read_why = lines:next()
      if line == nil or line == false then
        trouble = "it ended" .. (if line == nil then ": " .. tostring(read_why) else "" end)
        break
      end
      local message, decode_why = Json.decode_object(line, { null_value = Json.null })
      if message == nil then
        trouble = "its answer is not a JSON object: " .. tostring(decode_why)
        break
      end
      -- A line for another request (written by the snippet to the response stream) puts every later response out of
      -- step.
      if message["id"] ~= id then
        trouble = "it replied to a different request"
        break
      end
      if message["call"] == nil then
        answer = message
        break
      end
      local task = Poll.spawn(function()
        local text = reply_to(message, serve, budget)
        while writing and not done do local _, _ = written:wait() end
        -- Once the snippet ends, send no reply; a reply cut short would be read as the next request.
        if done then return end
        writing = true
        -- Write errors are ignored because a dead worker is caught on the next read. Shielded so a reply is not cut
        -- short when the snippet ends and read as the start of the next request.
        Poll.shielded(function() local _, _ = writer:write(text .. "\n") end)
        writing = false
        written:notify_all()
      end)
      serving[#serving + 1] = task
    end
    done = true
    -- Shielded so a cancelled run (timeout or stop) still waits for its served calls to end.
    Poll.shielded(function()
      for _, task in ipairs(serving) do
        task:cancel()
      end
      for _, task in ipairs(serving) do
        local _, _ = task:join()
      end
    end)
  end)
  local got = answer
  if got == nil then return nil, trouble end
  return got, ""
end

--- Returns the `kind` ("start" or "end") output mark for request `id`.
function Worker.mark(kind: string, id: integer): string
  return "\0\0cosmic agent worker: " .. kind .. " " .. tostring(id) .. "\0\0"
end

--- Returns the last `most` bytes of `text` (default [`Worker.OUTPUT_BYTES`]) as UTF-8, starting at a character
--- boundary.
function Worker.tail(text: string, most?: integer): string
  local top = most or Worker.OUTPUT_BYTES
  if #text <= top then return String.as_utf8(text) end
  local from = #text - top + 1
  while from <= #text and ((text:byte(from) or 0) & 0xC0) == 0x80 do from = from + 1 end
  return String.as_utf8(text:sub(from))
end

--- A request's output, as it is read.
local record Output
  --- Its marks ([`Worker.mark`]).
  start: string
  finish: string
  --- Whether its start mark was read.
  mut started: boolean
  --- Whether its end mark was read.
  mut ended: boolean
  --- Bytes retained from the stream. Before the start mark, holds only enough trailing bytes to match a split mark.
  --- After the start mark, holds the trailing output up to the result limit plus a mark's length, so a split end mark
  --- is not missed.
  mut kept: string
  --- Whether any bytes after the start mark were dropped.
  mut cut: boolean
  --- The last bytes written before the start mark, capturing output if the worker fails to start.
  mut before: string
  --- The first [`HEAD_BYTES`] after the start mark, saved once bytes are dropped.
  mut head: string
  --- Number of bytes dropped after the start mark.
  mut dropped: integer
end

--- Extra bytes kept past the result limit: one extra byte detects truncation, and the rest preserves a mark split
--- across chunks.
local HOLD_MORE <const> = 64

--- Maximum leading bytes kept when a snippet's output exceeds the limit. The trailing TAIL_BYTES are kept at the end,
--- with a line between them showing how many bytes were cut.
local HEAD_BYTES <const> = 16 * 1024
local TAIL_BYTES <const> = 48 * 1024

--- Returns the last `most` bytes of `text`, starting at a character boundary.
local function last(text: string, most: integer): string
  if #text <= most then return text end
  local from = #text - most + 1
  while from <= #text and ((text:byte(from) or 0) & 0xC0) == 0x80 do from = from + 1 end
  return text:sub(from)
end

--- Maximum bytes of output before the start mark included in a failure message.
local TOLD <const> = 1024

--- Appends `chunk` to `output`, dropping bytes before the start mark and after the end mark, and keeping only the
--- trailing window.
local function took(output: Output, chunk: string)
  local text = output.kept .. chunk
  if not output.started then
    local _, at = text:find(output.start, 1, true)
    if at == nil then
      output.before = (output.before .. chunk):sub(-TOLD)
      output.kept = text:sub(-(#output.start - 1))
      return
    end
    output.started = true
    text = text:sub(at + 1)
    output.kept = ""
  end
  -- Search for the end mark only where it can start: the final mark's length of the kept bytes plus the new chunk.
  local ends = text:find(output.finish, math.max(1, #output.kept - #output.finish + 2), true)
  if ends ~= nil then
    text = text:sub(1, ends - 1)
    output.ended = true
  end
  -- Trim only past twice the hold limit so a stream of small chunks does not copy the buffer each time.
  local hold = Worker.OUTPUT_BYTES + HOLD_MORE
  if #text > 2 * hold or (output.ended and #text > hold) then
    -- Nothing has been dropped yet, so the buffer still starts at the beginning of the output.
    if not output.cut then output.head = String.cut(text, HEAD_BYTES) end
    output.dropped = output.dropped + #text - hold
    text = text:sub(-hold)
    output.cut = true
  end
  output.kept = text
end

--- Maximum trailing bytes of a snippet's output included in a failure when the snippet is stopped before finishing.
local TOLD_ENDED <const> = 4096

--- Formats what a stopped snippet wrote before its end mark for a failure message, or returns "" if it wrote nothing.
--- Includes the last [`TOLD_ENDED`] bytes, how many bytes came before them, and a cutoff line so the reader can tell
--- it apart from complete output.
local function ended_output(output: Output): string
  if not output.started then return "" end
  local total = output.dropped + #output.kept
  if total == 0 then return "; it wrote nothing" end
  local raw = last(output.kept, TOLD_ENDED)
  local before = total - #raw
  -- Control bytes and C1 controls count in the bytes written, but are omitted from the output so they cannot move a
  -- terminal's cursor.
  local tail = String.as_utf8(raw):gsub("[%z\1-\8\11-\31\127]", ""):gsub("\xC2[\x80-\x9F]", "")
  local cut = if before > 0 then "[... " .. String.counted(before, "byte") .. " before ...]\n" else "" end
  return "; it wrote " .. String.counted(total, "byte") .. " before it was ended" ..
    (if before > 0 then ", the last " .. String.counted(#raw, "byte") .. " here" else "" end) .. ":\n" .. cut .. tail ..
    (if tail:sub(-1) == "\n" then "" else "\n" end) .. "[output cut off here: the snippet was ended]"
end

--- The most time at a snippet's end that is kept for telling what its program wrote, or a tenth of a shorter limit.
local HAND_OVER <const> = Clock.seconds(2)

--- Checks and runs `code` in the worker of `set`, starting one under `opts` if none is running. Returns the worker's
--- result, or nil and a failure. A snippet that runs past `opts.seconds` ends the worker, and the failure reports it and
--- what the snippet printed until then.
function Worker.run(set: Worker.Set, code: string, opts: Worker.Options): (Worker.Answer) | (nil, Failure)
  local lines, why = started(set, opts)
  if lines == nil then return nil, why end
  local writer = assert(set.writer)
  local reader = assert(set.output)
  local id = set.next
  local output: Output = { start = Worker.mark("start", id), finish = Worker.mark("end", id), started = false,
    ended = false, kept = "", cut = false, before = "", head = "", dropped = 0 }
  set.next = id + 1
  local request, encode_why = Json.encode({ id = id, code = code })
  if request == nil then return nil, Failure.new("worker: " .. tostring(encode_why)) end
  local wrote, write_why = writer:write(request .. "\n")
  if not wrote then
    Worker.close(set)
    return nil, Failure.new("worker: it ended: " .. tostring(write_why))
  end
  local seconds = opts.seconds
  local answer: Worker.Answer? = nil
  local trouble = ""
  local timed_out, halted = false, false
  local stopped = opts.stopped
  local deadline = Clock.deadline(if seconds ~= nil and seconds > 0 then Clock.seconds(seconds) else nil end)
  --- Time spent waiting for a person's answer during this run (including from tasks left running by an earlier
  --- snippet). The snippet's deadline extends by this amount.
  local asked_ns = 0
  local budget: Worker.Budget = {
    over = function(): boolean
      return (deadline ~= nil and Clock.monotonic_ns() >= deadline + asked_ns) or (stopped ~= nil and stopped())
    end,
    left = function(): integer?
      return Clock.left(if deadline ~= nil then deadline + asked_ns else nil end)
    end,
    program_left = function(): integer?
      return Clock.left(if deadline ~= nil then deadline + asked_ns - math.min(HAND_OVER, Clock.seconds(seconds or 0) // 10)
        else nil end)
    end,
  }
  -- Whether a call made by the snippet finished past the deadline; if so, the snippet timed out even if it responds
  -- immediately after.
  local overran = false
  local given_serve = opts.serve
  local serve: Worker.Serve? = nil
  if given_serve ~= nil then
    serve = function(name: string, args: Json.Value, left: Worker.Budget): (Json.Value) | (nil, Failure)
      local before = set.asks
      local value, serve_why = given_serve(name, args, left)
      -- If a question was asked during this call, the loop below counts that wait time and checks the deadline.
      if set.asks == before and deadline ~= nil and Clock.monotonic_ns() >= deadline + asked_ns then
        overran = true
      end
      if value == nil then return nil, serve_why end
      return value
    end
  end
  Poll.within(function()
    local reading = Poll.spawn(function()
      answer, trouble = answer_of(lines, writer, id, serve, budget)
    end)
    local printed = Poll.spawn(function()
      while not output.ended do
        local chunk, _ = reader:read()
        if chunk == nil or chunk == false then return end
        took(output, chunk)
      end
    end)
    while true do
      local slice = STOP_CHECK
      if deadline ~= nil then
        slice = math.max(math.min(slice, deadline + asked_ns - Clock.monotonic_ns()), LAST_LOOK)
      end
      local asking, before = set.asking > 0, Clock.monotonic_ns()
      local done, _ = reading:join(slice)
      -- Do not count the time a person takes to answer against the snippet.
      if asking and asked_ns < MOST_ASKED then
        asked_ns = asked_ns + Clock.monotonic_ns() - before
      end
      if done then
        timed_out = overran
        break
      end
      -- `stopped` may block the thread, so check whether an answer arrived in the meantime before treating the run as
      -- timed out.
      local late = deadline ~= nil and Clock.monotonic_ns() >= deadline + asked_ns
      if stopped ~= nil and stopped() then
        halted = true
      elseif overran or (late and answer == nil) then
        timed_out = true
      end
      if halted or timed_out then
        reading:cancel()
        local _, _ = reading:join()
        break
      end
    end
    -- The worker writes the end mark before responding, so the mark arrives right after the response line. A result
    -- for an unreadable request has no output.
    local given = answer
    if given ~= nil and given["ok"] ~= nil and not timed_out and not halted then
      local waited = Clock.monotonic_ns() + OUTPUT_WAIT
      while not output.ended and Clock.monotonic_ns() < waited and not (stopped ~= nil and stopped()) do
        local done, _ = printed:join(STOP_CHECK)
        if done then break end
      end
    end
    printed:cancel()
    local _, _ = printed:join()
  end)
  local got = answer
  if timed_out or halted or got == nil then
    Worker.close(set)
    if halted then
      return nil, Failure.new("stopped by the user; the worker was ended" .. ended_output(output))
    end
    if timed_out then
      return nil, Failure.new("the snippet ran past " .. String.counted(seconds or 0, "second") .. "; the worker was ended, " ..
          "and the next run starts a new one. " .. Worker.LONGER .. ended_output(output))
    end
    local said = if output.before ~= "" and not output.started then "; it wrote: " ..
        (String.as_utf8(output.before):gsub("[%z\1-\8\11-\31\127]", "")) else "" end
    return nil, Failure.new("worker: " .. trouble .. said .. "; the next run starts a new one")
  end
  if got["ok"] ~= nil then
    if not output.ended then
      Worker.close(set)
      return nil, Failure.new("worker: its output has no end; the worker was ended, and the next run starts a new one")
    end
    local with: mut {string: Json.Value} = {}
    for k, v in pairs(got) do
      with[k] = v
    end
    local total = output.dropped + #output.kept
    if total <= Worker.OUTPUT_BYTES then
      with["output"] = String.as_utf8(output.kept)
    else
      -- Combine the start and end with a line showing how many written bytes were cut. `head_bytes` and `tail_bytes`
      -- give each part's UTF-8 byte length so callers showing less can trim from both.
      local raw_head = String.cut(if output.cut then output.head else output.kept end, HEAD_BYTES)
      local raw_tail = last(output.kept, TAIL_BYTES)
      local head, tail = String.as_utf8(raw_head), String.as_utf8(raw_tail)
      with["output"] = head .. (if head:sub(-1) == "\n" then "" else "\n" end) .. "[... " ..
        String.counted(total - #raw_head - #raw_tail, "byte") .. " cut ...]\n" .. tail
      with["cut"] = true
      with["head_bytes"] = #head
      with["tail_bytes"] = #tail
    end
    with["bytes"] = total
    return with
  end
  return got
end

Worker.OUTPUT_BYTES = 64 * 1024
Worker.LONGER = "For longer work, call run with a larger `timeout` (seconds; 0 is no limit)"
Worker.ANSWER_BYTES = 512 * 1024 * 1024

--- Starts cosmic in a child with `set`'s `argv` (without the trailing `agent worker`), and passes it `words` (a cosmic
--- verb and its arguments). It works in `cwd` for at most `timeout_ns`, and its combined stdout and stderr are returned.
--- If `input` is given, it is passed as stdin, stderr is kept separate, and stdout is capped at
--- [`Worker.ANSWER_BYTES`]. Under `policy`, the child has the same sandbox as the worker, except that it may spawn
--- processes of cosmic itself and no others. This lets `cosmic test` start its own subprocesses. The child executes
--- cosmic's core ([`Child.core`]), so cosmic's own file may be where a snippet can write.
function Worker.program(set: Worker.Set, words: {string}, cwd: string, policy?: Sandbox.Policy,
                        timeout_ns?: integer, input?: string): (Child.Result) | (nil, Failure)
  local given = set.argv
  local kept = #given
  if kept >= 3 and given[kept] == "worker" and given[kept - 1] == "agent" then kept = kept - 2 end
  if given[1] == nil then return nil, Failure.new("worker: no program to start") end
  -- Resolve to an absolute path so the sandbox grant does not depend on the snippet's working directory.
  local named, unresolved = Fs.absolute(given[1])
  if named == nil then return nil, unresolved end
  -- Use the real path, which is what the sandbox grants and the kernel executes when the path is a symlink.
  local real, _ = sys.realpath(named)
  local program = real or named
  local held: Sandbox.Policy? = nil
  if policy ~= nil then
    -- This program runs as its core, so grant `x` to the core instead of the program file, which may sit in a
    -- snippet-writable directory (such as a tree that carries its own tool). A host program runs as its own file.
    local core: string? = nil
    local own, _ = Proc.executable()
    if own ~= nil then
      local own_real, _ = sys.realpath(own)
      if own_real == program then core = Child.core() end
    end
    local made, why = held_to(policy, false, program, core)
    if made == nil then return nil, why end
    held = made
  end
  local argv: mut {string} = {}
  argv[1] = program
  for at, word in ipairs(given) do
    if at > 1 and at <= kept then argv[#argv + 1] = word end
  end
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local base = set.base
  return Child.run(argv, { cwd = cwd, stdin = if input == nil then "null" else nil end, input = input, stdout = "capture",
    stderr = if input == nil then "stdout" else "capture" end, capture_limit = if input ~= nil then Worker.ANSWER_BYTES else nil end,
    policy = held, timeout_ns = timeout_ns or Child.FOREVER, env = if base ~= nil then base.env else nil end,
    fds = if base ~= nil then base.fds else nil end })
end

return Worker
