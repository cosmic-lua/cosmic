--- Runs other programs and waits for them. [`Child.run`] runs a program to completion and returns a [`Child.Result`]
--- with its exit `code` (or the `signal` that ended it), `ok`, and captured output. [`Child.start`] starts a program
--- and returns a handle to wait on or close. Both return nil and a [`Failure`] when the program cannot start. When
--- the system refuses the start, the failure has kind "system", the spawn's errno (`why.errno == sys.ENOENT`), and a
--- message naming the step and reason. Both take an argv (run without a shell) and options for the environment,
--- working directory, descriptors, and timeout. A bare name in `argv[1]` is not searched on PATH ([`Proc.find`] finds
--- it), except under a `policy`.
---
--- By default, a child runs in a new process group owned by its Handle: once a wait, timeout, or close returns, no
--- process remains in that group. Any process still running when the child exits receives SIGTERM, then SIGKILL. On
--- Linux, this process becomes a child subreaper the first time it starts a group, so orphaned descendants are
--- reparented and reaped here even if PID 1 does not reap. A descendant that leaves the group (`setsid`) leaves
--- supervision. Pass `process_group = false` for a child meant to outlive the call. On Linux, a child under a
--- `policy` whose `isolate` includes "file" or "proc" always starts its own session and process group regardless of
--- `process_group`, inside a new pid namespace that ends when the child exits, so nothing it starts outlives it.
---
--- A child started with a [`cosmic.sandbox`] policy (`policy`) gets only what the policy grants (paths, system calls,
--- environment, resources), or it does not start.
---
--- Standard streams are inherited unless redirected to a caller-owned descriptor, "null", or "capture". "capture"
--- collects the last `capture_limit` bytes of the stream in memory for the Result. `input` feeds bytes to stdin. One
--- `poll` loop services every captured stream and `input` while waiting, so neither side can stall the other on a
--- full pipe. You can wait on several handles together with [`Child.wait_any`]. A wait ends when the child exits,
--- never at end of file. A descendant that escaped the group and still holds a captured pipe cannot block a wait.
---
--- A child started with [`Child.start`] keeps running if a signal ends this process, because this process never
--- closes its handle. Two options change that: `ends_with_parent`, or a `policy` that gives the child its own pid
--- namespace, which ends with this process. Only [`Child.run`] holds SIGHUP, SIGINT and SIGTERM for you. A supervisor
--- takes a [`Signal.guard`] and checks `g:cancelled()` after each round of [`Child.wait_any`] or `h:try_wait`,
--- because neither reads the guard. When a signal arrives, the supervisor closes its handles to end their children,
--- then calls `g:release()` before printing its report and exiting non-zero. Do not call `g:close()`, which delivers
--- the signal again and ends this process. See the `supervisor` example in [`cosmic/child_example.tl`]
--- (`cosmic docs Child.wait_any` shows it).
---
--- In a [`Poll.run`] task, every wait here (on a handle or stream, or in [`Child.run`], [`Child.wait_any`] and
--- [`Child.end_strays`]) yields to the run so other tasks keep running. Outside [`Poll.run`], a wait blocks the
--- thread.
---
--- Where the platform gives an exit descriptor (a pidfd on Linux, a kqueue on Darwin), a child's exit wakes a wait
--- once the kernel reports it. That comes a moment after the child's last act, lengthened by teardown and scheduling
--- on a busy host. On other platforms, waits poll every 10 ms.
---
--- If a wait's task is cancelled, the wait returns nil and a Failure of kind "cancelled" (or the string
--- [`Poll.CANCELLED`] from a stream end). The child keeps running until its handle ends it. Ending a child in a
--- cancelled task (from [`Child.run`], a close or a timeout) still waits through the run under [`Poll.shielded`]
--- until the child is gone. That takes up to its grace period ([`Child.Options.grace_ns`], 250 ms by default) plus about a
--- second for each child that ignores SIGTERM, mostly waiting for its group to empty. A child stuck in a kernel
--- system call past SIGKILL can add up to 10 s. A close in a finalizer blocks the thread for the same time.
--- [`Child.end_strays`] does not fail in a cancelled task; it finishes and returns its count.
---
--- A stream redirected to "stream" is yours to read or write while the child runs. Use the handle's `stdout_stream`
--- or `stderr_stream` (each a [`cosmic.stream`] Reader) or `stdin_stream` (a Writer). While one stream waits, it also
--- services the child's other streams. Reading stdout cannot stall when the child blocks on a full stderr, and
--- writing stdin cannot stall when the child blocks on a full stdout. Output that arrives meanwhile waits in memory,
--- up to `capture_limit` unread bytes per stream; beyond that, the child waits until you read. Nothing streamed is
--- dropped, and nothing is kept for the Result.
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Mounts = require("internal.cosmic.mounts")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local type RelayStart = require("internal.cosmic.relay_start")
local Signal = require("cosmic.signal")
local type Cgroup = require("cosmic.child.cgroup")
local type Rules = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local Stream = require("cosmic.stream")
local Clock = require("cosmic.clock")

local isatty = sys.isatty

-- The calls that start, feed and reap a child (and hold this process's signals meanwhile) live in the raw process
-- table under the reserved `internal.cosmic.` namespace. See cosmic/store.tl for why. Keeping it private ensures only
-- a handle reaps a child it owns. In an adopting process, `collect` reaps every child with `waitpid(-1)`, and a
-- public call could steal a status from it.
local type raw_process = require("internal.cosmic.process")

local raw = require("internal.cosmic.process")

local Hold = require("cosmic.child.hold")
local type Held = Hold.Held
local holds_by_seatbelt = Hold.holds_by_seatbelt
local layer_text = Hold.layer_text
local make_tmp = Hold.make_tmp
local refused_descriptor = Hold.refused_descriptor
local with_grants = Hold.with_grants

local ChildOptions = require("cosmic.child.options")
local ChildHandle = require("cosmic.child.handle")
local ChildWiring = require("cosmic.child.wiring")
-- A start with no policy loads neither cosmic.child.plan nor cosmic.child.relay, and only one that the system refuses
-- loads cosmic.child.hint.
local type ChildRelay = require("cosmic.child.relay")
local type Result = ChildHandle.Result
local type Stderr = ChildOptions.Stderr
local type Options = ChildOptions.Options
local type Handle = ChildHandle.Handle
local type Pty = ChildWiring.Pty
local type Wiring = ChildWiring.Wiring
local type RelayPrep = ChildRelay.RelayPrep
local type RelayLaunch = ChildRelay.RelayLaunch
local DEFAULT_CAPTURE_LIMIT <const> = 16 * 1024 * 1024

local type Guard = Signal.Guard

--- Returns nil and a [`Failure`] of `why` under this module's name, for module failures rather than system call
--- errors.
local refuse <const> = Failure.refuser("child")

--- What [`Child.start_on_pty`] returns.
local record PtyStart
  --- The child, as [`Child.start`] returns it.
  child: Handle
  --- The pty's master, close-on-exec and blocking: the caller's to
  --- read, write and close. Closing it hangs the child's terminal up.
  master: integer
  --- The pty's slave, the caller's to close, when [`PtyOptions.keep_slave`]
  --- asked for it; -1 otherwise.
  slave: integer
end

--- Options for [`Child.start_on_pty`].
local record PtyOptions
  --- The child's standard streams (0 for stdin, 1, 2) attached to the pty terminal. Give at least one, with no
  --- duplicates. A stream listed here takes no `opts` field of its own (`stdin`, `stdout`, `stderr`, or `input` for
  --- stdin). Any other stream follows `opts`, and a terminal among them is refused under a `policy` as in
  --- [`Child.start`].
  streams: {integer}
  --- Whether to also return the open, close-on-exec slave descriptor for the caller to close after reading all
  --- output. On macOS, closing the last slave descriptor drops unread output on the master. Holding the slave
  --- prevents output loss when a child writes and exits at once.
  keep_slave?: boolean
  --- The terminal's size in character cells, set before the child starts,
  --- or nil for the system's default. Given with `columns` or not at all,
  --- each in 0..65535: anything else raises before a pty opens.
  rows?: integer
  --- Its width, set with `rows`.
  columns?: integer
end

local record Child
  --- What a finished child left: how it ended, and what it wrote where a stream is captured.
  type Result = ChildHandle.Result
  --- What a start takes: the child's environment, directory, streams, limits and policy.
  type Options = ChildOptions.Options
  --- Opens a connection routed by [`Child.Options.routes`] to `host` (a name, or a numeric address without brackets) at
  --- `port`, waiting at most `timeout_ns`. Returns the connection, or nil and a [`Failure`]. The program is told only
  --- whether the connection timed out, was refused or was unreachable; a dial function that needs to report more logs
  --- it.
  type Dial = ChildOptions.Dial
  --- What an approval from [`Child.Options.ask_connect`] allows: "once" allows only the requested connection, and
  --- "run" allows every connection to that host and port while the program runs.
  type Approval = ChildOptions.Approval
  --- The user and group a child runs as.
  type Credentials = ChildOptions.Credentials
  --- Where a child's relay writes its log.
  type RelayLog = ChildOptions.RelayLog
  --- What `h:try_wait` returns.
  type TryWait = ChildHandle.TryWait
  --- What `h:drain` takes: its limits and its sinks.
  type DrainOptions = ChildHandle.DrainOptions
  --- Why `h:drain` returned.
  type DrainKind = ChildHandle.DrainKind
  --- What `h:drain` returns.
  type DrainResult = ChildHandle.DrainResult
  --- A started child, whose methods `cosmic docs Child.Handle` lists.
  type Handle = ChildHandle.Handle
  type PtyStart = PtyStart
  type PtyOptions = PtyOptions
  --- Where a child's standard input comes from, when it is not a descriptor.
  type Stdin = ChildOptions.Stdin
  --- Where a child's standard output goes, when it is not a descriptor.
  type Stdout = ChildOptions.Stdout
  --- Where a child's standard error goes, when it is not a descriptor.
  type Stderr = ChildOptions.Stderr

  --- The [`Child.Options.timeout_ns`] of a child that runs until it is ended:
  --- no limit.
  FOREVER: integer
end

Child.FOREVER = ChildOptions.FOREVER

--- Returns the shell exit status for `result`: its exit code, or 128 plus the terminating signal number. Returns 1 if
--- `result` has neither, which [`Child.run`] and `h:wait` never return. Use this to exit with the child's status. A
--- child ended by timeout gets 128 plus its terminating signal, not the 124 of `timeout(1)`.
function Child.shell_status(result: Result): integer
  local signal = result.signal
  if signal ~= nil then return 128 + signal end
  return result.code or 1
end

--- Returns the real path of the core that runs when a policy starts this program ([`Proc.relaunch`]), or nil if this
--- is a host program running as its own file. Granting `x` on the core lets the child run this program again without
--- granting `x` on this program's file, so a policy can allow writing that file.
function Child.core(): string?
  return require("cosmic.child.plan").relaunched_core()
end

--- Returns the policy that [`Child.start`] holds its child to for `opts`: `policy`, or with `layers`, their
--- intersection with each path grant resolved to its real path ([`Child.Options.layers`]). Returns false if neither is set,
--- or nil and a [`Failure`] if the layers are refused or do not intersect.
function Child.policy_of(opts: Options): (Rules.Policy | false) | (nil, Failure)
  if opts.layers ~= nil then
    return require("cosmic.child.plan").layered_policy(opts, opts.layers!)
  end
  local given = opts.policy
  if given == nil then return false end
  return given
end

--- Returns the descriptors past stdio that [`start`] hands the child, from `slots` and `held`'s relaunch. Refuses a
--- terminal on any descriptor the child would hold under a policy (which can inject input via TIOCSTI into the
--- caller's session), a file open for appending, and any descriptor `nest` cannot take. Returns nil and a reason when
--- it refuses.
local function held_slots(held: Held?, slots: {integer:integer}, pty?: Pty): {integer:integer}?, string
  -- No call of a page puts input into a terminal.
  if held ~= nil and held.page == nil then
    -- A terminal on any descriptor the child holds, not only stdio, lets it inject input (TIOCSTI) into the caller's
    -- session. The descriptors the runtime retains of its own (its artifact and core) are files, and every binding
    -- refuses them by raising; any other error is raised again.
    for number = 0, 2 do
      local fd = slots[number] or number
      if not (pty ~= nil and pty.streams[number] == true) and isatty(fd) then
        return nil, "terminal stdio[" .. tostring(number) .. "] needs a pty relay: run it with HeldRun.run (cosmic.sandbox.held_run)"
      end
    end
    for number, fd in pairs(slots) do
      if number <= 2 then continue end
      local looked, terminal = pcall(isatty, fd)
      if not looked then
        if not tostring(terminal):find("retained", 1, true) then error(terminal, 0) end
      elseif terminal then
        return nil, "terminal fds[" .. tostring(number) .. "] is a terminal, which a held program cannot use: pass a pipe"
      end
    end
  end
  if held ~= nil then
    local why = refused_descriptor(slots, held.nests)
    if why ~= "" then
      return nil, why
    end
  end
  local extra: mut {integer:integer} = {}
  for number, fd in pairs(slots) do
    if number > 2 then
      extra[number] = fd
    end
  end
  if held ~= nil and held.fds ~= nil then
    for number, fd in pairs(held.fds) do
      if slots[number] ~= nil then
        return nil, "fds[" .. tostring(number) .. "] is reserved for this program's " ..
          "relaunch (its artifact, core or database): choose another"
      end
      extra[number] = fd
    end
  end
  return if next(extra) ~= nil then extra else nil end, ""
end

--- Removes what a failed start made for its child: the `tmp` directory and `cgroup`.
local function unmake(held: Held?, cgroup: Cgroup.Made?)
  if held ~= nil and held.tmp ~= "" then local _, _ = Hold.remove_tmp(held.tmp, held.tmp_above) end
  if cgroup ~= nil then
    local _, _ = sys.close(cgroup.procs)
    local _ = require("cosmic.child.cgroup").remove(cgroup.path)
  end
end

--- Forward declaration for starting a child's relay, which [`start`] starts as any child.
local record Starter
end

--- Runs [`start`] under `policy`, which grants `secured`'s file when the policy has a `credential` grant.
local function start_under(argv: {string}, opts: Options, policy: Rules.Policy?, secured: RelayStart.Secured?, pty?: Pty,
                           serves_relay?: integer, relays?: boolean): (Handle) | (nil, Failure)
  -- Refuse an explicit terminal before inspecting any platform policy:
  -- it needs a relay even on a host that cannot apply that policy.
  if policy ~= nil and not Hold.holds_by_page() then
    local stdin, stdout, stderr = opts.stdin, opts.stdout, opts.stderr
    local streams = { if stdin is integer then stdin else -1 end, if stdout is integer then stdout else -1 end,
      if stderr is integer then stderr else -1 end }
    for i, stream in ipairs(streams) do
      if stream >= 0 and isatty(stream) then
        return refuse("start: sandbox: terminal stdio[" .. tostring(i - 1) .. "] needs a pty relay: run it with HeldRun.run (cosmic.sandbox.held_run)")
      end
    end
  end
  local mounted = Mounts.now
  if policy ~= nil and mounted ~= nil and mounted.within(opts.cwd) then
    return refuse("start: " .. (if opts.cwd ~= nil then "cwd" else "the current directory" end) ..
        " is in a mounted volume, which a program under a policy does not have: name another in cwd")
  end
  -- It finds the directories of the system by the system's names.
  if policy ~= nil and mounted ~= nil and opts.cwd ~= nil then
    opts = { ...opts, cwd = mounted.first_name(opts.cwd!) }
  end
  local held: Held?
  if policy ~= nil then
    local ChildPlan = require("cosmic.child.plan")
    local made: Held?
    local why: Failure?
    if Hold.holds_by_page() then
      made, why = ChildPlan.held_by_page(argv, opts, policy)
    elseif holds_by_seatbelt() then
      made, why = ChildPlan.held_by_seatbelt(argv, opts, policy, pty, serves_relay)
    else
      made, why = ChildPlan.held_to(argv, opts, policy, relays == true)
    end
    if made == nil then return nil, Failure.within(why!, "child: start") end
    if secured ~= nil then
      made.pair = secured.pair
      for _, name in ipairs(require("internal.cosmic.relay_certificate").VARIABLES) do
        -- A value of the policy's own stays. One passed on from this process does not: the file holds the
        -- certificates it names.
        if (ChildPlan.setup_of(policy).set_env or {})[name] == nil then
          made.env[name] = secured.file
        end
      end
    end
    held = made
  end
  local grouped = opts.process_group ~= false
  if grouped and ChildHandle.reaping.adopting == nil then
    local subreaper, _ = raw.subreaper()
    ChildHandle.reaping.adopting = subreaper
  end
  local wiring: Wiring = { child_ends = {}, ours = {}, streams = {} }
  local slots, wire_trouble = ChildWiring.wire(opts, wiring, pty)
  if slots == nil then
    ChildWiring.unwire(wiring, false)
    return refuse("start: " .. wire_trouble)
  end
  local extra, slots_trouble = held_slots(held, slots, pty)
  if slots_trouble ~= "" then
    ChildWiring.unwire(wiring, false)
    return refuse("start: sandbox: " .. slots_trouble)
  end
  local sandbox: raw_process.Sandbox? = nil
  local credentials: raw_process.Credentials?
  local opts_credentials = opts.credentials
  if opts_credentials ~= nil then
    credentials = { user = opts_credentials.user!, group = opts_credentials.group! }
  end
  local path, env, cwd = argv[1], opts.env, opts.cwd
  local prep: RelayPrep?
  local channel: {integer}?
  local early: RelayLaunch?
  local cgroup: Cgroup.Made?
  local cgroup_limits = if held ~= nil then held.cgroup_limits else nil end
  if held ~= nil then
    path, env = held.path, held.env
    local drop = held.drop
    if drop ~= nil then credentials = { user = drop.uid, group = drop.gid } end
    local held_cwd = held.cwd
    if held_cwd ~= nil then cwd = held_cwd end
    local relay, relay_trouble = require("cosmic.child.relay").start_relay(held, opts, Starter.relay)
    if relay == nil then
      ChildWiring.unwire(wiring, false)
      return require("cosmic.child.relay").relay_refused(relay_trouble)
    end
    prep, channel, early = relay.prep, relay.channel, relay.early
    -- Both put what they make in `held.sandbox`.
    local why = if held.wants_tmp then make_tmp(held) else "" end
    sandbox = held.sandbox
    if channel ~= nil then
      local RelayPorts = require("internal.cosmic.relay_config")
      sandbox = { ...sandbox, relay = { fd = channel[1]!, ports = { RelayPorts.http_port, RelayPorts.socks_port } } }
    end
    local unveil = sandbox.unveil
    if unveil ~= nil then
      sandbox = { ...sandbox, unveil = { ...unveil, above = require("internal.cosmic.start_files").directory() } }
    end
    local plan = held.page
    if plan ~= nil and why == "" then
      local text, unsaid = require("cosmic.sandbox.page").text(plan)
      if text == nil then why = unsaid.message else sandbox = { page = text } end
    end
    local layer = held.layer
    if why == "" and layer ~= nil then held.env["COSMIC_SANDBOX_LAYER"] = layer_text(layer) end
    if why == "" and cgroup_limits ~= nil then
      cgroup, why = require("cosmic.child.cgroup").make(cgroup_limits)
      if cgroup ~= nil then sandbox = { ...sandbox, cgroup = cgroup.procs } end
    end
    if why ~= "" then
      ChildWiring.unwire(wiring, false)
      if channel ~= nil then local _, _ = sys.close(channel[1]!) end
      if early ~= nil then require("cosmic.child.relay").kill_relay(early.handle) end
      unmake(held, nil)
      return refuse("start: sandbox: " .. why)
    end
  end
  local copy: Mounts.Copied? = nil
  local run_argv = if held ~= nil and held.argv ~= nil then held.argv else argv end
  if mounted ~= nil and held == nil then
    local handed = mounted.handed(cwd)
    if handed.refused ~= nil then
      ChildWiring.unwire(wiring, false)
      return refuse("start: cwd: " .. handed.refused)
    end
    local made, why, code = mounted.program(path!, cwd)
    if made ~= nil then
      copy, path = made, made.path
      if made.lock ~= nil then
        -- Past those a script names, which have one digit.
        local number = 10
        while (extra or {})[number] ~= nil do number = number + 1 end
        local more: mut {integer:integer} = { [number] = made.lock }
        for given_number, fd in pairs(extra or {}) do
          more[given_number] = fd
        end
        extra = more
      end
    elseif why ~= "" then
      ChildWiring.unwire(wiring, false)
      return nil, Failure.system(code, nil, "child: start: " .. path! .. ": " .. why)
    end
    local given: mut {string:string} = {}
    for name, value in pairs(env or sys.environ()) do
      given[name] = value
    end
    given[Mounts.VARIABLE] = ";" .. handed.text
    local reach = handed.reach
    if reach ~= nil and Hold.holds_by_page() then
      local programs: mut {string} = { path! }
      if copy ~= nil and copy.core ~= nil then programs[#programs + 1] = copy.core!.path end
      local text, unsaid = require("internal.cosmic.reach").text(reach(programs))
      if text == nil then
        ChildWiring.unwire(wiring, false)
        if copy ~= nil and copy.remove ~= nil then local _, _ = copy.remove() end
        return refuse("start: the mounts: " .. unsaid)
      end
      sandbox = { page = text }
    end
    local core = if copy ~= nil then copy.core else nil end
    -- Another user may not reach this one's core. On a pty there is no second try: the first took the terminal.
    if core ~= nil and credentials == nil and pty == nil then
      path = core.path
      local words: mut {string} = { core.path, table.unpack(core.words) }
      table.move(argv, 2, #argv, #words + 1, words)
      run_argv = words
      for name, value in pairs(core.env) do
        given[name] = value
      end
      -- As the launcher does with a start that the caller's environment describes.
      given["COSMIC_PORTABLE_ARTIFACT_FD"] = nil
      given["COSMIC_PORTABLE_CORE_FD"] = nil
      given["COSMIC_PORTABLE_CORE_HASHED"] = nil
    end
    env = given
    cwd = handed.cwd or cwd
  end
  -- Nothing but the spawn lies between making the directory and handing ownership to the handle. A spawn that raises
  -- (on a refused argument) must not leave the directory or the wired descriptors behind.
  --
  -- The pty's path is the terminal where stdin is on it.
  local terminal: boolean | string = false
  if pty ~= nil and pty.streams[0] == true then
    terminal = if pty.name ~= nil then pty.name else true end
  end
  local start: raw_process.SpawnOptions = { path = path!, argv = run_argv, environment = env, cwd = cwd,
    stdin = slots[0], stdout = slots[1], stderr = slots[2], process_group = grouped, fds = extra, sandbox = sandbox, credentials = credentials, terminal = terminal, ends_with_parent = opts.ends_with_parent == true or (early ~= nil and held ~= nil and held.seatbelt == true) }
  local called, pid, trouble, errno = pcall(raw.spawn, start)
  if called and pid == nil and copy ~= nil and run_argv ~= argv then
    -- The core was removed since, or a policy keeps this process from it and lets it run another file.
    path = copy.path
    called, pid, trouble, errno = pcall(raw.spawn, { ...start, path = copy.path, argv = argv })
  end
  if (not called or pid == nil) and copy ~= nil and copy.remove ~= nil then
    local _, _ = copy.remove()
  end
  if not called then
    ChildWiring.unwire(wiring, false)
    if channel ~= nil then local _, _ = sys.close(channel[1]!) end
    if early ~= nil then require("cosmic.child.relay").kill_relay(early.handle) end
    unmake(held, cgroup)
    error(pid, 0)
  end
  ChildWiring.unwire(wiring, pid ~= nil)
  if channel ~= nil then
    -- The program's end of the channel is its own now.
    local _, _ = sys.close(channel[1]!)
  end
  if not pid then
    if early ~= nil then require("cosmic.child.relay").kill_relay(early.handle) end
    unmake(held, cgroup)
    -- The errno stays the cause a caller tests; the words say the step
    -- and why it may have come.
    local reason, code = trouble, errno
    local said = "child: start: " .. reason .. require("cosmic.child.hint").spawn_hint(reason, code, held, argv, opts, path, slots)
    if code == 0 then return nil, Failure.new(said) end
    return nil, Failure.system(code, nil, said)
  end
  local timeout = opts.timeout_ns
  local deadline = Clock.deadline(if timeout ~= ChildOptions.FOREVER then timeout else nil end)
  local h = ChildHandle.make_handle(pid, grouped, opts.capture_limit or DEFAULT_CAPTURE_LIMIT, deadline,
    opts.grace_ns or ChildHandle.TERM_GRACE_NS, if sandbox ~= nil then sandbox.resolved else nil end)
  if held ~= nil and held.tmp ~= "" then h._tmp, h._tmp_above = held.tmp, held.tmp_above end
  if copy ~= nil then h._uncopy = copy.remove end
  if cgroup ~= nil then
    h._cgroup = cgroup.path
    local _, _ = sys.close(cgroup.procs)
  end
  if held ~= nil and held.seatbelt == true then h._seatbelt = held.sandbox.seatbelt end
  if #wiring.streams > 0 then h._streams = wiring.streams end
  local input_fd = wiring.input_fd
  if input_fd ~= nil then
    local input = assert(wiring.input)
    h._input_fd, h._input, h._input_at = input_fd, input, 0
    if #input == 0 then ChildHandle.end_input(h) end
  end
  local feed_fd = wiring.feed_fd
  if feed_fd ~= nil then
    h._feed_fd = feed_fd
    h.stdin_stream = ChildHandle.feed_writer(h, feed_fd)
  end
  for index, stream in ipairs(wiring.streams) do
    if stream.streamed then
      local reader = ChildHandle.pipe_reader(h, index)
      if stream.child_fd == 1 then h.stdout_stream = reader else h.stderr_stream = reader end
    end
  end
  -- Opened last, once the handle is whole, so no allocation comes between opening the watch and storing it in the
  -- handle. It is also opened before anything reaps the child, since nothing after spawn has called `collect`.
  -- Without a watch (when the platform or a filter provides none), the handle polls for exit every POLL_NS instead.
  local watch, _ = raw.exit_watch(pid)
  if watch ~= nil then h._exit_fd = watch end
  if early ~= nil then h._relay = early.handle end
  if cgroup ~= nil and cgroup_limits ~= nil then
    local why = require("cosmic.child.cgroup").hold(cgroup.path, cgroup_limits)
    if why ~= "" then
      if early ~= nil then require("cosmic.child.relay").kill_relay(early.handle) end
      ChildHandle.kill_whole(h)
      local _, _ = ChildHandle.end_or_kill(h)
      return refuse("start: sandbox: " .. why)
    end
  end
  if channel ~= nil then
    -- A channel is made with the relay it serves and the preparation it
    -- was started from.
    local relay, prepared = assert(early), assert(prep)
    local awaited, served, serve_trouble = pcall(require("cosmic.child.relay").await_relay, relay, prepared.log)
    local lost = if not awaited then tostring(served) elseif not served then serve_trouble else nil end
    if lost ~= nil then
      -- A program with no way out is no program the policy described.
      require("cosmic.child.relay").kill_relay(relay.handle)
      local _, _ = sys.kill(ChildHandle.target(h), sys.SIGKILL)
      local _, _ = ChildHandle.end_or_kill(h)
      return require("cosmic.child.relay").relay_refused(lost)
    end
  end
  return h
end

--- Runs [`Child.start`] on validated options. When `pty` is given (created by [`Child.start_on_pty`]), the standard
--- streams `pty` lists use its slave and are not refused as a terminal. If stream 0 is among them, the slave also
--- becomes the child's controlling terminal.
local function start(argv: {string}, opts: Options, pty?: Pty, serves_relay?: integer, relays?: boolean): (Handle) | (nil, Failure)
  local layered, layered_why = Child.policy_of(opts)
  if layered == nil then return nil, Failure.within(layered_why, "child: start") end
  if layered == false or #require("cosmic.sandbox").credentials(layered) == 0 then
    return start_under(argv, opts, if layered ~= false then layered else nil end, nil, pty, serves_relay, relays)
  end
  local secured, unsecured = require("internal.cosmic.relay_start").secured(layered)
  if secured == nil then return refuse("start: sandbox: " .. unsecured) end
  local own <close> = secured
  local policy = with_grants(layered, { { path = own.file, letters = "r" } })
  local handle, why = start_under(argv, opts, policy, own, pty, serves_relay, relays)
  if handle == nil then return nil, why end
  handle._trust, own.kept = own.dir, true
  return handle
end

--- Starts the relay process for `prep` as a child running this program's core on the sealed database. Descriptor 3 is
--- `channel` (the end of the program's relay channel that carries the listeners); on macOS, descriptors from 3 onward
--- are the listeners on the host's loopback. The relay runs in this process's network, where it connects and resolves
--- itself. Its standard input carries the config and, while held open, keeps the relay alive. From then on, the
--- relay's handle owns what it was handed.
---
--- Returns once the relay reports that it has opened its database, which happens before it waits for the listeners;
--- the database is not needed after that. Returns nil and a reason if it cannot start or exits first.
function Starter.relay(prep: RelayPrep, channel: integer?): RelayLaunch?, string
  local Relay = require("cosmic.child.relay")
  local program, program_trouble = Proc.executable()
  if program == nil then
    return nil, "this program's own file is unknown: " .. tostring(program_trouble)
  end
  local logged = prep.log
  local log: integer | Stderr
  if logged is integer then
    log = logged
  else
    log = if logged == "inherit" then "inherit" else "null" end
  end
  local fds: mut {integer: integer} = {}
  if channel ~= nil then fds[3] = channel end
  for number, fd in pairs(prep.handover.fds) do
    fds[number] = fd
  end
  local started, trouble = start({ program }, { policy = prep.policy, cwd = "/", stdin = "stream",
    stdout = "stream", stderr = log, fds = fds, capture_limit = 4096, timeout_ns = Relay.RELAY_READY_NS },
    nil, prep.port, true)
  if started == nil then return nil, (tostring(trouble):gsub("^child: start: ", "")) end
  local relay: Handle = started
  relay._handover = prep.handover
  local feed, reader = relay.stdin_stream, relay.stdout_stream
  if feed == nil or reader == nil then
    Relay.kill_relay(relay)
    return nil, "the relay has no standard streams"
  end
  local written, write_trouble = feed:write(prep.config .. "\n")
  if not written then
    Relay.kill_relay(relay)
    return nil, "cannot write the relay's config: " .. tostring(write_trouble)
  end
  local launch: RelayLaunch = { handle = relay, lines = Stream.lines(reader) }
  local began, why = Relay.relay_says(launch, "opened", prep.log)
  if not began then return nil, why end
  return launch, ""
end

--- Starts one executable and returns an owning handle. argv[1] is an exact path, without PATH lookup: [`Proc.find`]
--- finds a program by name. Dropping or closing a handle whose child is unfinished ends the child and its group.
--- `wait(timeout)` does the same on expiry, as does any wait once the child's `timeout_ns` (counted from here) has
--- passed. Nothing ends the child for `timeout_ns` while nothing waits on it ([`Child.Options.timeout_ns`]). Returns nil
--- and a [`Failure`] if the child cannot be started.
function Child.start(argv: {string}, opts: Options): (Handle) | (nil, Failure)
  ChildOptions.validate(argv, opts)
  local started, why = start(argv, opts)
  if started == nil then return nil, why end
  return started
end

--- Each promise and socket family by its name, as spawn takes them.
local PROMISE_OF <const>: {string:Rules.Promise} = { fork = "fork", jit = "jit", fattr = "fattr", nest = "nest",
  setid = "setid" }
local SOCKET_OF <const>: {string:Rules.Socket} = { unix = "unix", inet = "inet" }

--- How [`Child.layers`] names the directory `tmp` makes at the start, since [`Child.layers`] does not create it.
local TMP_MADE <const> = "(the directory tmp makes at the start, named by TMPDIR)"

--- Spawn's grants as a policy's paths.
local function paths_of(grants?: {raw_process.Grant}): mut {Rules.Path}
  local out: mut {Rules.Path} = {}
  for _, grant in ipairs(grants or {}) do
    out[#out + 1] = { path = grant.path, letters = grant.access }
  end
  return out
end

--- Returns the kernel layers that [`Child.start`] of `argv` under `opts.policy` and `opts.layers` would apply, read
--- from the spawn plan without starting a child ([`Sandbox.Layers`]). The layers include the Landlock ruleset with
--- the start's `rx` grants, the second ruleset a cosmic child's core applies at boot, the seccomp groups, whether
--- execve is refused, the socket families, the namespaces and root, the relay's hosts, the declared loopback
--- addresses, and the rlimits. Because no `tmp` directory is created here, it is named by what it will be.
---
--- This runs the same policy and program checks and planning steps as a start. It queries tailscaled for a tailnet
--- target's nodes (or `opts.tailnet` for its status). For a cosmic child of a root caller, it copies this program's
--- core into the shared directory a start runs it from, and gives an `own_database` to its user's group.
---
--- It does not check what a start checks at spawn time: handed-over descriptors (`fds`, a terminal, and `nest`'s
--- rules for them), the relay's start, and whether the kernel supports Landlock and namespaces. A start may still
--- fail where this succeeds. Returns nil and a [`Failure`] if the plan refuses the start, if there is no policy, or
--- on macOS (where a Seatbelt profile holds the child instead).
function Child.layers(argv: {string}, opts: Options): (Rules.Layers) | (nil, Failure)
  local SandboxRules = require("cosmic.sandbox")
  ChildOptions.validate(argv, opts)
  local ChildPlan = require("cosmic.child.plan")
  local policy, layered_why = Child.policy_of(opts)
  if policy == nil then return nil, Failure.within(layered_why, "child: layers") end
  if policy == false then return refuse("layers: a start with no policy is held by no layer") end
  if Hold.holds_by_page() then
    return refuse("layers: in a web page the page's host holds the child, not Landlock and seccomp")
  end
  if holds_by_seatbelt() then
    return refuse("layers: on macOS a Seatbelt profile holds the child, not Landlock and seccomp")
  end
  local held, why = ChildPlan.held_to(argv, opts, policy, false)
  if held == nil then return nil, Failure.within(why, "child: layers") end
  local merged, merge_why = SandboxRules.union(policy)
  if merged == nil then return nil, Failure.within(merge_why, "child: layers") end
  local sandbox = held.sandbox
  local landlock = paths_of(sandbox.grants)
  local boot = paths_of(held.layer)
  -- The directory `tmp` makes outside `isolate` file, granted to both
  -- rulesets at the start ([`make_tmp`]).
  if held.wants_tmp then
    local made: Rules.Path = { path = TMP_MADE, letters = "rwc" }
    landlock[#landlock + 1] = made
    if held.layer ~= nil then boot[#boot + 1] = made end
  end
  local unveiled = sandbox.unveil ~= nil or sandbox.proc == true
  -- What an unveiled child's ruleset is given of its own in the child
  -- (core/sandbox_root.c's `own_rules`): its procfs to read, and the
  -- tmpfs `tmp` mounts at /tmp.
  local unveil = sandbox.unveil
  local shows_proc = sandbox.proc == true
  if unveil ~= nil then
    for _, bind in ipairs(unveil.binds) do
      if ChildPlan.own_proc(bind) then shows_proc = true end
    end
  end
  if shows_proc then landlock[#landlock + 1] = { path = "/proc", letters = "r" } end
  if unveil ~= nil and unveil.tmp ~= nil then
    landlock[#landlock + 1] = { path = "/tmp", letters = if unveil.tmp_exec == true then "rwxc" else "rwc" end }
  end
  local last = if held.layer ~= nil then boot else landlock end
  local runs = held.layer == nil
  if not runs then
    for _, grant in ipairs(last) do
      if grant.letters:find("x", 1, true) ~= nil then runs = true end
    end
  end
  local calls: mut {Rules.Promise} = {}
  for _, name in ipairs(sandbox.promises or {}) do
    local promise = PROMISE_OF[name]
    if promise ~= nil then calls[#calls + 1] = promise end
  end
  local sockets: mut {Rules.Socket} = {}
  for _, name in ipairs(sandbox.sockets or {}) do
    local family = SOCKET_OF[name]
    if family ~= nil then sockets[#sockets + 1] = family end
  end
  local namespaces: mut {Rules.Namespace} = {}
  if unveiled then namespaces = { "user", "pid", "mount", "ipc" } end
  if sandbox.offline == true then
    if not unveiled then namespaces[#namespaces + 1] = "user" end
    namespaces[#namespaces + 1] = "net"
  end
  local credentials: mut {string} = {}
  for _, one in ipairs(held.credentials or {}) do
    credentials[#credentials + 1] = one.name .. "@" .. one.host
  end
  local rlimits: mut {string:integer} = {}
  for name, value in pairs(sandbox.rlimits or {}) do
    rlimits[name] = value
  end
  return {
    landlock = landlock, boot = boot, calls = calls, exec_refused = not runs,
    sockets = sockets, namespaces = namespaces, root = sandbox.unveil ~= nil, relay = held.relay or {}, credentials = credentials,
    loopback = SandboxRules.loopback(merged), rlimits = rlimits,
    memory_bytes = (held.cgroup_limits or {}).memory_bytes, cpu_percent = (held.cgroup_limits or {}).cpu_percent,
  }
end

--- The two ends of a pty opened by [`Child.start_on_pty`], closed when it returns or raises. Once the child starts,
--- it holds its own slave; keeping the parent's slave open would stop the master from ever reading the end of the
--- child's output.
local class PtyHolder
  master: integer
  slave: integer
  --- Whether the master is the caller's.
  mut keep: boolean
  --- Whether the slave is the caller's too.
  mut keep_slave: boolean

  function __close(self)
    if not self.keep_slave then
      local _, _ = sys.close(self.slave)
    end
    if not self.keep then
      local _, _ = sys.close(self.master)
    end
  end
end

--- Starts a program as [`Child.start`] does, using a new pty for the standard streams `pty.streams` lists, and
--- returns the child with the pty's master. This is the only start that gives a child under a `policy` a terminal,
--- and that terminal is always the one opened here with the caller holding the master. A descriptor the caller passes
--- never becomes the child's terminal, because a program holding the caller's own terminal could inject input into
--- its session and write control sequences to it. A caller that owns the master reads what the child writes and
--- filters it (as the `cosmic sandbox` relay does).
---
--- When stdin is among the streams, the child starts its own session with the pty as its controlling terminal before
--- policy confinement, so `process_group` has no effect. Without stdin, it has no controlling terminal. Under a
--- `policy` on macOS, the profile grants the child that terminal and `/dev/tty`, which it does not otherwise get.
---
--- Returns nil and a [`Failure`] if the pty cannot be opened, its size cannot be set, or the start fails. Giving
--- `pty.rows` or `pty.columns` without the other, or outside 0..65535, raises before a pty opens. `argv` is the
--- program and its arguments, as [`Child.start`] takes them. `opts` is the start's options and must not name any of
--- the pty's streams.
function Child.start_on_pty(argv: {string}, opts: Options, pty: PtyOptions): (PtyStart) | (nil, Failure)
  ChildOptions.validate(argv, opts)
  local streams: mut {integer:boolean} = {}
  for _, number in ipairs(pty.streams) do
    if number < 0 or number > 2 or streams[number] == true then
      error("child: each pty stream must be 0, 1 or 2, without duplicates", 2)
    end
    streams[number] = true
  end
  if next(streams) == nil then error("child: a pty needs at least one stream", 2) end
  if (streams[0] == true and (opts.stdin ~= nil or opts.input ~= nil)) or
      (streams[1] == true and opts.stdout ~= nil) or (streams[2] == true and opts.stderr ~= nil) then
    error("child: a stream on the pty takes no stdin, input, stdout or stderr of its own", 2)
  end
  local rows = pty.rows
  local columns = pty.columns
  if (rows == nil) ~= (columns == nil) then
    error("child: a pty's rows and columns must be given together", 2)
  end
  if rows ~= nil and columns ~= nil and (rows < 0 or rows > 65535 or columns < 0 or columns > 65535) then
    error("child: a pty's rows and columns must each be in 0..65535", 2)
  end
  local made, why = sys.openpty()
  if made == nil then return nil, Failure.new("child: pty: " .. why) end
  -- Closes both ends if start raises or fails; closes the slave on any return, and the master unless the caller keeps
  -- it.
  local holding <close>: PtyHolder = { master = made.master, slave = made.slave, keep = false, keep_slave = false }
  if rows ~= nil and columns ~= nil then
    local sized, size_why = sys.setwinsize(made.master, rows, columns)
    if not sized then return nil, Failure.new("child: pty size: " .. size_why) end
  end
  -- Darwin's start opens the slave by name to make it the controlling
  -- terminal, and its profile grants that path; Linux has no use for it.
  local slave_path: string?
  if streams[0] == true and holds_by_seatbelt() then
    local found, name_why = sys.ttyname(made.slave)
    if found == nil then return nil, Failure.new("child: pty: " .. name_why) end
    slave_path = found
  end
  local started, trouble = start(argv, opts, { slave = made.slave, streams = streams, name = slave_path })
  if started == nil then return nil, trouble end
  holding.keep = true
  holding.keep_slave = pty.keep_slave == true
  return { child = started, master = made.master, slave = if holding.keep_slave then made.slave else -1 end }
end

--- Waits for the first handle in `handles` to finish while servicing all of their streams, and returns that handle.
--- Its `wait()` returns the Result at once if settling succeeded; if settling failed, `wait()` tries again and
--- returns why.
---
--- Returns nil and a [`Failure`] of kind "timeout" if `timeout_ns` passes first. In that case no handle finished,
--- nothing failed, and the handles stay running. A Failure of any other kind is a failure of the wait itself.
---
--- If a handle's own [`Child.Options.timeout_ns`] passes first, it is ended as an expired [`Child.Handle.wait`] ends it and
--- returned settled with its Result `timed_out`. Waiting for it to exit can make this call outlast `timeout_ns` by
--- the grace period.
---
--- In a cancelled [`Poll.run`] task, returns nil and a Failure of kind "cancelled" and leaves the handles running.
--- Raises if `timeout_ns` is below 0 or past [`Poll.MOST_NS`].
function Child.wait_any(handles: {Handle}, timeout_ns?: integer): (Handle) | (nil, Failure)
  if #handles == 0 then error("child: no handles to wait for", 2) end
  Poll.checked_ns(timeout_ns, "child", "timeout_ns", 2)
  local deadline = Clock.deadline(timeout_ns)
  while true do
    for _, h in ipairs(handles) do
      if h._result then return h end
      local status, trouble = ChildHandle.exited(h)
      -- A settle that fails leaves the handle unsettled: its `wait` says why.
      if status ~= nil then
        local _, _ = ChildHandle.end_child(h)
        return h
      end
      if trouble ~= nil then return nil, trouble end
      if ChildHandle.overdue(h) then
        local _, _ = ChildHandle.end_child(h)
        return h
      end
    end
    local soonest = deadline
    for _, h in ipairs(handles) do
      soonest = ChildHandle.sooner(soonest, h)
    end
    local left = ChildHandle.slice(soonest, handles)
    if left ~= nil then
      local cancelled = ChildHandle.serve(handles, left)
      if cancelled ~= nil then return nil, cancelled end
    elseif deadline ~= nil and ChildHandle.now() >= deadline then
      return nil, Failure.timeout(Poll.TIMEOUT)
    end
  end
end

--- Returns this thread's children from `children` that no handle owns, excluding the sandbox inits from
--- `sandbox_inits` (each ends with the child it was started for). Returns nil if no child list is available.
local function strays(): {integer}?
  local children, _ = raw.children()
  if children == nil then return nil end
  local inits: mut {integer:boolean} = {}
  for _, pid in ipairs(raw.sandbox_inits()) do
    inits[pid] = true
  end
  local found: mut {integer} = {}
  for _, pid in ipairs(children) do
    if ChildHandle.owned[pid] ~= true and inits[pid] ~= true then found[#found + 1] = pid end
  end
  return found
end

--- Ends and reaps every child of this process that no handle owns. These are descendants a supervised child left
--- behind when it died without ending them (for example, in a separate process group that its group's SIGKILL did not
--- reach) and that this process adopted as subreaper.
---
--- Sends SIGKILL to each stray, and to its process group if it leads one, until none remain or one second passes.
--- Leaves running any stray in a process group listed in `spared`. Returns the number of strays ended. Only a Linux
--- process that adopts orphans can find strays; on other systems this returns 0 and init adopts them.
function Child.end_strays(spared?: {integer}): integer
  if ChildHandle.reaping.adopting ~= true then return 0 end
  local groups: mut {integer:boolean} = {}
  for _, group in ipairs(spared or {}) do
    groups[group] = true
  end
  local ended = 0
  local seen: mut {integer:boolean} = {}
  local deadline = ChildHandle.now() + ChildHandle.STRAYS_NS
  while true do
    ChildHandle.collect()
    local found = strays()
    if found ~= nil and next(groups) ~= nil then
      local ending: mut {integer} = {}
      for _, pid in ipairs(found) do
        -- No group found: ended as before.
        local group, _ = sys.getpgid(pid)
        if group == nil or groups[group] ~= true then ending[#ending + 1] = pid end
      end
      found = ending
    end
    if found == nil or #found == 0 or ChildHandle.now() >= deadline then return ended end
    for _, pid in ipairs(found) do
      local _, _ = sys.kill(-pid, sys.SIGKILL)
      local _, _ = sys.kill(pid, sys.SIGKILL)
      if seen[pid] ~= true then
        seen[pid] = true
        ended = ended + 1
      end
    end
    -- Shielded in a run: ending the strays is a cleanup, which a cancel
    -- does not cut short. Anywhere else Clock.sleep holds the thread.
    local function settle() local _, _ = Clock.sleep(ChildHandle.POLL_NS // 10) end
    if ChildHandle.through_run() then Poll.shielded(settle) else settle() end
  end
end

--- The body of [`Child.run`], once its arguments are checked.
local function run_checked(argv: {string}, opts: Options): (Result) | (nil, Failure)
  local held, guard_trouble = Signal.guard()
  if held == nil then
    return nil, Failure.new("child: signal guard: " .. tostring(guard_trouble))
  end
  -- Closed on exit after the child ends, so the child is ended before the guard restores signals.
  local guard <close>: Guard = held
  local started, start_trouble = start(argv, opts)
  local r: Result?
  local waited: Failure?
  local cleanup_trouble: Failure?
  if started ~= nil then
    -- Ends the child if the run exits by a raise or a killed task.
    local _ending <close> = started
    -- Bounded by the deadline `start` gave it from `opts.timeout_ns`.
    local got, why = started:wait()
    r, waited = got, why
    if not started._closed and (guard:cancelled() ~= 0 or r == nil) then
      local ended, failure = ChildHandle.end_or_kill(started)
      if ended == nil then cleanup_trouble = failure end
    end
  end
  -- Closing re-delivers a caught signal, after the cleanup above.
  local restored, restore_trouble = guard:close()
  if not restored then
    return nil, Failure.new("child: signal restore: " .. tostring(restore_trouble))
  end
  local cancellation = guard:cancelled()
  if cancellation ~= 0 then
    if cleanup_trouble ~= nil then return nil, Failure.cancelled(cleanup_trouble.message) end
    if waited ~= nil then return nil, Failure.cancelled(waited.message) end
    if start_trouble ~= nil then return nil, Failure.cancelled(start_trouble.message) end
    return nil, ChildHandle.cancelled_by(cancellation)
  end
  if cleanup_trouble ~= nil then
    -- A cancelled task's run stays "cancelled" though its cleanup failed.
    if waited ~= nil and waited.kind == "cancelled" then
      return nil, Failure.cancelled(cleanup_trouble.message)
    end
    return nil, cleanup_trouble
  end
  if r then return r end
  if waited ~= nil then return nil, waited end
  return nil, (assert(start_trouble, "a run with no result did not start"))
end

--- Runs a program (one executable path) to completion and returns its [`Result`]. A child that exits nonzero, or is
--- ended by a signal or timeout, still returns a [`Result`] with `ok` false. `argv[1]` is used as given without a PATH
--- search; use [`Proc.find`] to find a program by name. A nil environment inherits this process's environment, and a
--- table replaces it.
---
--- Standard streams inherit by default, or accept caller-owned descriptors (which remain open), "null", or "capture".
--- "stream" is refused because nothing can read or write it before the run returns. A captured stream is available
--- only after the child ends. To show output as it arrives and keep it, start the child with [`Child.start`] and
--- `stdout = "stream"`, and read the handle's `stdout_stream` line by line (see the tee example in
--- [`cosmic/child_example.tl`]).
---
--- The child owns a new process group by default, so timeout cleanup includes descendants. Anything cleanup could not
--- clear (such as group members still alive after SIGKILL or an unremoved policy `tmp`) is listed in the Result's
--- `remains` and is not a run failure.
---
--- The child starts with default SIGINT and SIGTERM dispositions even if this process ignores them (as a shell's
--- `cmd &` ignores SIGINT). While the child runs, SIGHUP, SIGINT and SIGTERM are held in a
--- [`Signal.guard`]: any one ends the child and its group, then the caller's
--- dispositions are restored and the signal is delivered again. The run then returns nil and a [`Failure`] of kind
--- "cancelled" with the message "child: cancelled by signal N".
---
--- If the caller already holds a [`Signal.guard`], the run holds a nested guard. A signal the caller's guard caught
--- before the run began does not end the run, and a signal that ends the run is left to the caller's guard instead of
--- being delivered.
---
--- Returns nil and a Failure if the child cannot be started, or if its guard cannot be opened (with message "child:
--- signal guard: ..."). In a cancelled [`Poll.run`] task, ends the child as a timeout would and returns nil and a
--- Failure of kind "cancelled" ([`Poll.CANCELLED`]).
function Child.run(argv: {string}, opts: Options): (Result) | (nil, Failure)
  ChildOptions.validate(argv, opts)
  if opts.stdin == "stream" or opts.stdout == "stream" or opts.stderr == "stream" then
    error("child: a \"stream\" is read or written while the child runs: use Child.start", 2)
  end
  local Measured = require("internal.cosmic.measured")
  local began = if Measured.tell ~= nil then Clock.monotonic_ns() else 0 end
  local result, why = run_checked(argv, opts)
  local tell = Measured.tell
  if tell ~= nil then
    tell("child", Fs.basename(argv[1] or ""), began, result == nil or result.code ~= 0)
  end
  if result == nil then return nil, why end
  return result
end

return Child
