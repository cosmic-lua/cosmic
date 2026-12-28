--- Relays this process's standard streams to a held program when [`Child.start`] refuses to pass them directly:
---
--- * A terminal goes through the pty relay ([`TermRelay.run`]). The program gets its own pty, never the caller's
---   terminal, because it could push input into that one. This holds for every policy.
--- * A regular file open for appending (`>> log`) goes through a pipe that this process copies to the file while
---   waiting on the program. Passing the file directly would let the program empty it, or clear O_APPEND and
---   overwrite it. This holds for every policy.
--- * Under a policy that promises "nest", a regular file open for reading or writing alone (`> out.txt`, `< in.txt`)
---   also goes through a pipe. With Landlock given up, the program could reopen the file through /proc/self/fd for a
---   mode it was not opened for.
--- * On Linux, under every policy, a pipe goes through a pipe of the program's own. A program running as the pipe's
---   maker could otherwise open the other end through /proc/self/fd to take what others write to it or to write to
---   its readers. Because this process reads the program's input ahead of it, the pipe's next reader does not get
---   what the program leaves unread.
--- * Standard output and standard error that are the same file or pipe (`>> log 2>&1`) share one pipe, which keeps
---   their order.
--- * A device, any other file and a socket are passed to the program as they are. A directory is refused, as
---   [`Child.start`] refuses it. Under "nest", it also refuses a socket that can still reach a new address (any
---   except a connected or listening unix stream or seqpacket socket), a device opened one way (except /dev/null and
---   its like), and any descriptor opened with O_PATH. Descriptors above 2 are passed only as the start's `fds` lists
---   them.
---
--- Copying needs no other process, so any program can run a held program, including a `cosmic build` program. After
--- the program ends, this process stops copying its input, and keeps copying its outputs until every holder of the
--- pipe's other end closes it. A descendant that leaves the program's process group while holding an output keeps the
--- run from returning until `timeout_ns` expires.
---
--- The program writes to a pipe, which its own file-size limit does not cover, so the copy stops where the policy's
--- `limits.file_bytes` would have stopped the program. A pipe keeps writes of up to 4,096 bytes whole
--- among other processes' writes, and may split a longer write that a file open for appending takes whole.
---
--- SIGHUP, SIGINT and SIGTERM sent to this process are passed on to the program, which decides how to handle them
--- (for example, a session stops a tool and goes on). A second signal ends the program. Under a caller's guard, the
--- first signal ends the program and is left to that guard, unless the caller asks to pass it on. The run ends with
--- the program and returns its [`Child.Result`].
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
  --- How a run handles signals caught by a caller's guard ([`HeldRun.run`]).
  record Signals
    --- The caller's signal guard. If nil, the run opens its own.
    caller?: Signal.Guard
    --- Whether a signal received while the program runs is passed on to the program instead of ending it, even
    --- without a terminal.
    passes?: boolean
  end
end

--- The longest a run without a terminal waits before checking whether the program has ended or a signal is ready to
--- pass on. It checks more often at first, and after the program closes an output, as it does when it ends.
local POLL_MS <const> = 20

local names, _ = sys.uname()
local LINUX <const> = names ~= nil and names.sysname == "Linux"

--- Returns whether descriptor `fd` is a file or pipe that a held child may not inherit ([`Child.start`] refuses it).
--- This is true for a regular file open for appending, which the child could empty or overwrite. When `nests` is
--- true, it is also true for a regular file opened for less than reading and writing, which the child could reopen
--- with more access through /proc/self/fd. On Linux, it is also true for a pipe, whose other end the child could open
--- through /proc/self/fd; elsewhere a name in /dev/fd refers to the same end. TODO: relay a socket that
--- [`Child.start`] refuses a child that promises "nest" too, once a run starts with one as a standard stream (such
--- as from inetd).
--- A socket cannot be opened a second time, and waiting on it would hold up the rest of the run.
local function copied(fd: integer, nests: boolean): boolean
  local st, _ = sys.fstat(fd)
  if st ~= nil and st.kind == "fifo" then return LINUX end
  if st == nil or st.kind ~= "file" then return false end
  local found, _ = sys.fd_status(fd)
  local flags = found or 0
  return ((flags & sys.O_APPEND) ~= 0 and (flags & 3) ~= 0) or (nests and (flags & 3) ~= 2)
end

--- Returns whether [`HeldRun.run`] relays any of this process's standard streams to a program held to `policy`
--- instead of handing them over.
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

--- The most bytes a pipe takes in one piece, and without blocking when it is ready for writing: PIPE_BUF, one page.
local PIPE_ROOM <const> = 4096

--- One standard stream the program may not hold, copied through its own pipe. `ours` is this process's non-blocking
--- end of the pipe. `stream` is the stream (0, 1 or 2), or this process's own opening of it when `opened` is true.
--- Standard input is read from `stream` and written to the pipe (`inward`); an output is read from the pipe and
--- written to `stream`. `pending` holds the last read, and `sent` is how many of its bytes have been written. When
--- the pipe or stream is done, the copy is closed (`open` is false).
local record Copy
  inward: boolean
  ours: integer
  stream: integer
  --- The maximum size the file may be written to, or nil for no limit.
  most?: integer
  --- The number of the standard stream it copies.
  number: integer
  --- Whether the stream is a pipe, which may require waiting, unlike a regular file.
  piped: boolean
  --- Whether `stream` is this process's own non-blocking opening.
  opened: boolean
  mut pending: string
  mut sent: integer
  mut open: boolean
  --- Why the file stopped accepting output, or nil.
  mut lost?: string
end

--- Opens this process's own non-blocking descriptor for the pipe on standard stream `number`, matching how it is
--- open. The non-blocking flag belongs to the open file description, and the inherited one is shared with whoever
--- passed it. Returns nil if the pipe belongs to another user or has no other end left.
local function opening(number: integer): integer?
  local found, _ = sys.fd_status(number)
  local mode = if number == 0 then sys.O_RDONLY else sys.O_WRONLY end
  if found == nil or ((found & 3) ~= mode and (found & 3) ~= sys.O_RDWR) then return nil end
  local fd, _ = sys.open("/proc/self/fd/" .. tostring(number), mode | sys.O_NONBLOCK)
  return fd
end

--- Closes `copy`'s end of its pipe so the program reads the end of its input, or its next write to an output fails.
local function close_copy(copy: Copy)
  if not copy.open then return end
  copy.open = false
  copy.pending = ""
  local _, _ = sys.close(copy.ours)
  if copy.opened then local _, _ = sys.close(copy.stream) end
end

--- Returns how many more bytes regular file `fd` can accept before reaching `most` bytes. This matches the kernel's
--- RLIMIT_FSIZE rule: it counts from the file's end when open for appending, and from the current offset otherwise.
local function room(fd: integer, most: integer): integer
  local found, _ = sys.fd_status(fd)
  if ((found or 0) & sys.O_APPEND) ~= 0 then
    local st, _ = sys.fstat(fd)
    return if st ~= nil then most - st.size else 0 end
  end
  local at, _ = sys.lseek(fd, 0, sys.SEEK_CUR)
  return if at ~= nil then most - at else 0 end
end

--- Returns whether `copy`'s stream is ready for `event`, so the following call does not block. TODO: a pipe that this
--- process could not reopen ([`opening`]) still blocks if another process takes the room or the bytes between this
--- check and the call, holding up the run's limit and signals. Add a C read or write that does not block on one call
--- (RWF_NOWAIT).
local function is_ready(copy: Copy, event: integer): boolean
  if not copy.piped or copy.opened then return true end
  local found, _ = sys.poll({ copy.stream }, { event }, 0)
  return found ~= nil and (found[1] or 0) ~= 0
end

--- Reads the next chunk for `copy` and returns whether any bytes were read. At the end of the stream, closes `copy`
--- so the program reads the end of its input.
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

--- Returns the slice of `copy.pending` to write next to an output, and the offset where it begins. For a pipe,
--- returns a chunk small enough to stay atomic among other processes' writes, ending on a newline when possible. For
--- a file with a size limit, returns no more than the remaining room, which may be empty.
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

--- Writes the pending bytes in `copy` and returns whether all of them were written. If the program has closed its
--- input or the stream accepts no more data, closes `copy` so the program's next write fails as it would on the
--- stream. Bytes a file rejects are reported in the run's result; a pipe with no reader is the normal end a program
--- expects.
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

--- Returns the descriptor and poll events `copy` waits for, or -1 and 0 once it is done. A regular file is never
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

--- The plumbing for a run: the descriptors given to the program for each standard stream, the pipe copies for streams
--- it may not hold, and the program's ends of those pipes. This process keeps the program's ends open until the
--- program starts (or until it ends, on a terminal).
local class Plumbing
  streams: mut {integer: integer}
  copies: mut {Copy}
  mut kept: mut {integer}
  --- The pipe for the relay's decision lines, or empty ([`notes_pipe`]).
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

--- Closes the program's pipe ends that this process kept. An output pipe then reaches EOF once the program and
--- anything it left behind close their ends.
local function release(plumbing: Plumbing)
  for _, fd in ipairs(plumbing.kept) do
    local _, _ = sys.close(fd)
  end
  plumbing.kept = {}
end

--- How long a run keeps copying output after its timeout expires or a signal ends it.
local GRACE_NS <const> = Clock.seconds(1)

--- Returns the deadline until which a run that began at `began` with `timeout_ns` keeps copying output after its
--- program ends, or nil for no limit. Uses the run's own limit with at least [`GRACE_NS`] from now, or only
--- [`GRACE_NS`] when `late` is true (ended by its limit or a signal).
local function copied_until(began: integer, timeout_ns: integer, late: boolean): integer?
  local least = Clock.monotonic_ns() + GRACE_NS
  if late then return least end
  if timeout_ns == Child.FOREVER then return nil end
  return math.max(began + timeout_ns, least)
end

--- Finishes `plumbing` after the program ends. Stops copying input and drains each output until its pipe closes or
--- `limit` is reached, regardless of who still holds the pipe. If this task is cancelled or `signalled` returns true,
--- stops copying and returns a Failure explaining why. Any data already in a pipe at that point is still copied, up
--- to one turn.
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

--- Returns whether standard output and standard error refer to the same file or pipe, so one shared pipe can keep
--- their output in order.
local function one_output(): boolean
  local out, _ = sys.fstat(1)
  local err, _ = sys.fstat(2)
  return out ~= nil and err ~= nil and out.dev == err.dev and out.ino == err.ino
end

--- Creates the plumbing for a run under `policy`. Each standard stream that is a file or pipe the program may not
--- hold ([`copied`]) is routed through a pipe copied by this process; all other streams, including terminals, are
--- passed directly. Returns nil and an error message if a pipe cannot be created.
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

--- Returns `result` updated with any output loss recorded in `plumbing`, naming the output stream and why its file
--- stopped accepting data. Marks the run as timed out if output was still waiting for a reader at the limit, even
--- though the program had ended.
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

--- Creates a pipe for the relay's decision lines and returns its two ends, with the read end non-blocking for
--- [`TermRelay.run`].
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

--- Starts `argv` with `start` ([`Child.Options`]) and waits for it, relaying this process's standard streams where
--- they may not be handed over directly (see the module's doc). Returns its [`Child.Result`], or nil and a Failure if
--- it could not start (the message begins "held run: start") or waiting failed ("held run: wait"). `start` must not
--- set any standard stream, because the program uses this process's own.
---
--- Inside a [`Poll.run`] task, other tasks continue to run, and a policy's `connect` may go through `start`'s
--- `tailnet` or `routes` served by a task of this process. Anywhere else, such a start is refused and this call
--- blocks the thread. Cancelling the task ends the child and returns a Failure of kind "cancelled".
---
--- When a stream is a terminal and the network relay's decision lines go to this process's standard error
--- (`relay_log = "inherit"`), which is then a terminal too, they go through a pipe that [`TermRelay.run`] shows
--- beside the pty's output rather than through the pty.
---
--- When standard input is a terminal, `questions` are put to the person at the terminal while the program runs
--- ([`TermRelay.Questions`]), so `start`'s `ask_connect` may wait for an answer.
---
--- When `by` ([`HeldRun.Signals`]) supplies a `caller` guard, a signal caught by the guard (including before the
--- start) ends the child, or stops copying its output if it has already ended. The call returns a Failure of kind
--- "cancelled", and the signal remains recorded on the guard. On a terminal, or when `passes` is true, that applies
--- only to signals caught before the start or after the program ends. A signal that arrives while the program runs is
--- passed on, as with no guard, and `caller` records it too.
function HeldRun.run(argv: {string}, start: Child.Options, questions?: TermRelay.Questions,
                     by?: HeldRun.Signals): (Child.Result) | (nil, Failure)
  local caller = if by ~= nil then by.caller else nil end
  if start.stdin ~= nil or start.stdout ~= nil or start.stderr ~= nil or start.input ~= nil then
    return nil, Failure.new("held run: start: the program's standard streams are this process's, so options cannot set them")
  end
  local layered, policy_why = Child.policy_of(start)
  if layered == nil then return nil, Failure.within(policy_why, "held run: start") end
  local policy: Sandbox.Policy? = if layered ~= false then layered else nil end
  local terminal = sys.isatty(0) or sys.isatty(1) or sys.isatty(2)
  -- The relay's decision lines, where they would go to a terminal the relay may not hold.
  local notes: mut {integer}? = nil
  if terminal and start.relay_log == "inherit" and policy ~= nil and
      (Sandbox.relayed(policy) or start.ask_connect ~= nil) and sys.isatty(2) then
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
  -- Held until exit, however the run ends: a raise or a killed task.
  local plumbing <close>: Plumbing = made_plumbing
  if notes ~= nil then plumbing.notes = notes end
  local began = Clock.monotonic_ns()
  -- The relay is held too, so it logs to the pipe that copies standard error.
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
    -- A passed-on signal has ended the run or will end this process, so output is copied only a little longer.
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
  -- A signal that the caller's guard caught before this guard opened is seen only by the caller's guard.
  if caller ~= nil and caller:cancelled() ~= 0 then
    return nil, Failure.cancelled("held run: cancelled by a signal")
  end
  --- Returns whether `caller` caught a signal that this run's guard, if it has one, did not pass on.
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
      -- The first signal is passed on as if sent to the program itself. A second signal ends the program, as
      -- TermRelay's does.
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
