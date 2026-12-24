--- A held program's standard streams, this process's own, relayed where the program may not be handed them as they
--- are ([`Child.start`] refuses them):
---
--- * A terminal goes through the pty relay ([`TermRelay.run`]): the program gets a pty of its own, never the
---   caller's terminal, whose input it could push into. This holds for every policy.
--- * A regular file open for appending (`>> log`) goes through a pipe, which this process copies to the file while it
---   waits on the program: the program could empty the file, or clear O_APPEND and overwrite it. This holds for every
---   policy.
--- * Under a policy that promises "nest", so does a regular file open for reading or writing alone (`> out.txt`,
---   `< in.txt`): with Landlock given up, the program could reopen the file through /proc/self/fd for what it was not
---   opened for.
--- * A pipe goes through one of the program's own on Linux, under every policy: a program that runs as the pipe's maker
---   could open its other end through /proc/self/fd, to take what others write to it or to write to its readers. So
---   the program's input is read ahead of it: what it leaves unread, the pipe's next reader does not get.
--- * Standard output and standard error that are the same file or pipe (`>> log 2>&1`) share one pipe, which keeps
---   their order.
--- * A device, any other file and a socket are the program's as they are. A directory is refused,
---   as [`Child.start`] refuses it, and so is, under "nest", a socket that can still reach a new address (any but a
---   unix stream or seqpacket one that is connected or listening), a device open one way (but /dev/null and its
---   like), and any descriptor opened with O_PATH. Descriptors above 2 are handed only as the start's `fds` names them.
---
--- The copy needs no other process, so any program can run one, a `cosmic build` one included. Once the program has
--- ended, its outputs are copied until every holder of the pipe's other end has closed it: a descendant that left the
--- program's process group, holding its output, keeps the run from returning until the run's `timeout_ns` is over. Its
--- input is copied no further.
---
--- The program writes to a pipe, which no limit of its own on a file's size holds: the copy stops where the policy's
--- `limits.file_bytes` would have stopped it. A pipe keeps a write of up to 4,096 bytes whole among those of other
--- processes, and may split a longer one, which a file open for appending takes whole.
---
--- SIGHUP, SIGINT and SIGTERM sent to this process are passed on to the program, which decides what they mean (a session
--- stops a tool, and goes on); a second one ends it. Under a guard of the caller's the first ends the program, and is
--- left to that guard, unless the caller asks that it is passed on. The run ends with the program, and returns its [`Child.Result`].
---
---     local HeldRun = require("cosmic.sandbox.held_run")
---     local policy: Sandbox.Policy = { isolate = { "file" }, grants = { { profile = "system" }, { calls = "nest" } } }
---     local result = assert(HeldRun.run({ "/bin/echo", "hi" }, { policy = policy, timeout_ns = Child.FOREVER }))
---     print(result.code) -- 0
--- @public

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Sandbox = require("cosmic.sandbox")
local Signal = require("cosmic.signal")
local TermRelay = require("cosmic.sandbox.term_relay")
local Turn = require("internal.cosmic.turn")
local sys = require("cosmic.sys")
local process = require("internal.cosmic.process")

local record HeldRun
  --- How a run takes the signals that a guard of its caller's catches ([`HeldRun.run`]).
  record Signals
    --- The guard; with none, the run opens one of its own.
    caller?: Signal.Guard
    --- Whether a signal that comes as the program runs is passed on to it, rather than ending it, with no terminal too.
    passes?: boolean
  end
end

--- The longest a run with no terminal goes without a look for its program's end and a signal to pass on. It looks more
--- often at first, and once the program has closed an output, as it does when it ends.
local POLL_MS <const> = 20

local names, _ = sys.uname()
local LINUX <const> = names ~= nil and names.sysname == "Linux"

--- Whether this process's descriptor `fd` is a regular file that a held child may not be handed ([`Child.start`]
--- refuses it): one open for appending, which the child could empty or overwrite, or, where it promises nest, one
--- opened for less than reading and writing, which it could open again for more through /proc/self/fd. Or whether it
--- is a pipe, whose other end the child could open there. That is Linux's: elsewhere a name in /dev/fd is the same end.
--- TODO: relay a socket that [`Child.start`] refuses a nest child too, once a run is started with one as a standard
--- stream (an inetd's, say): a socket can be opened no second time, and a wait on it
--- would hold up the rest of the run.
local function copied(fd: integer, nests: boolean): boolean
  local st, _ = sys.fstat(fd)
  if st ~= nil and st.kind == "fifo" then return LINUX end
  if st == nil or st.kind ~= "file" then return false end
  local found, _ = sys.fd_status(fd)
  local flags = found or 0
  return ((flags & sys.O_APPEND) ~= 0 and (flags & 3) ~= 0) or (nests and (flags & 3) ~= 2)
end

--- Whether [`HeldRun.run`] relays one of this process's standard streams to a program held to `policy`, rather than
--- hand it over.
function HeldRun.relays(policy: Sandbox.Policy): boolean
  local nests = Sandbox.nests(policy)
  for number = 0, 2 do
    if sys.isatty(number) or copied(number, nests) then return true end
  end
  return false
end

--- The most bytes moved at a time, and the most one copy moves in a turn before the loop goes on.
local CHUNK <const> = 65536
local MOST_TURN <const> = 16 * CHUNK

--- The most bytes a pipe takes in one piece, and without waiting where it is ready to be written: PIPE_BUF, a page.
local PIPE_ROOM <const> = 4096

--- One standard stream the program may not hold, copied through a pipe of its own: `ours` is this process's end of it,
--- non-blocking, and `stream` the stream (0, 1 or 2), or this process's own opening of it (`opened`). Standard input
--- is read from the stream and written to the pipe (`inward`); an output is read from the pipe and written to the
--- stream. `pending` is what was read last, and `sent` how many of its bytes are written. A copy whose pipe or stream
--- is done is closed (`open` false).
local record Copy
  inward: boolean
  ours: integer
  stream: integer
  --- The size its file is written to at most, or nil for no limit.
  most?: integer
  --- The number of the standard stream it copies.
  number: integer
  --- Whether the stream is a pipe, which may have to be waited for, as a regular file never has.
  piped: boolean
  --- Whether `stream` is a non-blocking opening of this process's own.
  opened: boolean
  mut pending: string
  mut sent: integer
  mut open: boolean
  --- Why the file took no more of an output, or nil.
  mut lost?: string
end

--- This process's own opening of the pipe that is its standard stream `number`, for the way it is open, non-blocking:
--- the flag belongs to an opening, and the one this process was given is shared with whoever gave it. Nil where the
--- pipe is another user's, or has no other end left.
local function opening(number: integer): integer?
  local found, _ = sys.fd_status(number)
  local mode = if number == 0 then sys.O_RDONLY else sys.O_WRONLY end
  if found == nil or ((found & 3) ~= mode and (found & 3) ~= sys.O_RDWR) then return nil end
  local fd, _ = sys.open("/proc/self/fd/" .. tostring(number), mode | sys.O_NONBLOCK)
  return fd
end

--- Closes `copy`'s end of its pipe: the program reads the end of its input, or a write to an output fails.
local function close_copy(copy: Copy)
  if not copy.open then return end
  copy.open = false
  copy.pending = ""
  local _, _ = sys.close(copy.ours)
  if copy.opened then local _, _ = sys.close(copy.stream) end
end

--- How many more bytes the regular file `fd` takes before it is `most` long: the kernel's rule for RLIMIT_FSIZE, which
--- counts from the file's end where it is open for appending, and from its offset otherwise.
local function room(fd: integer, most: integer): integer
  local found, _ = sys.fd_status(fd)
  if ((found or 0) & sys.O_APPEND) ~= 0 then
    local st, _ = sys.fstat(fd)
    return if st ~= nil then most - st.size else 0 end
  end
  local at, _ = sys.lseek(fd, 0, sys.SEEK_CUR)
  return if at ~= nil then most - at else 0 end
end

--- Whether `copy`'s stream has what `event` asks of it, so that what follows does not wait.
--- TODO: a pipe that this process could not open again ([`opening`]) still waits where another process takes the room
--- or the bytes between this and the call, and holds up the run's limit and signals; have a write or read in C that
--- does not wait on one call (RWF_NOWAIT).
local function is_ready(copy: Copy, event: integer): boolean
  if not copy.piped or copy.opened then return true end
  local found, _ = sys.poll({ copy.stream }, { event }, 0)
  return found ~= nil and (found[1] or 0) ~= 0
end

--- Reads what `copy` copies next: whether there is some. At its end the copy is closed, and the program reads the end
--- of its input.
local function fill(copy: Copy): boolean
  if copy.inward and not is_ready(copy, sys.POLLIN) then return false end
  while true do
    local data, _, errno = sys.read(if copy.inward then copy.stream else copy.ours end, CHUNK)
    if data ~= nil and data ~= "" then
      copy.pending, copy.sent = data, 0
      return true
    elseif data == nil and errno == sys.EAGAIN then
      return false
    elseif data ~= nil or errno ~= sys.EINTR then
      close_copy(copy)
      return false
    end
  end
end

--- What an output's next write is of `copy.pending`, and where in it that begins: to a pipe a part that it keeps whole
--- among the writes of other processes, of whole lines where there are any, and to a file no more than its limit
--- leaves, which may be nothing.
local function piece(copy: Copy): string, integer
  local data, at = copy.pending, copy.sent + 1
  local most = copy.most
  if copy.piped then
    local part = data:sub(at, at + PIPE_ROOM - 1)
    if at + #part > #data then return part, 1 end
    local tail = part:reverse():find("\n", 1, true)
    return if tail ~= nil and tail > 1 then part:sub(1, #part - tail + 1) else part end, 1
  elseif most ~= nil then
    return data:sub(at, copy.sent + math.max(0, room(copy.stream, most))), 1
  end
  return data, at
end

--- Writes what `copy` holds: whether all of it went. Where the program has closed its input, or a stream takes no
--- more, the copy is closed: the program's next write fails, as it would on the stream. What a file did not take is
--- the run's result's to say; a pipe that nobody reads is the end a program expects.
local function drain(copy: Copy): boolean
  local to = if copy.inward then copy.ours else copy.stream end
  while copy.sent < #copy.pending do
    local data, at = copy.pending, copy.sent + 1
    if not copy.inward then
      if not is_ready(copy, sys.POLLOUT) then return false end
      data, at = piece(copy)
      if data == "" then
        copy.lost = "the file is at the policy's limits.file_bytes, " .. tostring(copy.most)
        close_copy(copy)
        return false
      end
    end
    local count, why, errno = sys.write(to, data, at)
    if count ~= nil then
      copy.sent = copy.sent + count
    elseif errno == sys.EAGAIN then
      return false
    elseif errno ~= sys.EINTR then
      if not copy.inward and errno ~= sys.EPIPE then copy.lost = why end
      close_copy(copy)
      return false
    end
  end
  copy.pending = ""
  return true
end

--- Moves what `copy` can without waiting, about [`MOST_TURN`] bytes at most.
local function step(copy: Copy)
  local moved = 0
  while copy.open and moved < MOST_TURN do
    if copy.pending == "" and not fill(copy) then return end
    local size = #copy.pending - copy.sent
    if not drain(copy) then return end
    moved = moved + size
  end
end

--- What `copy` waits for: its descriptor and the poll events, or -1 and 0 once it is done. A regular file is never
--- waited for.
local function wants(copy: Copy): integer, integer
  if not copy.open then return -1, 0 end
  if copy.pending == "" then
    if not copy.inward then return copy.ours, sys.POLLIN end
    if copy.piped then return copy.stream, sys.POLLIN end
    return copy.ours, sys.POLLOUT
  end
  return if copy.inward then copy.ours else copy.stream end, sys.POLLOUT
end

--- The plumbing of a run: what its program is given for each standard stream, the copies through a pipe of each it
--- may not hold, and the program's ends of those pipes, which this process keeps until the program has started (on a
--- terminal, until it has ended).
local class Plumbing
  streams: mut {integer: integer}
  copies: mut {Copy}
  mut kept: mut {integer}
  --- The pipe of the relay's decision lines, or none ([`notes_pipe`]).
  mut notes: mut {integer}
  --- Whether the copying was cut off at the run's limit with output that a pipe did not take.
  mut stuck: boolean

  function __close(self)
    for _, list in ipairs({ self.kept, self.notes }) do
      for _, fd in ipairs(list) do
        local _, _ = sys.close(fd)
      end
    end
    self.kept, self.notes = {}, {}
    for _, copy in ipairs(self.copies) do
      close_copy(copy)
    end
  end
end

--- Closes the program's ends this process kept: an output's pipe ends once the program and what it left behind have
--- closed theirs.
local function release(plumbing: Plumbing)
  for _, fd in ipairs(plumbing.kept) do
    local _, _ = sys.close(fd)
  end
  plumbing.kept = {}
end

--- How long a run whose time is over, or that a signal ended, still copies its output.
local GRACE_NS <const> = Clock.seconds(1)

--- Until when a run that began at `began` with `timeout_ns` copies what its program, now ended, has written: the run's
--- own limit, and [`GRACE_NS`] at least, or nil for no limit. `late` is a run that its limit or a signal ended.
local function copied_until(began: integer, timeout_ns: integer, late: boolean): integer?
  local least = Clock.monotonic_ns() + GRACE_NS
  if late then return least end
  if timeout_ns == Child.FOREVER then return nil end
  return math.max(began + timeout_ns, least)
end

--- Ends `plumbing` once the program has ended: its input is copied no further, and each output is copied to its
--- pipe's end, or until `limit`, whoever still holds the pipe. Where this task is cancelled, or `signalled` says that
--- a signal came, the copies end there, and the Failure says so. What a pipe holds at such an end is still copied, as far as
--- it goes in one turn.
local function unplumb(plumbing: Plumbing, limit?: integer, signalled?: function(): boolean): Failure?
  release(plumbing)
  for _, copy in ipairs(plumbing.copies) do
    if copy.inward then close_copy(copy) end
  end
  while true do
    local fds: mut {integer} = {}
    local events: mut {integer} = {}
    local open: mut {Copy} = {}
    for _, copy in ipairs(plumbing.copies) do
      local fd, wanted = wants(copy)
      if wanted ~= 0 then
        fds[#fds + 1], events[#events + 1], open[#open + 1] = fd, wanted, copy
      end
    end
    if #open == 0 then return nil end
    local left = if limit ~= nil then Clock.ceil(limit - Clock.monotonic_ns(), Clock.ms(1)) else nil end
    local over = left ~= nil and left <= 0
    local cut: Failure? = nil
    if signalled ~= nil then
      if signalled() then cut = Failure.cancelled("held run: cancelled by a signal") end
      left = math.min(left or POLL_MS, POLL_MS)
    end
    if not over and cut == nil then
      local ready, why = Turn.wait(fds, events, left)
      if ready ~= nil then
        for number, copy in ipairs(open) do
          if (ready[number] or 0) ~= 0 then step(copy) end
        end
        continue
      end
      if why.kind == "cancelled" then cut = why end
    end
    for _, copy in ipairs(open) do
      step(copy)
      if over and copy.open and copy.pending ~= "" then plumbing.stuck = true end
      close_copy(copy)
    end
    return cut
  end
end

--- Whether standard output and standard error are the same file or pipe, which one pipe then keeps in order.
local function one_output(): boolean
  local out, _ = sys.fstat(1)
  local err, _ = sys.fstat(2)
  return out ~= nil and err ~= nil and out.dev == err.dev and out.ino == err.ino
end

--- The plumbing of a run under `policy`: each of this process's standard streams that is a file or pipe its program may
--- not hold ([`copied`]) goes through a pipe this process copies; the rest, terminals among them, are the program's as
--- they are. Nil and why where a pipe cannot be made.
local function plumbed(policy?: Sandbox.Policy): Plumbing?, string
  local plumbing: Plumbing = { streams = {}, copies = {}, kept = {}, notes = {}, stuck = false }
  local most = if policy ~= nil and policy.limits ~= nil then policy.limits.file_bytes else nil end
  if policy == nil or not HeldRun.relays(policy) then return plumbing, "" end
  local nests = Sandbox.nests(policy)
  -- A write to a pipe that nobody reads any more fails with EPIPE rather than ending this process.
  local ignored, ignore_why = process.ignore_sigpipe()
  if not ignored then return nil, ignore_why end
  for number = 0, 2 do
    local out = plumbing.streams[1]
    if number == 2 and out ~= nil and one_output() then
      plumbing.streams[2] = out
    elseif copied(number, nests) then
      local inward = number == 0
      local ends, why = sys.pipe()
      if ends == nil then
        plumbing:__close()
        return nil, "a pipe for standard stream " .. tostring(number) .. ": " .. why
      end
      local ours = if inward then ends.writer else ends.reader end
      local theirs = if inward then ends.reader else ends.writer end
      local st, _ = sys.fstat(number)
      local piped = st ~= nil and st.kind == "fifo"
      local own = if piped then opening(number) else nil end
      local copy: Copy = { inward = inward, ours = ours, stream = own or number, number = number, piped = piped,
        opened = own ~= nil, most = most, pending = "", sent = 0, open = true }
      plumbing.copies[#plumbing.copies + 1] = copy
      plumbing.kept[#plumbing.kept + 1] = theirs
      plumbing.streams[number] = theirs
      local unblocked, unblock_why = sys.set_nonblocking(ours, true)
      if not unblocked then
        plumbing:__close()
        return nil, "a pipe for standard stream " .. tostring(number) .. ": " .. unblock_why
      end
    end
  end
  return plumbing, ""
end

--- `result`, with which output's file did not take all that the program wrote, and why, where one did not.
--- A run whose output still waited for its reader at its limit has timed out, though its program had ended.
local function with_loss(plumbing: Plumbing, result: Child.Result): Child.Result
  if plumbing.stuck then return { ...result, timed_out = true } end
  for _, copy in ipairs(plumbing.copies) do
    local lost = copy.lost
    if lost ~= nil then
      local name = if copy.number == 1 then "standard output" else "standard error" end
      return { ...result, lost_output = name .. ": " .. lost }
    end
  end
  return result
end

--- The two ends of the pipe the relay's decision lines go through, its read end non-blocking, which [`TermRelay.run`]
--- reads.
local function notes_pipe(): mut {integer}?, string
  local ends, why = sys.pipe()
  if ends == nil then return nil, why end
  local unblocked, unblock_why = sys.set_nonblocking(ends.reader, true)
  if not unblocked then
    local _, _ = sys.close(ends.reader)
    local _, _ = sys.close(ends.writer)
    return nil, unblock_why
  end
  return { ends.reader, ends.writer }, ""
end

--- `argv` started with `start` ([`Child.Options`]) and waited on, with this process's standard streams relayed where
--- they may not be handed as they are (see the module's doc): its [`Child.Result`], or nil and why where it could not
--- start (the message begins "held run: start") or its wait failed ("held run: wait"). `start` names no standard
--- stream, which are this process's own.
---
--- In a task of [`Poll.run`] the other tasks go on meanwhile, and a policy's `connect` may go through `start`'s
--- `tailnet` or `routes`, which a task of this process serves; anywhere else such a start is refused, and this call
--- holds the thread. Cancelling the task ends the child, and gives a Failure of kind "cancelled".
---
--- Where a stream is a terminal and the network relay's decision lines go to this process's standard error
--- (`relay_log = "inherit"`), which then is one too, they go through a pipe that [`TermRelay.run`] shows beside the
--- pty's output, not through the pty.
---
--- `questions` are put to the person at the terminal meanwhile ([`TermRelay.Questions`]), where standard input is
--- one: `start`'s `ask_connect` may wait for an answer.
---
--- With a `caller` of `by` ([`HeldRun.Signals`]), a guard of the caller's, a signal it has caught, before the start
--- included, ends the child, or the copying of its output once it has ended, gives a Failure of kind "cancelled", and
--- stays the guard's to tell. On a terminal, or with `passes`, that is so only of a signal from before the start or
--- after the program's end: one that comes as it runs is passed on, as with no guard, and `caller` has seen it too.
function HeldRun.run(argv: {string}, start: Child.Options, questions?: TermRelay.Questions,
                     by?: HeldRun.Signals): (Child.Result) | (nil, Failure)
  local caller = if by ~= nil then by.caller else nil end
  if start.stdin ~= nil or start.stdout ~= nil or start.stderr ~= nil or start.input ~= nil then
    return nil, Failure.new("held run: start: the program's standard streams are this process's, so its options name none")
  end
  local layered, policy_why = Child.policy_of(start)
  if layered == nil then return nil, Failure.within(policy_why, "held run: start") end
  local policy: Sandbox.Policy? = if layered ~= false then layered else nil end
  local terminal = sys.isatty(0) or sys.isatty(1) or sys.isatty(2)
  -- The relay's decision lines, where they would go to a terminal the relay may not hold.
  local notes: mut {integer}? = nil
  if terminal and start.relay_log == "inherit" and policy ~= nil and
      (#Sandbox.connects(policy) > 0 or start.ask_connect ~= nil) and sys.isatty(2) then
    local made, why = notes_pipe()
    if made == nil then return nil, Failure.new("held run: start: the relay's log: " .. why) end
    notes = made
  end
  local made_plumbing, plumb_why = plumbed(policy)
  if made_plumbing == nil then
    if notes ~= nil then
      for _, fd in ipairs(notes) do
        local _, _ = sys.close(fd)
      end
    end
    return nil, Failure.new("held run: start: " .. plumb_why)
  end
  -- Held to the end, however the run is left: a raise, or its task's kill.
  local plumbing <close>: Plumbing = made_plumbing
  if notes ~= nil then plumbing.notes = notes end
  local began = Clock.monotonic_ns()
  -- The relay is held too, so what standard error is copied through is its log.
  local errors = plumbing.streams[2]
  local options: Child.Options = { ...start,
    relay_log = if notes ~= nil then notes[2] elseif errors ~= nil and start.relay_log == "inherit" then errors
      else start.relay_log end,
    stdin = plumbing.streams[0], stdout = plumbing.streams[1], stderr = plumbing.streams[2] }
  if terminal then
    local watches: mut {TermRelay.Watch} = {}
    for _, copy in ipairs(plumbing.copies) do
      watches[#watches + 1] = { wants = function(): integer, integer return wants(copy) end,
        ready = function(_: integer) step(copy) end }
    end
    local result, trouble = TermRelay.run(argv, options, { input = 0, output = 1, error = 2, watches = watches,
      questions = questions, caller = caller,
      notes = if notes ~= nil then notes[1] else nil end })
    -- One passed on has ended the run, or will end this process: what is written is copied a little longer, no more.
    local passed = caller ~= nil and caller:cancelled() ~= 0
    local over = result == nil or result.timed_out == true or passed
    local cut = unplumb(plumbing, copied_until(began, start.timeout_ns, over),
      if caller ~= nil and not passed then function(): boolean return caller:cancelled() ~= 0 end else nil end)
    if result == nil then
      if trouble.kind == "cancelled" then return nil, trouble end
      return nil, Failure.new("held run: start: " .. tostring(trouble))
    end
    if cut ~= nil then return nil, cut end
    return with_loss(plumbing, result)
  end
  -- A process with no descriptor left for a guard runs without one.
  local guard: Signal.Guard? = nil
  if caller == nil or (by ~= nil and by.passes == true) then
    local opened, _ = Signal.guard()
    guard = opened
  end
  local _guard_held <close> = Defer.new(function()
    if guard ~= nil then local _, _ = guard:close() end
  end)
  -- One the caller's guard caught before this one opened is seen by it alone.
  if caller ~= nil and caller:cancelled() ~= 0 then
    return nil, Failure.cancelled("held run: cancelled by a signal")
  end
  --- Whether `caller` caught a signal that this run's own guard, where it has one, did not pass on.
  local function signalled(): boolean
    if caller == nil then return false end
    return caller:count() > (if guard ~= nil then guard:count() else 0 end)
  end
  local started, trouble = Child.start(argv, options)
  if started == nil then return nil, Failure.within(trouble, "held run: start") end
  local handle <close> = started
  -- The program has its ends: an output closed by its last holder now reads as ended here.
  release(plumbing)
  local pause = 1
  local result: Child.Result? = nil
  local why: Failure? = nil
  local signals = 0
  while true do
    local state, wait_trouble = handle:try_wait()
    if state == nil then
      why = wait_trouble
      local _, _ = handle:close()
      break
    end
    if state.finished and state.result ~= nil then
      result = state.result
      break
    end
    if signalled() then
      why = Failure.cancelled("held run: cancelled by a signal")
      local _, _ = handle:close()
      break
    end
    local taken = if guard ~= nil then guard:take() else 0 end
    if taken ~= 0 then
      -- The first is passed on, as a signal sent to the program itself; a second ends it, as TermRelay's does.
      signals = signals + 1
      if signals == 1 then
        local _, _ = handle:stop(taken)
      else
        local _, _ = handle:close()
      end
    end
    local fds: mut {integer} = {}
    local events: mut {integer} = {}
    for _, copy in ipairs(plumbing.copies) do
      local fd, wanted = wants(copy)
      fds[#fds + 1], events[#events + 1] = if wanted ~= 0 then fd else -1 end, wanted
    end
    local ready, turn_why = Turn.wait(fds, events, pause)
    pause = math.min(2 * pause, POLL_MS)
    if ready ~= nil then
      for number, copy in ipairs(plumbing.copies) do
        if (ready[number] or 0) ~= 0 then
          step(copy)
          if not copy.open then pause = 1 end
        end
      end
    elseif turn_why.kind == "cancelled" then
      why = turn_why
      local _, _ = handle:close()
      break
    end
  end
  if guard ~= nil then local _, _ = guard:release() end
  local late = result == nil or result.timed_out == true
  local cut = unplumb(plumbing, copied_until(began, start.timeout_ns, late), if late or caller == nil then nil else signalled end)
  if why ~= nil and why.kind == "cancelled" then return nil, why end
  if cut ~= nil then return nil, cut end
  if result == nil then
    return nil, if why ~= nil then Failure.within(why, "held run: wait") else Failure.new("held run: wait: no result") end
  end
  return with_loss(plumbing, result)
end

return HeldRun
