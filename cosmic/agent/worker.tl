--- @public
--- The worker of `cosmic agent`'s `run` tool: one process a session, `cosmic agent worker`, that checks and runs the
--- snippets of Teal the model sends, one after another, under the sandbox the other tools are held to. It is started
--- when the model first calls `run`, and lives until the session ends. A snippet that runs past its timeout, or a turn
--- the user stops, ends the worker, and the next `run` starts another. Its checker lives as long as it does, so a snippet that requires what an
--- earlier one did is checked in a few milliseconds.
---
---     local w = Worker.new()
---     local answer = assert(Worker.run(w, "print(1)", { cwd = "/work", seconds = 30 }))
---     print(answer["output"]) -- 1
---     Worker.close(w)
---
--- The worker reads requests, `{"id":1,"code":"..."}`, one JSON object a line, and responds to each with a response line holding
--- the request's `id` and one of: `refused`, the checker's lines, for a snippet that did not run; `ok` true and `value`
--- (the JSON of what it returned, where it returned one, at most 64KB); `ok` false and `error`, for one that raised; or
--- `error` alone, for a request it could not read. One of a snippet that ran may hold `changes`, the files it changed
--- through Host.edit and Host.write, for a person to see. What a snippet writes to standard output and standard error goes to
--- the worker's standard error, a pipe this module reads while the snippet runs, between the request's marks
--- ([`Worker.mark`]): a response line of `ok` gains `output`, all of it as UTF-8 where it is 64KB or less, else its first
--- 16KB and its last 48KB with a line between them of how many bytes were cut, `cut` true then, and `head_bytes` and
--- `tail_bytes`, the length of each part; and `bytes`, how much was written. Only its start and its end are held, so a
--- snippet that prints without end fills no file. Before its response line, a snippet may call the
--- agent ([`cosmic.agent.host`]): a line `{"id":1,"call":"history","call_id":1,"args":{...}}`, which
--- [`Worker.Options.serve`] serves in the agent and the reply goes back on the worker's input, with the call's
--- `call_id`: `{"call_id":1,"reply":...}` or `{"call_id":1,"failed":"..."}`. A snippet sets no global, which the checker
--- refuses; what it keeps for the next it writes to a file. Its standard input is /dev/null. A request to a worker under
--- a policy also names what that policy holds read-only, `"held":["/work/.git"]`, so that a write refused there is told
--- as held ([`cosmic.agent.policy`]'s `held_why`).
---
--- Under a policy the worker is held as Host.bash's programs are, with these changes. Where it runs no commands
--- ([`Worker.Options.commands`] false), no grant keeps `x`, and it has no fork promise, so no program runs (on macOS
--- `r` still lets dyld map a library, as the profile has it). Beside that: it runs as this program, whose core its
--- start runs with no grant of its file, and no nest promise a policy may hold is given it, beside which this program cannot be
--- started again, so Landlock holds its files too. Its environment is the policy's alone, so no key of the user's reaches it. With no
--- policy (`--sandbox off`) it has the agent's whole environment, the API key included, and so does what it runs.
---
--- With commands, under a policy whose HOME it may write and run in (cosmic.agent.policy's kept home), its TMPDIR is a
--- directory of its own there, `agent-tmp.XXXXXX/tmp`, open to its user alone (0700): a test or a build
--- that writes a program to its temporary directory can run it, which the sandbox's /tmp refuses. It is removed with
--- the worker; one that an agent killed meanwhile left is removed when the next worker starts.
---
--- In a web page the worker is an instance of the program that the page starts, not a process. The page holds it, so a
--- policy is refused, and its environment and directory are the page's to give: `cwd`, `env` and `fds` are not read there.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local String = require("cosmic.string")
local Sandbox = require("cosmic.sandbox")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")

local record Worker
  --- The most bytes of a snippet's output a result holds: 64KB.
  OUTPUT_BYTES: integer

  --- What the worker writes on its output before (`kind` "start") and after ("end") the output of the request `id`.
  --- What comes before the start is not that request's: a program an earlier snippet started may still write. The
  --- id keeps one request's marks from ending another's; a snippet that prints its own end mark ends its own output.
  mark: function(kind: string, id: integer): string

  --- The last `most` bytes of `text`, [`Worker.OUTPUT_BYTES`] by default, from a character's start, as UTF-8.
  tail: function(text: string, most?: integer): string

  --- What one snippet runs with.
  record Options
    --- Where the worker starts: the session's working directory.
    cwd: string
    --- What it is held to (cosmic.agent.policy); nil for nothing.
    policy?: Sandbox.Policy
    --- How long the snippet may run, in seconds; nil or 0 for no limit. The time in which `ask_connect` is
    --- asked is not counted, five minutes at most.
    seconds?: integer
    --- Whether the user stopped the turn, which ends the worker as a timeout does.
    stopped?: function(): boolean
    --- The agent's reply to a call the snippet makes ([`cosmic.agent.host`]), or why it has none; nil to serve no
    --- call. It runs in the agent, outside the sandbox: it checks what it is given as a tool checks its input.
    serve?: Worker.Serve
    --- Whether a snippet may run programs (Host.bash, cosmic.child): false holds the worker to no new process and
    --- no file run, by its policy, so that what it does is only what the agent serves it and its grants allow. That
    --- holds under a policy, on Linux and on macOS: with no policy a snippet may still run a program. On macOS a start
--- that cannot boot its core held ([`Child.start`]'s `booted`, a core under a grant of `w` or `c`) grants the core
--- `rx`, so the worker could still run its core there. A run whose
    --- commands differ from the running worker's starts a new one; nil is false.
    commands?: boolean
    --- What a snippet may load code from, beside Host and its MCP modules: "cosmic" for the standard library, and a
    --- directory for the modules of the tree there, `require("util")` reading its `util.tl` ("." is the working
    --- directory). {} loads none, nor any code at all: a snippet has no `load`, `loadfile` or `dofile` either way.
    --- nil is [`Worker.MODULES`]. A run whose modules differ from the running worker's starts a new one.
    modules?: {string}
  end

  --- What a snippet loads code from where [`Worker.Options`] names none: the standard library and the working
  --- directory's tree.
  MODULES: {string}

  --- How long a call a snippet makes may take: a long call tests it, and stops.
  record Budget
    --- Whether the snippet's time ran out, or the user stopped the turn.
    over: function(): boolean
    --- The time left to the snippet, in nanoseconds, 0 once it ran out; nil where it has no limit.
    left: function(): integer?
  end

  --- What serves a snippet's call `name` with `args`.
  type Serve = function(name: string, args: Json.Value, budget: Budget): (Json.Value) | (nil, Failure)

  --- A worker's temporary directory in the commands' home.
  record Temp
    --- Where it is: in the home, by its real name.
    path: string
    --- The directory, open and locked while the worker runs, so no other agent's sweep takes it for one left behind.
    fd: integer
  end

  --- The worker of a session: none until the first snippet.
  record Set
    --- The command that starts it; `cosmic agent worker` by this program's own file by default.
    argv: {string}
    --- What it starts with beside its pipes, where given: `env` and `fds`, a test's, and `ask_connect`, asked
    --- under a policy about a target that no grant names, in a run ([`Poll.run`]) that ends after the worker.
    base?: Child.Options
    --- The worker running, nil where none runs.
    mut handle?: Child.Handle
    --- The same in a web page.
    mut run?: Pages.Run
    --- Its response lines.
    mut lines?: Stream.Lines
    --- Its requests.
    mut writer?: Stream.Writer
    --- The output of its snippets.
    mut output?: Stream.Reader
    --- The policy the running worker was started under: a run under another starts a new one.
    mut held?: Sandbox.Policy
    --- What the running worker's policy holds read-only, each request naming it.
    mut read_only: {string}
    --- Whether the running worker was started with commands: a run that differs starts a new one.
    mut held_commands?: boolean
    --- What the running worker loads code from, joined by commas ([`Worker.Options`] `modules`).
    mut held_modules?: string
    --- The id the next request is sent with.
    mut next: integer
    --- The temporary directory of the running worker, nil where it has the sandbox's own.
    mut temp?: Worker.Temp
    --- How many of its connections wait for an answer of `base`'s `ask_connect`.
    mut asking: integer
    --- How many such waits there were ([`Worker.asked`]).
    mut asks: integer
    --- How many workers it started.
    mut started: integer
  end

  --- What the worker gave for a snippet: its response line, with the output the agent read (see above).
  type Answer = {string: Json.Value}
end

--- How often a wait for a response line looks whether the user stopped the turn.
local STOP_CHECK <const> = Clock.ms(100)

--- The least time such a wait gives an answer that may be there already, the snippet's time out or not.
local LAST_LOOK <const> = Clock.ms(10)

--- The most a snippet's time is put off, in all, while its connections wait for a person's answer.
local MOST_ASKED <const> = Clock.minutes(5)

--- How long the output of a snippet that ended may take to end.
local OUTPUT_WAIT <const> = Clock.seconds(5)

Worker.MODULES = { "cosmic", "." }

--- A set with no worker yet, started by `argv` where given, with the `env`, `fds` and `ask_connect` of
--- `base`.
function Worker.new(argv?: {string}, base?: Child.Options): Worker.Set
  local command = argv
  if command == nil then
    local self, _ = Proc.executable()
    command = { self or "cosmic", "agent", "worker" }
  end
  return { argv = command, base = base, read_only = {}, next = 1, asking = 0, asks = 0, started = 0 }
end

--- What the name of a worker's temporary directory begins with, before six random characters.
local TEMP <const> = "agent-tmp."

--- What in it is TMPDIR: not itself, so a command that removes its TMPDIR and makes it anew leaves the lock in place.
local TEMP_DIR <const> = "tmp"

--- How long a new temporary directory waits for another agent's sweep that looks at it, in ms.
local TEMP_WAIT_MS <const> = 2000

--- How long opening a directory a command left closed may take.
local OPEN_UP <const> = Clock.seconds(5)

--- How long a sweep goes on to the next directory, however many a command made.
local SWEEP <const> = Clock.seconds(5)

--- Opens the temporary directory `path`, or all in it with `whole`, to its user, where a command closed it: by a chmod
--- held to `home` alone, and to no more than the system's programs beside it. A command of any session can put a link
--- at the name meanwhile, which chmod may follow: it then reaches only what every session's commands may change.
local function open_up(path: string, home: string, whole: boolean)
  local argv: mut {string} = { "/bin/chmod", "u+rwx", path }
  if whole then table.insert(argv, 2, "-R") end
  local policy: Sandbox.Policy = { isolate = if Sandbox.on_macos() then nil else { "file" } end,
    grants = { { profile = "system" }, { path = home, letters = "rwc" }, { calls = "fattr" } } }
  local _, _ = Child.run(argv, { cwd = home, policy = policy, stdin = "null", stdout = "null", stderr = "null",
    timeout_ns = OPEN_UP })
end

--- Removes the temporary directory `path` in `home`, opening first what a command left closed to writing or listing.
--- What cannot be removed is left for the next worker's sweep to try.
local function remove_temp(path: string, home: string)
  local removed, _ = Fs.remove_tree(path)
  if removed then return end
  open_up(path, home, true)
  local _, _ = Fs.remove_tree(path)
end

--- Removes `temp`, and lets go of it.
local function drop_temp(temp: Worker.Temp)
  remove_temp(temp.path, Fs.dirname(temp.path))
  local _, _ = sys.close(temp.fd)
end

--- The home `held` lets a command write and run programs in: its HOME, where a grant gives it all four letters. Nil
--- where it has none, as in mode read, without commands, or where HOME is the sandbox's own /tmp.
local function running_home(held: Sandbox.Policy): string?
  local home = ((held.setup or {}).set_env or {})["HOME"]
  if home == nil then return nil end
  for _, grant in ipairs(Sandbox.paths(held)) do
    if grant.path == home and grant.from == nil and grant.letters == "rwxc" then return home end
  end
  return nil
end

--- Opens the temporary directory `path` to lock it. A command may have put anything at the name: a link is not
--- followed, and a FIFO not waited for.
local function open_temp(path: string): (integer) | (nil, Failure)
  local fd, why, errno = sys.open(path, sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_NONBLOCK)
  if fd == nil then return nil, Failure.of_errno(errno, why, path) end
  return fd
end

--- Removes the temporary directories in `home` that no live agent holds, until [`SWEEP`] has passed: the rest wait
--- for a next worker's.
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
        -- One closed to its user cannot be locked. Opening it takes nothing from a live agent that holds it.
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

--- A new temporary directory in `home`, made and removed through no link, since a command can write `home`. Where the
--- file system fails to lock it, it is held unlocked: a sweep's lock most likely fails there too, and then removes none.
--- TODO: keep a sweep off a live worker's directory where two hosts share the home and each keeps its locks to itself
--- (Linux's NFS client does, for a directory's), once an agent's home is meant to be shared so.
local function new_temp(home: string): (Worker.Temp) | (nil, Failure)
  sweep_temps(home)
  -- Another agent's sweep may lock one before it is held here, and remove it: then another is made.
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
        -- In the directory held, whatever a command puts at its name, and new: one there already is a command's.
        local made, inner_why, inner_errno = sys.mkdirat(fd, TEMP_DIR, 0x1c0)
        if made then return { path = path, fd = fd } end
        why = Failure.of_errno(inner_errno, inner_why, path .. "/" .. TEMP_DIR)
      elseif not locked then
        why = Failure.of_errno(lock_errno, lock_why, path)
      end
      local _, _ = sys.close(fd)
    end
    -- Empty still, or another's to remove.
    local _, _ = sys.rmdir(path)
  end
  return nil, why
end

--- Ends the worker of `set`, if one runs, and removes its temporary directory; the next snippet starts another.
function Worker.close(set: Worker.Set)
  local writer, handle, run, temp = set.writer, set.handle, set.run, set.temp
  set.writer, set.lines, set.handle, set.run, set.output, set.temp = nil, nil, nil, nil, nil, nil
  if writer ~= nil then local _, _ = writer:close() end
  if handle ~= nil then local _, _ = handle:close() end
  if run ~= nil then run:close() end
  if temp ~= nil then drop_temp(temp) end
end

--- The policy `given` holds the worker to, and what it runs ([`Worker.program`]): without `runs` (commands), no fork
--- and no grant of `x`; with `program`, fork, and `x` of that file alone, so that only it runs, again and again. With
--- `core` too, the program is this program, which runs as that core: the core is the file granted `x`, and the
--- program's file is read alone.
local function held_to(given: Sandbox.Policy, runs: boolean, program?: string,
                       core?: string): (Sandbox.Policy) | (nil, Failure)
  local run = core or program
  local merged, why = Sandbox.union(given)
  if merged == nil then return nil, Failure.new("worker: " .. tostring(why)) end
  local grants: mut {Sandbox.Grant} = {}
  -- On macOS too: the profile lets dyld map a library its grant reads (`r` is file-map-executable as well,
  -- [`Seatbelt.compile`]), so a grant that loses its `x` still loads libraries, and runs no file.
  local strip = not runs or program ~= nil
  for _, grant in ipairs(merged.grants or {}) do
    if grant is Sandbox.Calls then
      if grant.calls ~= "nest" and (runs or program ~= nil or grant.calls ~= "fork") then
        grants[#grants + 1] = grant
      end
      continue
    end
    if not grant is Sandbox.Path then
      -- Every other kind stays as it is, so a cap still holds what is beneath a writable grant (.git).
      grants[#grants + 1] = grant
      continue
    end
    -- With no commands, no grant runs a file. The worker is this program, which its start runs as its core
    -- whatever the policy grants. The core holds its policy again at boot without that `rx` (under `isolate` file
    -- by the names the root binds): with no grant left with `x` the exec filter holds too, so the worker cannot
    -- become another program, nor run itself again. A grant of `x` alone is then no grant.
    local letters = if not strip then grant.letters else (grant.letters:gsub("x", "")) end
    if run ~= nil and letters:find("w", 1, true) ~= nil then
      -- Each by its real path, as the kernel holds them: a link from elsewhere into the grant is the file it names.
      -- Under `isolate` a grant's `from` is where it reaches; its path is a name there.
      local over = false
      for _, place in ipairs({ grant.path, grant.from or grant.path }) do
        local reach, _ = Fs.absolute(place)
        if reach ~= nil then
          local real, _ = sys.realpath(reach)
          if Fs.within(run, real or reach) then over = true end
        end
      end
      -- A cap over the program holds it to no `w`, whatever the grant gives.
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

--- Each path `policy` holds read-only beneath what it grants (its caps), absolute against `cwd`, the directory the
--- worker starts in.
local function read_only_of(policy: Sandbox.Policy, cwd?: string): {string}
  local base, _ = sys.realpath(cwd or ".")
  local paths: mut {string} = {}
  for _, cap in ipairs(Sandbox.caps(policy)) do
    if cap.at_most:sub(1, 1) == "/" then
      paths[#paths + 1] = cap.at_most
    elseif base ~= nil then
      paths[#paths + 1] = (if base == "/" then "" else base end) .. "/" .. cap.at_most
    end
  end
  return paths
end

--- The worker of `set`, started under `opts` where none runs.
local function started(set: Worker.Set, opts: Worker.Options): (Stream.Lines) | (nil, Failure)
  local lines = set.lines
  local commands = opts.commands == true
  local modules = table.concat(opts.modules or Worker.MODULES, ",")
  if lines ~= nil and set.held == opts.policy and set.held_commands == commands and set.held_modules == modules then
    return lines
  end
  -- A worker held to another policy is ended: a sandbox narrowed between runs holds the next one.
  if lines ~= nil then Worker.close(set) end
  local argv: mut {string} = {}
  for _, word in ipairs(set.argv) do
    argv[#argv + 1] = word
  end
  argv[#argv + 1] = "--modules"
  argv[#argv + 1] = if modules == "" then "none" else modules end
  if Wasm.here then
    -- The page alone can hold an instance, and its worker has nothing of this one's.
    if opts.policy ~= nil then
      return nil, Failure.new("worker: a program in a page has no sandbox to hold it with; --sandbox off runs it without")
    end
    local asked, asked_why = Json.encode({ argv = Json.array(argv) })
    if asked == nil then return nil, asked_why end
    local run, why = Pages.run(asked)
    if run == nil then return nil, Failure.within(why, "worker: starting it") end
    local page_lines = Stream.lines(run.output)
    set.run, set.writer, set.lines, set.output = run, run.input, page_lines, run.errors
    set.held, set.held_commands, set.held_modules, set.read_only = nil, commands, modules, {}
    set.started = set.started + 1
    return page_lines
  end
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
  set.read_only = if policy ~= nil then read_only_of(policy, opts.cwd) else {} end
  set.started = set.started + 1
  return lines
end

--- Calls `ask`, which waits for a person's answer: the snippet that runs in `set` meanwhile gets that time on top of
--- its own, up to a limit for all of its questions.
function Worker.asked(set: Worker.Set, ask: function())
  set.asking = set.asking + 1
  set.asks = set.asks + 1
  ask()
  set.asking = set.asking - 1
end

--- The reply to the call `message`: what `serve` returns, sent as `{"reply":...}` or `{"failed":"..."}`, with
--- the call's `call_id`.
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
    local failed: mut {string: Json.Value} = { failed = "the reply is no JSON: " .. tostring(encode_why) }
    if call_id ~= nil then failed["call_id"] = call_id end
    text = assert(Json.encode(failed))
  end
  return text
end

--- The worker's response line to the request `id`, read from `lines`, each call it makes before its response line served by `serve` and
--- replied to on `writer`: or why there is none, which ends the worker. Each call is served in a task of its own, so
--- calls a snippet makes from tasks of its own are served at once; each reply goes out whole, one at a time.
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
        trouble = "its answer is no JSON object: " .. tostring(decode_why)
        break
      end
      -- A line for another request (one the snippet wrote where the response lines go) puts every later one out of step.
      if message["id"] ~= id then
        trouble = "it answered another request than this one"
        break
      end
      if message["call"] == nil then
        answer = message
        break
      end
      local task = Poll.spawn(function()
        local text = reply_to(message, serve, budget)
        while writing and not done do local _, _ = written:wait() end
        -- Once the snippet ended, no reply goes out: one cut short would be read as the next request.
        if done then return end
        writing = true
        -- A worker that ended is read as ended next. Shielded: a reply cut short when the snippet ends would be read
        -- as the start of the next request.
        Poll.shielded(function() local _, _ = writer:write(text .. "\n") end)
        writing = false
        written:notify_all()
      end)
      serving[#serving + 1] = task
    end
    done = true
    -- Shielded: a cancelled run (a timeout, a stop) still waits for the calls it served to end.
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

--- The mark of `kind` ("start" or "end") of the output of the request `id`.
function Worker.mark(kind: string, id: integer): string
  return "\0\0cosmic agent worker: " .. kind .. " " .. tostring(id) .. "\0\0"
end

--- The last `most` bytes of `text`, [`Worker.OUTPUT_BYTES`] by default, from a character's start, as UTF-8.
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
  --- What came after its start mark: before the end mark, its last bytes alone, past what a result holds by a mark's
  --- length, which may be the start of a mark cut in two; before the start mark, those bytes alone.
  mut kept: string
  --- Whether bytes after the start mark were let go.
  mut cut: boolean
  --- What came before the start mark, its last bytes: what the worker wrote as it failed to start.
  mut before: string
  --- The first [`HEAD_BYTES`] after the start mark, held once bytes are let go.
  mut head: string
  --- How many bytes after the start mark were let go.
  mut dropped: integer
end

--- How many bytes an output holds past what a result does: one more tells it was cut, and a mark cut in two is held.
local HOLD_MORE <const> = 64

--- The most bytes of the start of a snippet's output a result holds, where the whole is more than it holds: the
--- rest, TAIL_BYTES, is the end, and between them a line says how much was cut.
local HEAD_BYTES <const> = 16 * 1024
local TAIL_BYTES <const> = 48 * 1024

--- The last `most` bytes of `text`, from a character's start.
local function last(text: string, most: integer): string
  if #text <= most then return text end
  local from = #text - most + 1
  while from <= #text and ((text:byte(from) or 0) & 0xC0) == 0x80 do from = from + 1 end
  return text:sub(from)
end

--- How many bytes of what came before the start mark a failure tells.
local TOLD <const> = 1024

--- `output` with `chunk` read: what comes before its start mark dropped, after its end mark too, and only the end held.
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
  -- The end mark is looked for only where it can begin: in what was held but a mark's length, and in the chunk.
  local ends = text:find(output.finish, math.max(1, #output.kept - #output.finish + 2), true)
  if ends ~= nil then
    text = text:sub(1, ends - 1)
    output.ended = true
  end
  -- Cut back only past twice what is held, so that a run of small chunks does not copy the whole each time.
  local hold = Worker.OUTPUT_BYTES + HOLD_MORE
  if #text > 2 * hold or (output.ended and #text > hold) then
    -- What was held until now is the start of the output: nothing was let go before.
    if not output.cut then output.head = String.cut(text, HEAD_BYTES) end
    output.dropped = output.dropped + #text - hold
    text = text:sub(-hold)
    output.cut = true
  end
  output.kept = text
end

--- How many bytes of the end of a snippet's output a failure tells, where the snippet was ended before it ended.
local TOLD_ENDED <const> = 4096

--- What a snippet ended before its end mark wrote, for a failure: its last [`TOLD_ENDED`] bytes and how many came
--- before them, and a line that marks where it was cut off, so that the reader tells it from output that ended; "" where
--- it wrote nothing.
local function ended_output(output: Output): string
  if not output.started then return "" end
  local total = output.dropped + #output.kept
  if total == 0 then return "; it wrote nothing" end
  local raw = last(output.kept, TOLD_ENDED)
  local before = total - #raw
  -- Counted in the bytes written; shown without control bytes, which would move a terminal's cursor, nor C1 controls.
  local tail = String.as_utf8(raw):gsub("[%z\1-\8\11-\31\127]", ""):gsub("\xC2[\x80-\x9F]", "")
  local cut = if before > 0 then "[... " .. String.counted(before, "byte") .. " before ...]\n" else "" end
  return "; it wrote " .. String.counted(total, "byte") .. " before it was ended" ..
    (if before > 0 then ", the last " .. String.counted(#raw, "byte") .. " here" else "" end) .. ":\n" .. cut .. tail ..
    (if tail:sub(-1) == "\n" then "" else "\n" end) .. "[output cut off here: the snippet was ended]"
end

--- Checks and runs `code` in the worker of `set`, starting one under `opts` where none runs: the worker's result, or
--- why there is none. A snippet that runs past `opts.seconds` ends the worker, and the failure says so.
function Worker.run(set: Worker.Set, code: string, opts: Worker.Options): (Worker.Answer) | (nil, Failure)
  local lines, why = started(set, opts)
  if lines == nil then return nil, why end
  local writer = assert(set.writer)
  local reader = assert(set.output)
  local id = set.next
  local output: Output = { start = Worker.mark("start", id), finish = Worker.mark("end", id), started = false,
    ended = false, kept = "", cut = false, before = "", head = "", dropped = 0 }
  set.next = id + 1
  local request, encode_why = Json.encode({ id = id, code = code, held = Json.array(set.read_only) })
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
  --- How long connections of the worker waited for an answer meanwhile, those of what an earlier snippet left running
  --- too: the snippet's deadline is that much later.
  local asked_ns = 0
  local budget: Worker.Budget = {
    over = function(): boolean
      return (deadline ~= nil and Clock.monotonic_ns() >= deadline + asked_ns) or (stopped ~= nil and stopped())
    end,
    left = function(): integer?
      return Clock.left(if deadline ~= nil then deadline + asked_ns else nil end)
    end,
  }
  -- Whether a call the snippet made ended past its time: the snippet was not at its end in time, however soon after it
  -- answered.
  local overran = false
  local given_serve = opts.serve
  local serve: Worker.Serve? = nil
  if given_serve ~= nil then
    serve = function(name: string, args: Json.Value, left: Worker.Budget): (Json.Value) | (nil, Failure)
      local before = set.asks
      local value, serve_why = given_serve(name, args, left)
      -- After a question the loop below, which counts its time, says whether it is late.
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
      -- The time a person takes to answer is not the snippet's.
      if asking and asked_ns < MOST_ASKED then
        asked_ns = asked_ns + Clock.monotonic_ns() - before
      end
      if done then
        timed_out = overran
        break
      end
      -- `stopped` may hold the thread, so an answer that came meanwhile is looked for before the time is said to be out.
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
    -- The worker marks the end of the output before it responds, so it is near once the response line is in; a result for a
    -- request the worker could not read has no output.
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
          "and the next run starts a new one" .. ended_output(output))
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
      -- Its start and its end, and between them how much was cut, counted in the bytes written; `head_bytes` and
      -- `tail_bytes` tell where each part is, as UTF-8, so that what shows less of it cuts from each.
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

--- Runs this program, as `set` starts its worker (its `argv` but the closing `agent worker`), with `words` (a verb of
--- cosmic and its arguments) in `cwd`, for at most `timeout_ns`: its standard output and standard error together. Under
--- `policy` it is held as the worker is, but that it may start a process, and run this program alone: so
--- `cosmic test` runs, and the processes it starts of itself, but no other program, with commands or without. What
--- runs is this program's core ([`Child.core`]), so the program's file may lie where a snippet may write.
function Worker.program(set: Worker.Set, words: {string}, cwd: string, policy?: Sandbox.Policy,
                        timeout_ns?: integer): (Child.Result) | (nil, Failure)
  local given = set.argv
  local kept = #given
  if kept >= 3 and given[kept] == "worker" and given[kept - 1] == "agent" then kept = kept - 2 end
  if given[1] == nil then return nil, Failure.new("worker: it is started by no program") end
  -- Granted by its path, the program is named whole: a bare name would resolve where the snippet runs.
  local named, unresolved = Fs.absolute(given[1])
  if named == nil then return nil, unresolved end
  -- By its real path, which the sandbox grants and the kernel runs: a link is the file it names.
  local real, _ = sys.realpath(named)
  local program = real or named
  local held: Sandbox.Policy? = nil
  if policy ~= nil then
    -- This program starts as its core, so the core is what is granted `x`: the program's own file runs not, and
    -- may lie where a snippet writes (a tree that carries its tool). A host program runs as its file.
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
  return Child.run(argv, { cwd = cwd, stdin = "null", stdout = "capture", stderr = "stdout", policy = held,
    timeout_ns = timeout_ns or Child.FOREVER, env = if base ~= nil then base.env else nil end,
    fds = if base ~= nil then base.fds else nil end })
end

return Worker
