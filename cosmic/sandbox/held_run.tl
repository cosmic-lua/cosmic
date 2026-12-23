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
--- * Standard output and standard error that are the same file (`>> log 2>&1`) share one pipe, which keeps their order.
--- * A pipe, a device, any other file and a socket are the program's as they are. A directory is refused,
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
--- left to that guard. The run ends with the program, and returns its [`Child.Result`].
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
end

--- How often a run with no terminal looks for its program's end and a signal to pass on.
local POLL_MS <const> = 20

--- Whether this process's descriptor `fd` is a regular file that a held child may not be handed ([`Child.start`]
--- refuses it): one open for appending, which the child could empty or overwrite, or, where it promises nest, one
--- opened for less than reading and writing, which it could open again for more through /proc/self/fd.
--- TODO: relay a socket that [`Child.start`] refuses a nest child too, once a run is started with one as a standard
--- stream (an inetd's, say): the copy takes a stream that never waits, which a socket is not.
local function copied(fd: integer, nests: boolean): boolean
  local st, _ = sys.fstat(fd)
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

--- One standard stream the program may not hold, copied through a pipe: `ours` is this process's end of it,
--- non-blocking, and `stream` the stream (0, 1 or 2), a regular file, which never waits. Standard input is read from
--- the file and written to the pipe (`inward`); an output is read from the pipe and written to the file. `pending` is
--- what was read last, and `sent` how many of its bytes are written. A copy whose pipe or file is done is closed (`open` false).
local record Copy
  inward: boolean
  ours: integer
  stream: integer
  --- The size its file is written to at most, or nil for no limit.
  most?: integer
  mut pending: string
  mut sent: integer
  mut open: boolean
  --- Why the file took no more of an output, or nil.
  mut lost?: string
end

--- Closes `copy`'s end of its pipe: the program reads the end of its input, or a write to an output fails.
local function close_copy(copy: Copy)
  if not copy.open then return end
  copy.open = false
  copy.pending = ""
  local _, _ = sys.close(copy.ours)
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

--- Writes all of `data` to the regular file `fd`, which it makes no longer than `most`: why a write failed, or nil.
local function put(fd: integer, data: string, most?: integer): string?
  local at = 1
  if most ~= nil then
    local left = room(fd, most)
    if left < #data then
      local why = if left > 0 then put(fd, data:sub(1, left)) else nil end
      return why or ("the file is at the policy's limits.file_bytes, " .. tostring(most))
    end
  end
  while at <= #data do
    local count, why, errno = sys.write(fd, data, at)
    if count == nil then
      if errno ~= sys.EINTR then return why end
    else
      at = at + count
    end
  end
  return nil
end

--- Moves what `copy` can without waiting, at most [`MOST_TURN`] bytes.
local function step(copy: Copy)
  local moved = 0
  while copy.open and moved < MOST_TURN do
    if copy.inward then
      if copy.pending == "" then
        local data, _, errno = sys.read(copy.stream, CHUNK)
        if data == nil and errno == sys.EINTR then continue end
        -- The input's end, or a read that failed: the program reads the end of its input.
        if data == nil or data == "" then
          close_copy(copy)
          break
        end
        copy.pending = data
        copy.sent = 0
      end
      local count, _, errno = sys.write(copy.ours, copy.pending, copy.sent + 1)
      if count == nil then
        if errno == sys.EAGAIN then break end
        -- EPIPE: the program has closed its input, or ended.
        if errno ~= sys.EINTR then
          close_copy(copy)
          break
        end
      else
        moved = moved + count
        copy.sent = copy.sent + count
        if copy.sent < #copy.pending then break end
        copy.pending = ""
      end
    else
      local data, _, errno = sys.read(copy.ours, CHUNK)
      if data == nil then
        if errno == sys.EAGAIN then break end
        if errno ~= sys.EINTR then
          close_copy(copy)
          break
        end
      elseif data == "" then
        close_copy(copy)
        break
      else
        moved = moved + #data
        -- A file that takes no more: the program's next write fails, as it would on the file, and the run's result
        -- says what the writes before it could not.
        copy.lost = put(copy.stream, data, copy.most)
        if copy.lost ~= nil then
          close_copy(copy)
          break
        end
      end
    end
  end
end

--- What `copy` waits for: its descriptor and the poll events, or -1 and 0 once it is done.
local function wants(copy: Copy): integer, integer
  if not copy.open then return -1, 0 end
  return copy.ours, if copy.inward then sys.POLLOUT else sys.POLLIN end
end

--- The plumbing of a run: what its program is given for each standard stream, the copies through a pipe of each it
--- may not hold, and the program's ends of those pipes, which this process keeps until the program has ended.
local class Plumbing
  streams: mut {integer: integer}
  copies: mut {Copy}
  mut kept: mut {integer}
  --- The pipe of the relay's decision lines, or none ([`notes_pipe`]).
  mut notes: mut {integer}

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
--- pipe's end, or until `limit`, whoever still holds the pipe. Where this task is cancelled, or `caller` catches a
--- signal, the copies end there, and the Failure says so. What a pipe holds at such an end is still copied, as far as
--- it goes in one turn.
local function unplumb(plumbing: Plumbing, limit?: integer, caller?: Signal.Guard): Failure?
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
    if caller ~= nil then
      if caller:cancelled() ~= 0 then cut = Failure.cancelled("held run: cancelled by a signal") end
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
      close_copy(copy)
    end
    return cut
  end
end

--- Whether standard output and standard error are the same file, which one pipe then keeps in order.
local function one_output(): boolean
  local out, _ = sys.fstat(1)
  local err, _ = sys.fstat(2)
  return out ~= nil and err ~= nil and out.dev == err.dev and out.ino == err.ino
end

--- The plumbing of a run under `policy`: each of this process's standard streams that is a file its program may not
--- hold ([`copied`]) goes through a pipe this process copies; the rest, terminals among them, are the program's as
--- they are. Nil and why where a pipe cannot be made.
local function plumbed(policy?: Sandbox.Policy): Plumbing?, string
  local plumbing: Plumbing = { streams = {}, copies = {}, kept = {}, notes = {} }
  local most = if policy ~= nil and policy.limits ~= nil then policy.limits.file_bytes else nil end
  if policy == nil then return plumbing, "" end
  local nests = Sandbox.nests(policy)
  for number = 0, 2 do
    local out = plumbing.streams[1]
    if number == 2 and out ~= nil and one_output() then
      plumbing.streams[2] = out
    elseif copied(number, nests) then
      local inward = number == 0
      -- A write to a pipe whose program has gone fails with EPIPE rather than ending this process.
      if inward then
        local ignored, ignore_why = process.ignore_sigpipe()
        if not ignored then
          plumbing:__close()
          return nil, ignore_why
        end
      end
      local ends, why = sys.pipe()
      if ends == nil then
        plumbing:__close()
        return nil, "a pipe for standard stream " .. tostring(number) .. ": " .. why
      end
      local ours = if inward then ends.writer else ends.reader end
      local theirs = if inward then ends.reader else ends.writer end
      local copy: Copy = { inward = inward, ours = ours, stream = number, most = most, pending = "", sent = 0, open = true }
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
local function with_loss(plumbing: Plumbing, result: Child.Result): Child.Result
  for _, copy in ipairs(plumbing.copies) do
    local lost = copy.lost
    if lost ~= nil then
      local name = if copy.stream == 1 then "standard output" else "standard error" end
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
--- With `caller`, a guard of the caller's, a signal it has caught, before the start included, ends the child, or the
--- copying of its output once it has ended, gives a Failure of kind "cancelled", and stays the guard's to tell. It is
--- for a run with no terminal, whose relay passes each signal on.
function HeldRun.run(argv: {string}, start: Child.Options, questions?: TermRelay.Questions,
                     caller?: Signal.Guard): (Child.Result) | (nil, Failure)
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
      questions = questions,
      notes = if notes ~= nil then notes[1] else nil end })
    local cut = unplumb(plumbing, copied_until(began, start.timeout_ns, result == nil or result.timed_out == true))
    if result == nil then
      if trouble.kind == "cancelled" then return nil, trouble end
      return nil, Failure.new("held run: start: " .. tostring(trouble))
    end
    if cut ~= nil then return nil, cut end
    return with_loss(plumbing, result)
  end
  -- A process with no descriptor left for a guard runs without one.
  local guard: Signal.Guard? = nil
  if caller == nil then
    local opened, _ = Signal.guard()
    guard = opened
  end
  local _guard_held <close> = Defer.new(function()
    if guard ~= nil then local _, _ = guard:close() end
  end)
  local started, trouble = Child.start(argv, options)
  if started == nil then return nil, Failure.within(trouble, "held run: start") end
  local handle <close> = started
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
    if caller ~= nil and caller:cancelled() ~= 0 then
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
    local ready, turn_why = Turn.wait(fds, events, POLL_MS)
    if ready ~= nil then
      for number, copy in ipairs(plumbing.copies) do
        if (ready[number] or 0) ~= 0 then step(copy) end
      end
    elseif turn_why.kind == "cancelled" then
      why = turn_why
      local _, _ = handle:close()
      break
    end
  end
  if guard ~= nil then local _, _ = guard:release() end
  local late = result == nil or result.timed_out == true
  local cut = unplumb(plumbing, copied_until(began, start.timeout_ns, late), if late then nil else caller end)
  if why ~= nil and why.kind == "cancelled" then return nil, why end
  if cut ~= nil then return nil, cut end
  if result == nil then
    return nil, if why ~= nil then Failure.within(why, "held run: wait") else Failure.new("held run: wait: no result") end
  end
  return with_loss(plumbing, result)
end

return HeldRun
