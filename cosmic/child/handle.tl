--- A started child of [`cosmic.child`]: its handle, the one loop that serves the streams of every child waited on, its
--- end and its [`Result`]. Use [`cosmic.child`]; this module is separate only to keep it smaller.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Sinks = require("cosmic.child.sink")
local Poll = require("cosmic.poll")
local type RelayConfig = require("internal.cosmic.relay_config")
local Innermost = require("internal.cosmic.innermost_guard")
local Waits = require("internal.cosmic.waits")
local sys = require("cosmic.sys")
local Stream = require("cosmic.stream")
local Clock = require("cosmic.clock")
local type raw_process = require("internal.cosmic.process")
local raw = require("internal.cosmic.process")
local Hold = require("cosmic.child.hold")

--- [`sys.poll`] captured when this module loads. Checking an exit watch in [`exited`] is not a pump wait, so a test
--- that stubs [`sys.poll`] to fail a pump does not fail the reap that ends a child.
local look_now <const> = sys.poll

--- Returns nil and a [`Failure`] of `why` under this module's name, for module failures rather than system call
--- errors.
local refuse <const> = Failure.refuser("child")

local record Result
  --- The child's exit status, or nil when a signal ended it.
  code?: integer
  --- The number of the signal that ended the child, or nil when it
  --- exited by itself.
  signal?: integer
  --- Whether the child exited with status 0 and was not ended for
  --- running past its timeout.
  ok: boolean
  --- Whether the child ran past its own [`Child.Options.timeout_ns`] or [`Child.Handle.wait`]'s timeout and was ended for it.
  timed_out: boolean
  --- Captured stdout, when stdout was "capture".
  stdout?: string
  --- Captured stderr, when stderr was "capture".
  stderr?: string
  --- Every captured stream by the child's descriptor number, stdout and
  --- stderr included.
  captured: mut {integer:string}
  --- Whether any captured stream lost its beginning to `capture_limit`, or a [`cosmic.volume`] file receiving output
  --- could not take all of it (for example, when the disk is full).
  truncated: boolean
  --- What settling the child could not clear, in words: members of its
  --- process group still alive after SIGKILL, or a policy's `tmp`
  --- directory that could not be removed. Nil when it cleared all.
  remains?: string
  --- True if the child's network relay (for [`Child.Options.policy`]'s `connect` grants) died while the child ran. The
  --- child is ended with SIGKILL because its connections have no way out. Nil otherwise.
  relay_died?: boolean
  --- Which of this process's stdout or stderr files could not take all the child's output, and why (such as a full
  --- disk or the policy's `limits.file_bytes`), when [`cosmic.sandbox.held_run`] copied it. Nil otherwise. The child
  --- may still have exited 0, because its own writes went to a pipe.
  lost_output?: string
end

--- What [`Child.Handle.try_wait`] returns.
local record TryWait
  --- Whether the child has exited.
  finished: boolean
  --- Its outcome, once `finished`.
  result?: Result
end

-- A streamed output keeps its own queue rather than handing the caller
-- Stream.from_fd over the bare pipe: the queue lets a wait on one stream
-- service the rest, up to `capture_limit` unread bytes each, so reading
-- stdout does not stall on a full stderr, nor writing stdin on
-- a full stdout (child_lua_test's
-- test_reading_stdout_does_not_stall_on_a_full_stderr and
-- test_writing_stdin_does_not_stall_on_a_full_stdout).
--- One captured or streamed output of one child.
local record Pipe
  --- The read end, nil once the stream has ended and it is closed.
  mut fd?: integer
  child_fd: integer
  mut chunks: mut {string}
  --- The unread chunks of a streamed pipe, indexed from `head` to `tail`. Chunks are removed from the front, so the
  --- keys do not form a sequence.
  mut queue: mut {integer: string}
  mut size: integer
  mut truncated: boolean
  --- Whether the caller reads this stream instead of keeping it for the Result. When true, `queue` (not `chunks`) is
  --- read from `head` and written at `tail`, and `size` is how much of it is unread.
  streamed: boolean
  --- The first terminal read or raw poll failure, after any queued bytes.
  mut failure?: string
  mut head: integer
  mut tail: integer
  --- The Reader ended this pipe, explicitly or after an escaped writer.
  mut reader_closed: boolean
  mut consuming: boolean
  --- The mounted-volume file that this process writes the output to.
  sink?: Sinks.Sink
end

--- Bounds and borrowed destinations for [`Child.Handle.drain`].
local record DrainOptions
  --- Required finite wait budget, in nanoseconds; 0 makes one nonblocking round.
  timeout_ns: integer
  --- Required positive total byte budget across both outputs.
  max_bytes: integer
  --- Required exactly when stdout was started as "stream"; never closed here.
  stdout?: Stream.Writer
  --- Required exactly when stderr was started as "stream"; never closed here.
  stderr?: Stream.Writer
end

--- Why a bounded output drain stopped.
local enum DrainKind
  "eof"
  "limit"
  "timeout"
  "interrupted"
  "failed"
end

--- The outcome of [`Child.Handle.drain`], independent of the child's exit status.
local record DrainResult
  --- The stopping condition; an interrupted guard signal remains untaken.
  kind: DrainKind
  --- Source bytes offered to sinks, including a final failed write; never replayed.
  bytes: integer
  --- Empty except for interrupted or failed, which name the original cause.
  reason: string
end

--- How often a wait polls for events that no descriptor reports: the exit of a child without `_exit_fd` (Linux before
--- pidfd_open, or a filter refusing it), or the exit of a group's last member.
local POLL_NS <const> = Clock.ms(10)
--- How often, at minimum, an adopting process wakes during a wait to reap adopted orphans, which no descriptor
--- announces. Keeps a long wait from leaving zombies for long.
local REAP_NS <const> = Clock.seconds(1)
--- The default of [`Child.Options.grace_ns`].
local TERM_GRACE_NS <const> = Clock.ms(250)
--- How long to wait after SIGKILL for the child's remaining group or orphans.
local STRAYS_NS <const> = Clock.seconds(1)
--- How long to wait for a child after SIGKILL. A child exits once it leaves the kernel, which a sync to a busy disk
--- can hold for seconds. The bound caps a call that never returns, such as one on a lost mount.
local KILLED_NS <const> = Clock.seconds(10)
--- How long to wait for a network relay to exit after its standard input closes before ending it.
local RELAY_STOP_NS <const> = Clock.seconds(1)
local CHUNK <const> = 65536

--- Returns the [`Failure`] for a wait or run cancelled by `signal`.
local function cancelled_by(signal: integer): Failure
  return Failure.cancelled("child: cancelled by signal " .. tostring(signal))
end

--- Every pid a handle owns until the handle has settled it. Pids, not
--- handles, so a dropped handle still reaches its finalizer.
local owned: mut {integer:boolean} = {}

--- Exit statuses an adopting process collected for an owned pid before
--- its handle asked; the handle takes its own out.
local reaped: mut {integer:raw_process.ChildStatus} = {}

local record Reaping
  --- Whether this process adopts orphaned descendants: nil until the
  --- first grouped start asks.
  mut adopting?: boolean
end

local reaping: Reaping = {}

local function now(): integer
  return Clock.monotonic_ns()
end

--- Returns whether each handle's exit wakes a wait on `handles`: every handle not yet reaped has an `_exit_fd`.
local function exits_seen(handles: {Handle}): boolean
  for _, h in ipairs(handles) do
    if h._status == nil and h._exit_fd < 0 then return false end
    -- A relay's exit ends its child's wait too.
    local relay = h._relay
    if relay ~= nil and relay._status == nil and relay._exit_fd < 0 then return false end
  end
  return true
end

--- Returns how long the next [`pump`] of `handles` may wait, in nanoseconds, -1 for no limit, or nil once `deadline`
--- has passed. When every exit wakes the wait, the limit is `deadline`, capped at REAP_NS in an adopting process.
--- When an exit must be polled, the limit is POLL_NS, or less as `deadline` nears.
---
--- A signal needs no bound: a wait that a signal can end watches the guards' wake pipe while a guard is open. A wait
--- that starts with no guard open is not ended by a guard another task opens later. Each wait checks the guards open
--- when it begins, and a guard opened meanwhile covers waits that come after it.
local function slice(deadline: integer?, handles: {Handle}): integer?
  local most = POLL_NS
  if exits_seen(handles) then most = if reaping.adopting == true then REAP_NS else -1 end end
  if deadline == nil then return most end
  local remaining = deadline - now()
  if remaining <= 0 then return nil end
  if most < 0 then return math.min(remaining, Poll.MOST_NS) end
  return math.min(most, remaining)
end

local function target(self: Handle): integer
  return if self.process_group then -self.pid else self.pid end
end

--- Returns the earlier of `deadline` (nil for none) and the child's own deadline, which applies only while the child
--- is unsettled.
local function sooner(deadline: integer?, self: Handle): integer?
  local own = self._deadline
  if own == nil or self._status ~= nil or (deadline ~= nil and deadline <= own) then
    return deadline
  end
  return own
end

--- Returns whether the child's own deadline has passed while it is unsettled. A wait that sees this ends the child.
local function overdue(self: Handle): boolean
  local deadline = self._deadline
  return deadline ~= nil and self._status == nil and now() >= deadline
end

--- In an adopting process, reaps every exited child. It stores an owned pid's status for its handle and discards
--- adopted orphans. A process that does not adopt reaps only by pid, handle by handle, and never touches a child it
--- does not own.
local function collect()
  if reaping.adopting ~= true then return end
  while true do
    local status, _ = raw.waitpid(-1, true)
    if status == nil or status.pid == 0 then return end
    if owned[status.pid] == true then reaped[status.pid] = status end
  end
end

--- Closes the handle's exit watch, once it has no more to say.
local function unwatch(self: Handle)
  local watch = self._exit_fd
  if watch >= 0 then
    self._exit_fd = -1
    -- Another task may be waiting on it, for this child among others.
    Poll.closing(watch)
    local _, _ = sys.close(watch)
  end
end

--- Files a status with its handle.
local function claim(self: Handle, status: raw_process.ChildStatus): raw_process.ChildStatus
  self._status = status
  reaped[self.pid] = nil
  owned[self.pid] = nil
  unwatch(self)
  return status
end

--- Forward declaration for watching a child's relay, called by [`exited`] below.
local record Relays
end

--- Returns the child's exit status once it has exited, waiting for it if `block` is true. Returns nil and nil while
--- the child runs, or nil and a [`Failure`] if its status cannot be queried.
local function exited(self: Handle, block?: boolean): raw_process.ChildStatus?, Failure?
  local _status = self._status
  if _status then return _status, nil end
  collect()
  local kept = reaped[self.pid]
  if kept ~= nil then return claim(self, kept), nil end
  local status, trouble = raw.waitpid(self.pid, block ~= true)
  if not status then
    -- A pid that cannot be waited for (ECHILD: reaped past this module)
    -- has a watch readable for good, which would end every wait at once.
    unwatch(self)
    return nil, Failure.of_words(trouble)
  end
  if status.pid == 0 and self._exit_fd >= 0 then
    -- A readable watch means the exit is underway. On Linux a pidfd becomes readable only once the child is a zombie,
    -- so the check above already found it. On Darwin, XNU posts NOTE_EXIT in proc_exit before marking the process a
    -- zombie, so the watch can become readable just before waitpid can reap it. Blocking here waits only for the rest
    -- of that exit instead of spinning, so a [`try_wait`] after the watch fires reports the exit.
    local polled, _ = look_now({ self._exit_fd }, { sys.POLLIN }, 0)
    if polled ~= nil and ((polled[1] or 0) & sys.POLLIN) ~= 0 then
      local waited, wait_trouble = raw.waitpid(self.pid, false)
      if waited == nil then
        unwatch(self)
        return nil, Failure.of_words(wait_trouble)
      end
      status = waited
    end
  end
  if status.pid == 0 then
    -- Still running: only now does a dead relay end the child, so a child that exited on its own is not reported as
    -- ended by its relay.
    if self._relay ~= nil then Relays.lost(self) end
    return nil, nil
  end
  return claim(self, status), nil
end

local function close_fd(fd: integer?)
  if fd ~= nil then
    Poll.closing(fd)
    local _, _ = sys.close(fd)
  end
end

--- Appends one chunk to a stream, dropping its oldest bytes past the
--- limit. Chunks are joined only when the kept size doubles, so a long
--- stream costs amortized linear time.
local function keep(self: Handle, stream: Pipe, data: string)
  local sink = stream.sink
  if sink ~= nil then
    if not sink:add(data) then stream.truncated = true end
    return
  end
  if stream.streamed then
    stream.tail = stream.tail + 1
    stream.queue[stream.tail] = data
    stream.size = stream.size + #data
    return
  end
  stream.chunks[#stream.chunks + 1] = data
  stream.size = stream.size + #data
  if stream.size > 2 * self._limit then
    local whole = table.concat(stream.chunks)
    stream.chunks = { whole:sub(-self._limit) }
    stream.size = self._limit
    stream.truncated = true
  end
end

local function text_of(self: Handle, stream: Pipe): string
  local whole = table.concat(stream.chunks)
  -- The Result holds the text now; the chunks would keep a second copy alive as long as the handle.
  stream.chunks = {}
  if #whole > self._limit then
    stream.truncated = true
    return whole:sub(-self._limit)
  end
  return whole
end

local function end_stream(stream: Pipe)
  local fd = stream.fd
  if fd ~= nil then
    close_fd(fd)
    stream.fd = nil
    local sink = stream.sink
    if sink ~= nil and not sink:close() then stream.truncated = true end
  end
end

--- Keep a source failure apart from a Reader's sticky cancellation:
--- another operation can discover it while that Reader stays cancelled.
local function fail_stream(stream: Pipe, trouble: string)
  if stream.streamed and stream.failure == nil then stream.failure = trouble end
  end_stream(stream)
end

local function end_input(self: Handle)
  close_fd(self._input_fd)
  self._input_fd = nil
end

--- Returns whether a wait here goes through [`Poll.run`]. That holds in a task that can yield and is not being
--- killed. It is false in a finalizer (such as a handle's [`__gc`]) and in a killed task's `<close>` handler, where
--- Poll.ready and Clock.sleep block the thread and a shield would raise.
local function through_run(): boolean
  local parks = Waits.parks
  return parks ~= nil and parks()
end

--- The role of a descriptor that [`pump`] waits on.
local enum Kind
  --- A captured or streamed output, to read.
  "output"
  --- The bytes of `input`, to write.
  "input"
  --- Room in the stdin stream for its waiting writer.
  "feed"
  --- The child's exit, which the caller reaps.
  "exit"
  --- A signal a guard caught, to drain.
  "wake"
end

--- One descriptor a [`pump`] waits on.
local record Entry
  fd: integer
  events: integer
  --- The child it belongs to; nil for a "wake".
  owner?: Handle
  kind: Kind
  --- The output an "output" reads.
  output?: Pipe
end

--- What a [`pump`] does about an [`Entry`] of one kind.
local record Service
  --- Returns whether the entry still refers to its original descriptor. In a run, another task may have closed it
  --- meanwhile ([`Poll.closing`]) and reused the descriptor number for another file.
  live: function(Entry): boolean
  --- Services it, once its descriptor has an event.
  ready: function(Entry)
  --- Gives up on an entry when the wait reports a bad descriptor. Ends it instead of spinning on it.
  broken: function(Entry, string)
end

local function nothing(_: Entry, _trouble?: string) end

local services: {Kind:Service} = {
  output = {
    live = function(e: Entry): boolean return assert(e.output).fd == e.fd end,
    ready = function(e: Entry)
      local stream, owner = assert(e.output), assert(e.owner)
      -- A streamed output takes no more than its limit leaves room for.
      local want = CHUNK
      if stream.streamed and owner._limit - stream.size < want then
        want = owner._limit - stream.size
      end
      -- Another task's pump filled it since this one began to wait; a read of no bytes would look like its end.
      if want <= 0 then return end
      -- `live` held the entry to an open descriptor.
      local fd = stream.fd
      if fd == nil then return end
      local data, trouble, errno = sys.read(fd, want)
      if data == nil then
        if errno ~= sys.EAGAIN and errno ~= sys.EINTR then fail_stream(stream, trouble) end
      elseif data == "" then
        end_stream(stream)
      else
        keep(owner, stream, data)
        -- Every pump of a child watches all its streams. Another task reading a streamed output may be waiting on
        -- this descriptor for the bytes this read took. Wake it to find them queued, because the descriptor will not
        -- wake it again.
        -- One that waits for the child learns so when what is held for a volume's file is due.
        if stream.streamed or stream.sink ~= nil then Poll.answer(fd, sys.POLLIN) end
      end
    end,
    broken = function(e: Entry, trouble: string) fail_stream(assert(e.output), trouble) end,
  },
  input = {
    live = function(e: Entry): boolean return assert(e.owner)._input_fd == e.fd end,
    ready = function(e: Entry)
      local h = assert(e.owner)
      local offset, input = assert(h._input_at), assert(h._input)
      local written, _, errno = sys.write(assert(h._input_fd), input, offset + 1, CHUNK)
      if written ~= nil then
        local at = offset + written
        h._input_at = at
        if at >= #input then end_input(h) end
      elseif errno ~= sys.EAGAIN and errno ~= sys.EINTR then
        -- EPIPE included: a child that stopped reading has said so.
        end_input(h)
      end
    end,
    broken = function(e: Entry, _trouble: string) end_input(assert(e.owner)) end,
  },
  feed = {
    live = function(e: Entry): boolean return assert(e.owner)._feed_fd == e.fd end,
    ready = nothing,
    broken = nothing,
  },
  exit = {
    live = function(e: Entry): boolean return assert(e.owner)._exit_fd == e.fd end,
    ready = nothing,
    broken = nothing,
  },
  wake = {
    live = function(e: Entry): boolean return raw.child_signal_fd() == e.fd end,
    ready = function(e: Entry) Innermost.drain_wake(e.fd) end,
    broken = nothing,
  },
}

--- Returns the entries that a [`pump`] of `handles` waits on: each handle's open outputs (skipping any streamed
--- output holding `_limit` unread bytes), its pending input, and its exit until the child is reaped. When `feeding`
--- is given, also watches for room in that handle's stdin stream.
local function watching(handles: {Handle}, feeding?: Handle): mut {Entry}
  local entries: mut {Entry} = {}
  local feed_fd = if feeding ~= nil then feeding._feed_fd else nil end
  if feed_fd ~= nil then
    entries[1] = { fd = feed_fd, events = sys.POLLOUT, owner = feeding, kind = "feed" }
  end
  for _, h in ipairs(handles) do
    for _, stream in ipairs(h._streams or {}) do
      local stream_fd = stream.fd
      if stream_fd ~= nil and (not stream.streamed or stream.size < h._limit) then
        entries[#entries + 1] = { fd = stream_fd, events = sys.POLLIN, owner = h,
          kind = "output", output = stream }
      end
    end
    local _input_fd = h._input_fd
    if _input_fd ~= nil then
      entries[#entries + 1] = { fd = _input_fd, events = sys.POLLOUT, owner = h, kind = "input" }
    end
    if h._status == nil and h._exit_fd >= 0 then
      entries[#entries + 1] = { fd = h._exit_fd, events = sys.POLLIN, owner = h, kind = "exit" }
    end
    local relay = h._relay
    if relay ~= nil and relay._status == nil and relay._exit_fd >= 0 then
      entries[#entries + 1] = { fd = relay._exit_fd, events = sys.POLLIN, owner = relay, kind = "exit" }
    end
  end
  return entries
end

--- What a shielded [`Clock.sleep`] returned, which a shield hands back to
--- [`pump`] in a table.
local record Delayed
  mut cancelled?: Failure
end

--- What a shielded [`Poll.ready`] returned, as [`Delayed`] does.
local record Readied
  mut answers?: {integer}
  mut why?: Failure
end

--- Services `entries` once: waits up to `timeout_ns` (-1 for no limit) for any entry to become ready, then reads
--- available data and writes what fits. Returns whether anything moved, and any [`Failure`] that ended the wait early
--- (such as a cancel). A "feed" entry only ends the wait; its writer does the writing. With `signalled`, a signal
--- caught by an open guard also ends the wait and drains the guards' wake pipe so the caller can read the guard.
--- Writes what is held for a file of a volume once that is due, and waits no longer than until then.
---
--- In a [`Poll.run`] task, the wait yields to the run so other tasks can execute. Once the task is cancelled, a
--- `cancellable` pump returns false and a Failure of kind "cancelled" at once. Any other pump waits shielded from
--- cancellation ([`Poll.shielded`]), because the cleanup it serves (ending a child or emptying its pipes) must
--- finish.
local function pump(entries: mut {Entry}, timeout_ns: integer,
                    cancellable?: boolean, signalled?: boolean): boolean, Failure?
  for _, e in ipairs(entries) do
    local stream = e.output
    local sink = if stream ~= nil then stream.sink else nil end
    local due = if sink ~= nil then sink.due else nil end
    if stream ~= nil and sink ~= nil and due ~= nil then
      local left = due - now()
      if left <= 0 then
        if not sink:flush() then stream.truncated = true end
      elseif timeout_ns < 0 or left < timeout_ns then
        timeout_ns = left
      end
    end
  end
  -- Clock.sleep and Poll.ready yield through the run inside a task, and block the thread everywhere else (outside a
  -- run, or in a killed task's `<close>` handler). One call serves both; only a wait through the run needs shielding
  -- from cancellation.
  --
  -- A wait that never yields, such as one with a zero timeout, does not go through the run: it checks and returns.
  local in_run = timeout_ns ~= 0 and through_run()
  -- Drain the wake pipe only in a run wait or outside any task. A thread-blocking wait inside a task would consume
  -- the wake before the run could deliver it to a task waiting on `g:wait`.
  if signalled == true and Innermost.active() ~= nil and (in_run or not Poll.in_task()) then
    table.insert(entries, { fd = raw.child_signal_fd(), events = sys.POLLIN, kind = "wake" })
  end
  local fds: mut {integer} = {}
  local events: mut {integer} = {}
  for _, e in ipairs(entries) do
    fds[#fds + 1], events[#events + 1] = e.fd, e.events
  end
  if #fds == 0 then
    -- Nothing here could end a wait with no limit: it waits a slice.
    if timeout_ns < 0 then timeout_ns = POLL_NS end
    if timeout_ns == 0 then return false, nil end
    local waited: Delayed = {}
    local function pause()
      local _, why = Clock.sleep(timeout_ns)
      if why ~= nil then waited.cancelled = why end
    end
    if in_run and cancellable ~= true then Poll.shielded(pause) else pause() end
    return false, waited.cancelled
  end
  local revents: {integer}? = nil
  local trouble = ""
  if timeout_ns == 0 then
    local polled, why = sys.poll(fds, events, 0)
    if polled == nil then trouble = why else revents = polled end
  else
    local looked: Readied = {}
    local function look()
      local answers, why = Poll.ready(fds, events, if timeout_ns >= 0 then timeout_ns else nil end)
      looked.answers = answers
      if why ~= nil then looked.why = why end
    end
    if in_run and cancellable ~= true then Poll.shielded(look) else look() end
    local answers = looked.answers
    if answers == nil then
      local why = looked.why
      -- A wait that ran out of time found nothing: no stream moved.
      if why == nil or why.kind == "timeout" then return false, nil end
      -- Outside a run wait, the poll itself failed: mark every live stream broken with its message.
      if not in_run and why.kind ~= "cancelled" then
        trouble = why.message
      else
        return false, why
      end
    else
      revents = answers
    end
  end
  if revents == nil then
    for _, e in ipairs(entries) do
      local service = services[e.kind]!
      if service.live(e) then service.broken(e, trouble) end
    end
    return true, nil
  end
  local moved = false
  for i, happened in ipairs(revents) do
    local e = entries[i]!
    local service = services[e.kind]!
    if happened ~= 0 and service.live(e) then
      moved = true
      service.ready(e)
    end
  end
  return moved, nil
end

--- Services `handles` once, for at most `timeout_ns`. Returns the [`Failure`] that ended the wait early, if any.
local function serve(handles: {Handle}, timeout_ns: integer): Failure?
  local _, cancelled = pump(watching(handles), timeout_ns, true)
  return cancelled
end

--- Waits until the child's process group has no members left, collecting any orphans this process adopted from it
--- meanwhile. Returns false if the group did not empty before `until_ns`.
local function group_gone(self: Handle, until_ns: integer): boolean
  while true do
    local alive, _, errno = sys.kill(-self.pid, 0)
    if not alive and errno == sys.ESRCH then return true end
    if now() >= until_ns then return false end
    collect()
    local _, _ = pump(watching({ self }), POLL_NS)
  end
end

--- Removes the temporary directory that a policy's `tmp` created for the child. [`Fs.remove_tree`] walks by
--- descriptor and follows no links. That matters because a surviving descendant (one with the `fork` promise that
--- left its group) can swap a subdirectory for a link to a host directory during the walk; a walk by path would
--- delete through it.
-- Removal fails if the child made a directory unreadable (its `fattr` promise lets it chmod), or if a surviving
-- descendant keeps filling it. The Result reports this in `remains`.
local function remove_tmp(self: Handle): string
  local uncopy = self._uncopy
  self._uncopy = nil
  if uncopy ~= nil then
    local gone, trouble = uncopy()
    if not gone then return "child: the copy of the program was not removed: " .. trouble end
  end
  local dir = self._tmp
  if dir == nil then return "" end
  self._tmp = nil
  local above = self._tmp_above
  self._tmp_above = nil
  local removed, why = Hold.remove_tmp(dir, above)
  if not removed then
    return "child: the policy's tmp " .. dir .. " was not removed: " .. tostring(why)
  end
  return ""
end

--- Ends the child with SIGKILL, along with its group and cgroup if it has them.
local function kill_whole(self: Handle)
  local _, _ = sys.kill(target(self), sys.SIGKILL)
  local cgroup = self._cgroup
  if cgroup ~= nil then require("cosmic.child.cgroup").kill(cgroup) end
end

--- Ends every process left in the child's cgroup and removes the cgroup. Returns "" if there is no cgroup or once it
--- is removed, or the reason it remains.
local function end_cgroup(self: Handle): string
  local path = self._cgroup
  if path == nil then return "" end
  local Cgroups = require("cosmic.child.cgroup")
  Cgroups.kill(path)
  local until_ns = now() + KILLED_NS
  while true do
    local why = Cgroups.remove(path)
    if why == "" then
      -- Only now: this waits, and another task that settles the handle
      -- meanwhile must wait for the end as well.
      self._cgroup = nil
      return ""
    end
    if now() >= until_ns then return "child: the cgroup " .. path .. " was not removed: " .. why end
    collect()
    local _, _ = pump(watching({ self }), POLL_NS)
  end
end

--- Ends the child of `self` if its relay has died, sending SIGKILL once to the child and its group. The relay is the
--- child's only way out. [`exited`], which every check on a child goes through, calls this.
function Relays.lost(self: Handle)
  local relay = self._relay
  if relay == nil or self._relay_gone then return end
  local status, _ = exited(relay)
  if status == nil then return end
  self._relay_gone = true
  -- A wait on the program also watches the relay's exit ([`watching`]), so the program ends as soon as its relay dies
  -- while anything waits on it. Between waits, the program runs with no way out except the relay's port. This process
  -- holds that port until the program settles ([`end_relay`] closes the handover), so no other process can listen
  -- there in the meantime.
  local _, _ = sys.kill(target(self), sys.SIGKILL)
end

--- Ends the relay of `self` once its program is gone. Closing its standard input tells it to exit. If it still runs
--- after a second, it is ended.
local function end_relay(self: Handle)
  local relay = self._relay
  self._relay = nil
  if relay ~= nil then
    local feed = relay.stdin_stream
    if feed ~= nil then local _, _ = feed:close() end
    local _, _ = relay:wait(RELAY_STOP_NS)
    local _, _ = relay:close()
    local _handover = relay._handover
    if _handover ~= nil then _handover.close() end
  end
end

--- Ends what is left of the child, settles it and returns its Result. If the child is still running, this sends
--- SIGTERM to the child and its group, then SIGKILL after its grace period ([`Child.Options.grace_ns`]), and marks the
--- Result `timed_out`. Any group members left after the leader exits are ended the same way. Remaining pipe data is
--- then drained, and all of its own descriptors are closed. Returns nil and a Failure if the child cannot be
--- signalled or does not exit after SIGKILL. Group members still alive after SIGKILL, or a policy `tmp` that could
--- not be removed, are not failures. The Result reports them in `remains`.
---
--- In a task, waits run shielded so cancelling the task does not stop cleanup. In a `<close>` handler of a task being
--- killed, or in a finalizer, waits cannot yield. They block the thread in [`sys.poll`] instead so cleanup still
--- finishes.
local function end_child(self: Handle): (Result) | (nil, Failure)
  local _result = self._result
  if _result ~= nil then return _result end
  local status, trouble = exited(self)
  if trouble ~= nil then return nil, trouble end
  local timed_out, killed = status == nil, false
  if timed_out then
    local sent, kill_why, errno = sys.kill(target(self), sys.SIGTERM)
    -- ESRCH on an unreaped child means it is already exiting. Darwin returns ESRCH from the start of exit until the
    -- process becomes a zombie, before waitpid can reap it, so the wait below reaps it. A child reaped outside this
    -- module fails that wait with ECHILD instead.
    if not sent and errno ~= sys.ESRCH then
      -- The child may have exited between the last look and this signal.
      local gone, _ = exited(self)
      if gone == nil then return nil, Failure.of_errno(errno, kill_why) end
    end
    local deadline = now() + self._grace
    while true do
      local gone, gone_trouble = exited(self)
      if gone ~= nil then break end
      if gone_trouble ~= nil then return nil, gone_trouble end
      local left = slice(deadline, { self })
      if left ~= nil then
        local _, _ = pump(watching({ self }), left)
      elseif killed then
        return refuse("the child was not reaped after SIGKILL")
      else
        -- Only a child that ignored TERM gets here; the group's
        -- stragglers, if the leader honored it, are ended below.
        kill_whole(self)
        killed, deadline = true, now() + KILLED_NS
      end
    end
  end
  local cleared = true
  if self.process_group then
    local alive, _, errno = sys.kill(-self.pid, 0)
    cleared = not alive and errno == sys.ESRCH
    if not cleared and not killed then
      local _, _ = sys.kill(-self.pid, sys.SIGTERM)
      cleared = group_gone(self, now() + self._grace)
    end
    if not cleared then
      kill_whole(self)
      cleared = group_gone(self, now() + STRAYS_NS)
    end
  end
  local cgroup_trouble = end_cgroup(self)
  -- The program's way out is of no use once its group is gone.
  end_relay(self)
  local self__result = self._result
  -- Clearing the group yields in a task, so another task may settle this handle meanwhile. If it did, return its
  -- Result.
  if self__result ~= nil then return self__result end
  local final = assert(self._status)
  end_input(self)
  close_fd(self._feed_fd)
  self._feed_fd = nil
  local captured: mut {integer:string} = {}
  local truncated = false
  local streams = self._streams
  if streams then
    -- Drain anything still buffered in the pipes now. A writer that escaped the group can keep a pipe open, so stop
    -- at the first round that finds nothing rather than waiting for end of file. A streamed output stays open, no
    -- fuller than its limit. Its reader keeps reading from the pipe and ends it (see [`pipe_reader`]).
    while true do
      local moved, _ = pump(watching({ self }), 0)
      if not moved then break end
    end
    for _, stream in ipairs(streams) do
      if not stream.streamed then
        end_stream(stream)
        if stream.sink == nil then captured[stream.child_fd] = text_of(self, stream) end
        if stream.truncated then truncated = true end
      end
    end
  end
  local remains: mut {string} = {}
  if not cleared then
    remains[#remains + 1] = "child: process group " .. tostring(self.pid) .. " still has members after SIGKILL"
  end
  if cgroup_trouble ~= "" then remains[#remains + 1] = cgroup_trouble end
  local tmp_trouble = remove_tmp(self)
  if tmp_trouble ~= "" then remains[#remains + 1] = tmp_trouble end
  local trust = self._trust
  if trust ~= nil then
    self._trust = nil
    local removed, why = Fs.remove_tree(trust)
    if not removed then
      remains[#remains + 1] = "child: the certificates in " .. trust .. " were not removed: " .. tostring(why)
    end
  end
  local r: Result = {
    code = if final.code >= 0 then final.code else nil end,
    signal = if final.signal >= 0 then final.signal else nil end,
    ok = final.code == 0 and not timed_out,
    timed_out = timed_out,
    stdout = if streams then captured[1] else nil end,
    stderr = if streams then captured[2] else nil end,
    captured = captured,
    truncated = truncated,
    remains = if #remains > 0 then table.concat(remains, "; ") else nil end,
    relay_died = if self._relay_gone then true else nil end,
  }
  self._result, self._closed = r, true
  return r
end

local closed_reader <const> = "the reader is closed"
local closed_writer <const> = "the writer is closed"
local EXITED <const> = "the child has exited"

--- Returns why a stream's wait must stop, beyond its own data: the open guard caught a signal, or checking the child
--- failed. Returns nil for neither.
local function interrupted(self: Handle): Failure?
  local active = Innermost.active()
  if active ~= nil then
    local cancelled = active:cancelled()
    if cancelled ~= 0 then return cancelled_by(cancelled) end
  end
  local _, trouble = exited(self)
  return trouble
end

--- One read or drain owns its queues even while a sink or pipe wait yields.
local class Consumption
  pipes: {Pipe}
  mut discard: boolean
  mut reason?: string

  function __close(self)
    for _, pipe in ipairs(self.pipes) do
      if self.discard then
        if pipe.failure == nil then pipe.failure = self.reason end
        end_stream(pipe)
        pipe.chunks, pipe.queue, pipe.head, pipe.tail, pipe.size = {}, {}, 1, 0, 0
      end
      pipe.consuming = false
    end
  end
end

local function consume(pipes: {Pipe}): Consumption
  for _, pipe in ipairs(pipes) do
    if pipe.consuming then error("child: output is already being consumed", 3) end
  end
  local owner: Consumption = { pipes = pipes, discard = false, reason = "child: output sink did not complete" }
  for _, pipe in ipairs(pipes) do
    pipe.consuming = true
  end
  return owner
end

--- Takes only the queued prefix requested, shared by Reader and drain.
local function take_chunk(pipe: Pipe, want: integer): string
  local chunk = pipe.queue[pipe.head]!
  if #chunk <= want then
    pipe.queue[pipe.head] = nil
    pipe.head = pipe.head + 1
    pipe.size = pipe.size - #chunk
    return chunk
  end
  pipe.queue[pipe.head] = chunk:sub(want + 1)
  pipe.size = pipe.size - want
  return chunk:sub(1, want)
end

-- A handle, a streamed pipe's Reader, and its Writer are each a single table with state in fields and methods shared
-- on the class table, with no per-instance closures. Each Reader or Writer is its own class ([`PipeReader`],
-- [`FeedWriter`]) implementing its interface. See the note in cosmic/stream.tl for why Teal limits how this is
-- written.

local function waiting_read(self: PipeReader, max_bytes?: integer): (string | false) | (nil, Failure)
  local child, pipe = self.child, self.pipe
  local _ownership <close> = self.owner
  pipe.consuming = true
  while pipe.size == 0 do
    local failure = pipe.failure
    if failure ~= nil then
      local failed = Failure.of_words(failure)
      self.failed = failed
      return nil, failed
    end
    if pipe.fd == nil then return false end
    local why = interrupted(child)
    if why ~= nil then
      self.failed = why
      return nil, why
    end
    if child._status ~= nil then
      -- The child is gone, so everything it wrote is already in the pipe. If a round finds nothing ready, only an
      -- escaped descendant holds the pipe open, and this read does not wait for it.
      local _, _ = pump(watching({ child }), 0)
      if pipe.size == 0 and pipe.fd ~= nil then
        pipe.reader_closed = true
        end_stream(pipe)
      end
    elseif overdue(child) then
      -- Ended as a wait would end it; its pipe is read on from there.
      local ended, trouble = end_child(child)
      if ended == nil and child._status == nil then
        self.failed = trouble
        return nil, trouble
      end
    else
      local left = slice(sooner(nil, child), { child })
      if left ~= nil then
        local _, cancelled = pump(watching({ child }), left, true, true)
        -- Not kept as `failed`: the task's end, not the stream's.
        if cancelled ~= nil then return nil, cancelled end
      end
    end
  end
  return take_chunk(pipe, max_bytes or CHUNK)
end

--- The Reader of a child's streamed output: it takes what `pump` queued,
--- pumping every stream of the child while it waits.
local class PipeReader is Stream.Reader
  child: Handle
  pipe: Pipe
  mut closed: boolean
  --- The failure that ended a wait the child could not continue, or nil until one occurs. Every later read returns
  --- it.
  mut failed?: Failure
  --- Holds the pipe while a read waits; one per Reader, so a read costs no
  --- allocation.
  owner: Consumption

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if max_bytes ~= nil and max_bytes < 1 then
      error("child: read's max_bytes must be positive", 2)
    end
    local pipe = self.pipe
    if pipe.consuming then error("child: output is already being consumed", 2) end
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    if self.closed then return refuse(closed_reader) end
    if pipe.size ~= 0 then return take_chunk(pipe, max_bytes or CHUNK) end
    return waiting_read(self, max_bytes)
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    local pipe = self.pipe
    pipe.reader_closed = true
    -- The child's next write to it fails, as it would into `head`.
    end_stream(pipe)
    pipe.chunks, pipe.queue, pipe.head, pipe.tail, pipe.size = {}, {}, 1, 0, 0
    return true
  end
end

--- Returns the Reader for `self`'s streamed output at `index`.
local function pipe_reader(self: Handle, index: integer): Stream.Reader
  local pipe = assert(assert(self._streams)[index], "child: no stream at that index")
  local owner: Consumption = { pipes = { pipe }, discard = false, reason = nil }
  local r: PipeReader = { child = self, pipe = pipe, closed = false, failed = nil, owner = owner, skip = nil }
  return r
end

--- Tracks one write to a child's stdin at a time for its Writer. If a write raises or its task is killed after
--- writing part of the data, the stream ends, just as after a partial write failure.
local class FeedTurn
  into: Stream.FdWriter
  mut busy: boolean
  --- What `into` had written when the write in progress began, or once it
  --- was written whole.
  mut before: integer
  --- The failure from a partial write. No later write is allowed after a partial write.
  mut failed?: Failure

  function __close(self)
    self.busy = false
    if self.failed == nil and self.into:written() > self.before then
      self.failed = Failure.new("child: a write to stdin was ended part way")
    end
  end
end

--- The Writer for a child's stdin stream, built on [`Stream.to_fd`] over the pipe. While waiting for pipe space, it
--- pumps the child's outputs so a child blocked on output does not stall the write.
local class FeedWriter is Stream.Writer
  child: Handle
  --- The pipe's descriptor when this Writer was created, used to detect if the handle has closed it.
  fd: integer
  mut closed: boolean
  --- Created after the Writer, because its wait-for-room callback reads `closed`.
  mut turn?: FeedTurn

  function write(self, data: string): (true) | (nil, Failure)
    local turn = assert(self.turn)
    if turn.busy then error("child: stdin is already being written", 2) end
    if self.closed then return refuse(closed_writer) end
    -- Only a settled child's stdin is closed from under its writer.
    if self.child._feed_fd ~= self.fd then return refuse(EXITED) end
    local failed = turn.failed
    if failed ~= nil then return nil, failed end
    turn.busy, turn.before = true, turn.into:written()
    local _turn <close> = turn
    local ok, why = turn.into:write(data)
    if not ok then
      if turn.into:written() > turn.before then turn.failed = why end
      return nil, why
    end
    turn.before = turn.into:written()
    return true
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    local child, fd = self.child, self.fd
    if child._feed_fd == nil then return true end
    child._feed_fd = nil
    Poll.closing(fd)
    local ok, trouble, errno = sys.close(fd)
    if not ok then return nil, Failure.of_errno(errno, trouble) end
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return self:close()
  end
end

local function feed_writer(self: Handle, fd: integer): Stream.Writer
  local w: FeedWriter = { child = self, fd = fd, closed = false, turn = nil }
  -- A closure, because [`Stream.FdOptions.wait`] is called without a Writer.
  local function room(_fd: integer, _events: integer, _left: integer?): (true) | (nil, Failure)
    local why = interrupted(self)
    if why == nil and overdue(self) then
      local _, trouble = end_child(self)
      why = trouble
    end
    if why ~= nil then return nil, why end
    if self._status ~= nil then return refuse(EXITED) end
    local left = slice(sooner(nil, self), { self })
    if left ~= nil then
      local _, cancelled = pump(watching({ self }, self), left, true, true)
      if cancelled ~= nil then return nil, cancelled end
    end
    -- Another task may have closed the descriptor meanwhile, through this writer's close or a settle, and its number
    -- may now belong to another file.
    if self._feed_fd ~= fd then return refuse(if w.closed then closed_writer else EXITED end) end
    return true
  end
  local into = Stream.to_fd(fd, { nonblocking = true, wait = room })
  w.turn = { into = into, busy = false, before = 0, failed = nil }
  return w
end

--- Closes every streamed output a settle left open for its reader,
--- which then reads what is queued and ends.
local function end_streamed(self: Handle)
  local _streams = self._streams
  if not _streams then return end
  for _, stream in ipairs(_streams) do
    if stream.streamed then end_stream(stream) end
  end
end

--- Calls [`end_child`] safely so a raise during cleanup (such as a failed allocation or wait) leaves no process
--- behind. On a raise, this sends SIGKILL to the child and its group, then reaps the child while holding the thread
--- so it does not yield through what raised. A later `close` or collection settles the Result, and the failure is
--- returned as the reason.
local function end_or_kill(self: Handle): (Result) | (nil, Failure)
  local ok, r, why = pcall(function(): Result?, Failure?
    local ended, trouble = end_child(self)
    return ended, trouble
  end)
  if ok then
    if r ~= nil then return r end
    return nil, why or Failure.new("child: the child could not be ended")
  end
  kill_whole(self)
  for _ = 1, 100 do
    local status, _ = exited(self)
    if status ~= nil then break end
    local _, _ = sys.nanosleep(POLL_NS)
  end
  return nil, Failure.new(tostring(r))
end

local function drain(self: Handle, opts: DrainOptions): DrainResult
  if type(opts) ~= "table" or math.type(opts.timeout_ns) ~= "integer" or
      math.type(opts.max_bytes) ~= "integer" or opts.max_bytes < 1 then
    error("child: drain requires integer timeout_ns and positive max_bytes", 3)
  end
  Poll.checked_ns(opts.timeout_ns, "child", "timeout_ns", 3)
  local timeout_ns, max_bytes = opts.timeout_ns, opts.max_bytes
  local pipes: mut {Pipe} = {}
  local sinks: mut {Stream.Writer} = {}
  local stdout, stderr = false, false
  for _, pipe in ipairs(self._streams or {}) do
    if pipe.streamed then
      local sink = if pipe.child_fd == 1 then opts.stdout else opts.stderr end
      if sink == nil then error("child: drain requires a sink for each streamed output", 3) end
      if pipe.child_fd == 1 then stdout = true else stderr = true end
      pipes[#pipes + 1], sinks[#sinks + 1] = pipe, sink
    end
  end
  if #pipes == 0 or (opts.stdout ~= nil and not stdout) or (opts.stderr ~= nil and not stderr) then
    error("child: drain sinks must name streamed outputs", 3)
  end
  local owner <close> = consume(pipes)
  local bytes = 0
  local guard = Innermost.active()
  local stamp: mut {integer} = {}
  local deadline = now() + timeout_ns
  local function result(kind: DrainKind, reason?: string): DrainResult
    return { kind = kind, bytes = bytes, reason = reason or "" }
  end
  local function control(): DrainResult?
    if self._explicit_close then return result("failed", "child: the handle is closed") end
    for _, pipe in ipairs(pipes) do
      if pipe.reader_closed then return result("failed", "child: " .. closed_reader) end
    end
    if guard ~= nil then
      if guard.state.closed then return result("failed", "child: the guard is closed") end
      local signal = guard:cancelled()
      if (stamp[1] == nil and guard.state.fresh ~= 0) or (stamp[1] ~= nil and guard.state.read ~= stamp[1]) then
        return result("interrupted", cancelled_by(signal).message)
      end
      if stamp[1] == nil then stamp[1] = guard.state.read end
    end
    return nil
  end
  local function complete(): DrainResult?
    local eof = true
    for _, pipe in ipairs(pipes) do
      local failure = pipe.failure
      if pipe.size == 0 and failure ~= nil then return result("failed", failure) end
      if pipe.fd ~= nil or pipe.size ~= 0 then eof = false end
    end
    if eof then return result("eof") end
    if bytes == max_bytes then return result("limit") end
    return nil
  end
  local stopped = control() or complete()
  if stopped ~= nil then return stopped end
  if timeout_ns == 0 then
    local _, _ = pump(watching({ self }), 0, true, guard ~= nil)
  end
  while true do
    stopped = control() or complete()
    if stopped ~= nil then return stopped end
    if timeout_ns ~= 0 and now() >= deadline then return result("timeout") end
    local moved = false
    local first = self._drain_next
    for offset = 0, #pipes - 1 do
      local index = (first + offset - 1) % #pipes + 1
      stopped = control() or complete()
      if stopped ~= nil then return stopped end
      if timeout_ns ~= 0 and now() >= deadline then return result("timeout") end
      local pipe = pipes[index]!
      if pipe.size ~= 0 then
        local chunk = take_chunk(pipe, math.min(CHUNK, max_bytes - bytes))
        bytes = bytes + #chunk
        self._drain_next = index % #pipes + 1
        owner.discard = true
        local ok, why = sinks[index]!:write(chunk)
        if not ok then
          local text = tostring(why)
          owner.reason = text
          return result("failed", text)
        end
        owner.discard = false
        moved = true
      end
    end
    stopped = control() or complete()
    if stopped ~= nil then return stopped end
    if timeout_ns == 0 then return result("timeout") end
    if not moved then
      local _, why = exited(self)
      if why ~= nil then return result("failed", why.message) end
      local left = slice(deadline, { self })
      if left == nil then return result("timeout") end
      local _, cancelled = pump(watching({ self }), left, true, guard ~= nil)
      stopped = control()
      if stopped ~= nil then return stopped end
      if cancelled ~= nil then return result("failed", cancelled.message) end
    end
  end
end

--- An explicit close ends a drain even while group cleanup is waiting.
local function closing_outputs(self: Handle)
  self._explicit_close = true
  for _, pipe in ipairs(self._streams or {}) do
    local fd = pipe.fd
    if pipe.streamed and fd ~= nil then Poll.closing(fd) end
  end
end

--- A child this module started and owns until it settles; see [`Child.start`]. A `<close>` variable holding it ends
--- the child, as `close` does, but reports no trouble. A handle dropped unclosed is ended when it is collected.
local class Handle
  --- The child's process id.
  pid: integer
  --- Whether the child leads a process group of its own that this
  --- handle owns ([`Child.Options.process_group`]).
  process_group: boolean
  --- Readers of stdout and stderr, when configured as "stream". Each reads until the child's end of the pipe closes,
  --- or until the child has exited and nothing more is waiting. A descendant that escaped the group and still holds
  --- the pipe cannot block a read. A wait leaves them open to read on. Calling `close` ends them once what is queued
  --- is read. While the innermost open guard has caught a signal, a read or write fails with "child: cancelled by
  --- signal N", as a wait does. A read or write that waits past the child's [`Child.Options.timeout_ns`] ends the child as
  --- an expired `wait` does. A read then returns what is left, and a write fails. A read or raw poll failure is
  --- returned after any bytes already queued, and remains the reader's failure on later reads.
  mut stdout_stream: Stream.Reader?
  --- See `stdout_stream`.
  mut stderr_stream: Stream.Reader?
  --- A Writer to stdin when configured as "stream", using [`Stream.to_fd`] over the pipe. Each write goes out whole,
  --- and no write succeeds after a partial write fails. Calling `close` (or `abort`) closes the child's stdin so the
  --- child reads end of file. A write fails once the child closes its stdin, once it exits with nothing else holding
  --- stdin open, or after a wait. A write waits as long as needed for the child to read it. If the child stops
  --- reading until its streamed stdout is read, and stdout sits unread at `capture_limit`, the write waits forever.
  --- Read the outputs while writing input, or set a timeout on the child.
  mut stdin_stream: Stream.Writer?
  --- Under a Landlock policy, maps each grant name that resolved elsewhere when opened (through a link, `..`, or a
  --- doubled slash) to the path the grant's rule applies to. This records the exact resolution that made the rule.
  --- Empty if every grant resolved to its given name. Nil when no grants apply (no policy, `nest`, or macOS).
  resolved: {string:string}?
  mut _feed_fd: integer?
  --- A descriptor that becomes readable once the child exits (`exit_watch`), until its status is claimed. Uses -1
  --- when absent so assigning it does not add a new table field, which could fail to allocate while holding the
  --- descriptor.
  mut _exit_fd: integer
  mut _result?: Result
  mut _status?: raw_process.ChildStatus
  mut _closed: boolean
  mut _explicit_close: boolean
  mut _drain_next: integer
  mut _streams?: {Pipe}
  mut _input_fd: integer?
  mut _input?: string
  mut _input_at?: integer
  _limit: integer
  --- When the child's own `timeout_ns` passes, on the monotonic clock;
  --- nil for none ([`Child.Options.timeout_ns`]).
  mut _deadline: integer?
  --- How long SIGTERM is given before SIGKILL ([`Child.Options.grace_ns`]).
  _grace: integer
  --- The temporary directory a policy's `tmp` made for the child, removed
  --- once the child is settled; nil for none.
  mut _tmp: string?
  --- What removes the copy of the child's program, which lies in a volume; nil for none.
  mut _uncopy: (function(): (true) | (nil, string))?
  --- The descriptor [`Hold.remove_tmp`] takes with it, or nil.
  mut _tmp_above: integer?
  --- The directory of the certificates the program is to trust, removed once
  --- the child is settled ([`internal.cosmic.relay_start`]'s `secured`); nil
  --- for none.
  mut _trust: string?
  --- The directory of the cgroup the child was started in, ended and removed once the child settles; nil for none.
  mut _cgroup: string?
  --- The network relay child that serves a policy's `connect`, or nil if none or once ended. Settling closes the
  --- relay's standard input and ends it if it still runs.
  mut _relay?: Handle
  --- Whether the relay died while the child ran, ending the child because its relay was gone.
  mut _relay_gone: boolean
  --- The handover passed by the relay's starter on a relay's own handle, closed with the handle; nil for any other
  --- handle.
  mut _handover?: RelayConfig.Handover
  --- The Seatbelt profile and parameters the child started under on macOS, or nil if no profile applies.
  mut _seatbelt?: raw_process.Seatbelt

  --- Waits for the child to exit and returns its Result. If `timeout_ns` or the child's [`Child.Options.timeout_ns`]
  --- expires first, a running child and its group are ended with SIGTERM, a grace period, then SIGKILL, and the
  --- Result sets `timed_out`. By contrast, [`Child.wait_any`]'s timeout leaves every child running. While a
  --- [`Signal.guard`] is open, a caught SIGHUP, SIGINT or SIGTERM ends the wait, timed or not. A running child is
  --- ended, and `wait` returns nil and a [`Failure`] of kind "cancelled" ("child: cancelled by signal N"). The guard
  --- keeps the signal, and a later wait returns the ended child's Result. In a cancelled [`Poll.run`] task, `wait`
  --- returns nil and a Failure of kind "cancelled", and leaves the child running. A `timeout_ns` below 0 or past
  --- [`Poll.MOST_NS`] raises.
  function wait(self, timeout_ns?: integer): (Result) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "child", "timeout_ns", 2)
    local _result = self._result
    if _result then return _result end
    if timeout_ns == nil and self._deadline == nil and Innermost.active() == nil and not self._streams and
        not self._input_fd and self._relay == nil and not through_run() then
      local status, trouble = exited(self, true)
      if status == nil then
        return nil, trouble or Failure.new("child: the wait for the child's exit found none")
      end
      return end_child(self)
    end
    local deadline = sooner(Clock.deadline(timeout_ns), self)
    -- Services the child's pipes until it exits, `deadline` passes (nil)
    -- or the wait cannot go on: a signal the innermost open guard
    -- caught, a task cancelled, a child that cannot be asked about.
    local why: Failure? = nil
    while true do
      local status, trouble = exited(self)
      if status ~= nil then return end_child(self) end
      why = trouble
      if why ~= nil then break end
      local active = Innermost.active()
      if active ~= nil and active:cancelled() ~= 0 then
        why = cancelled_by(active:cancelled())
        break
      end
      local left = slice(deadline, { self })
      if left == nil then break end
      local _, stopped = pump(watching({ self }), left, true, true)
      if stopped ~= nil then
        why = stopped
        break
      end
    end
    local active = Innermost.active()
    local cancelled = if active ~= nil then active:cancelled() else 0 end
    if cancelled ~= 0 then
      -- A wait the guard's signal ended leaves no child running. The
      -- signal may have landed after the deadline, so say so here.
      local stopped = why or cancelled_by(cancelled)
      local ended, ended_trouble = end_child(self)
      if ended == nil then
        -- `stopped` names the module already.
        return nil, Failure.cancelled(stopped.message .. "; " .. (ended_trouble.message:gsub("^child: ", "")))
      end
      return nil, stopped
    end
    if why ~= nil then return nil, why end
    return end_child(self)
  end

  --- Fairly copies streamed outputs to borrowed Writers within both required
  --- bounds. EOF requires closed pipes, including escaped writers. A previous
  --- guard cancellation may be bypassed only after its signal was taken; a
  --- fresh signal interrupts without being consumed. Ordinary Reader failures
  --- remain sticky. No process is ended, reaped to completion, or timed out,
  --- past the child's own [`Child.Options.timeout_ns`] or not.
  --- Concurrent reads/drains raise. Sink failure may have written a prefix;
  --- it ends the selected read ends, and the caller still owns child cleanup.
  --- The deadline bounds pipe waits, not arbitrary code in a Writer. A zero
  --- timeout pumps once without waiting and writes at most one chunk per pipe.
  function drain(self, opts: DrainOptions): DrainResult
    return drain(self, opts)
  end

  --- Checks whether the child has exited without waiting, servicing its captured and streamed outputs and input.
  --- `finished` is false while the child runs, and true with `result` once it exits and its group clears, as `wait`
  --- returns. If the child's [`Child.Options.timeout_ns`] has passed, a running child is ended as in an expired `wait`,
  --- waiting for it to exit; `finished` is true and its Result has `timed_out`. Returns nil and a [`Failure`] if
  --- settling the child fails.
  function try_wait(self): (TryWait) | (nil, Failure)
    local _result = self._result
    if _result then return { finished = true, result = _result } end
    local _, _ = pump(watching({ self }), 0)
    local status, trouble = exited(self)
    if status == nil then
      if trouble ~= nil then return nil, trouble end
      if not overdue(self) then return { finished = false } end
    end
    local r, settle_trouble = end_child(self)
    if r == nil then return nil, settle_trouble end
    return { finished = true, result = r }
  end

  --- Sends `signal` (SIGTERM by default) to the child, or to its whole
  --- group when `process_group` is true. It does not wait. Nil and a
  --- [`Failure`] when the child has been reaped already or the signal
  --- cannot be sent.
  function stop(self, signal?: integer): (true) | (nil, Failure)
    if self._closed then return nil, Failure.new("child: process already reaped") end
    local ok, trouble, errno = sys.kill(target(self), signal or sys.SIGTERM)
    if not ok then return nil, Failure.of_errno(errno, trouble) end
    return true
  end

  --- Ends the child if it is still running, as an expired `wait` does, reaps it, and closes its stdin stream. Also
  --- ends its streamed outputs so their readers read what is queued and stop. Closing a settled handle only ends the
  --- streamed outputs. Returns nil and a [`Failure`] if the child cannot be ended. Anything settling could not clear
  --- is recorded on the Result's `remains`.
  function close(self): (true) | (nil, Failure)
    closing_outputs(self)
    if not self._closed then
      local r, trouble = end_child(self)
      if r == nil then return nil, trouble end
    end
    end_streamed(self)
    return true
  end

  function __close(self)
    closing_outputs(self)
    if not self._closed then local _, _ = end_or_kill(self) end
    end_streamed(self)
  end

  --- Ends a child whose handle was dropped unclosed, when the handle is collected.
  function __gc(self)
    closing_outputs(self)
    if not self._closed then local _, _ = end_or_kill(self) end
    end_streamed(self)
  end
end

local record ChildHandle
  type Reaping = Reaping
  type Result = Result
  type TryWait = TryWait
  type Pipe = Pipe
  type DrainOptions = DrainOptions
  type DrainKind = DrainKind
  type DrainResult = DrainResult
  POLL_NS: integer
  TERM_GRACE_NS: integer
  STRAYS_NS: integer
  cancelled_by: function(signal: integer): Failure
  owned: mut {integer:boolean}
  reaping: Reaping
  now: function(): integer
  slice: function(deadline: integer?, handles: {Handle}): integer?
  target: function(self: Handle): integer
  sooner: function(deadline: integer?, self: Handle): integer?
  overdue: function(self: Handle): boolean
  collect: function()
  exited: function(self: Handle, block?: boolean): raw_process.ChildStatus?, Failure?
  end_input: function(self: Handle)
  through_run: function(): boolean
  serve: function(handles: {Handle}, timeout_ns: integer): Failure?
  kill_whole: function(self: Handle)
  end_child: function(self: Handle): (Result) | (nil, Failure)
  pipe_reader: function(self: Handle, index: integer): Stream.Reader
  feed_writer: function(self: Handle, fd: integer): Stream.Writer
  end_or_kill: function(self: Handle): (Result) | (nil, Failure)
  type Handle = Handle
end

ChildHandle.POLL_NS = POLL_NS
ChildHandle.TERM_GRACE_NS = TERM_GRACE_NS
ChildHandle.STRAYS_NS = STRAYS_NS
ChildHandle.cancelled_by = cancelled_by
ChildHandle.owned = owned
ChildHandle.reaping = reaping
ChildHandle.now = now
ChildHandle.slice = slice
ChildHandle.target = target
ChildHandle.sooner = sooner
ChildHandle.overdue = overdue
ChildHandle.collect = collect
ChildHandle.exited = exited
ChildHandle.end_input = end_input
ChildHandle.through_run = through_run
ChildHandle.serve = serve
ChildHandle.kill_whole = kill_whole
ChildHandle.end_child = end_child
ChildHandle.pipe_reader = pipe_reader
ChildHandle.feed_writer = feed_writer
ChildHandle.end_or_kill = end_or_kill

--- A handle for `pid`, owning it until it settles.
function ChildHandle.make_handle(pid: integer, process_group: boolean, limit: integer,
                                 deadline: integer?, grace: integer, resolved?: {string:string}): Handle
  local h: Handle = {
    pid = pid, process_group = process_group, _closed = false, _exit_fd = -1, _limit = limit,
    _explicit_close = false, _drain_next = 1, _deadline = deadline, _grace = grace, _relay_gone = false,
    stdout_stream = nil, stderr_stream = nil, stdin_stream = nil, _feed_fd = nil, _result = nil, _status = nil,
    _streams = nil, _input_fd = nil, _input = nil, _input_at = nil, _tmp = nil, _uncopy = nil, _tmp_above = nil, _trust = nil, _cgroup = nil, _relay = nil, _handover = nil,
    _seatbelt = nil, resolved = resolved,
  }
  -- Owned only once the handle is made, with its finalizer, so the finalizer covers the child from then.
  owned[pid] = true
  return h
end

return ChildHandle
