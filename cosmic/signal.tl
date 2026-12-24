--- SIGHUP, SIGINT and SIGTERM held for this process while it supervises
--- children or serves connections, so it can end that work before it is
--- ended itself: [`Signal.guard`] opens a guard, which catches each of
--- these signals rather than acting on it until it closes, and then
--- delivers it again. [`Child.run`] holds one of its own, as [`Net.serve`] does; the
--- waits of [`cosmic.child`], [`cosmic.net`] and [`cosmic.http`] end once
--- the innermost open guard catches one. A signal the process ignores
--- stays ignored and is never caught: a non-interactive shell starts a
--- background job (`cmd &`) with SIGINT ignored, so `kill -INT` of one
--- does nothing; send SIGTERM, or start it with the signal restored.
--- [`Signal.watch`] counts a signal that ends nothing -- SIGWINCH,
--- SIGUSR1, SIGUSR2 -- and wakes a wait when it comes.
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Innermost = require("internal.cosmic.innermost_guard")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")

--- The raw process table, [`cosmic.child`]'s too, which holds this
--- process's signals.

local raw = require("internal.cosmic.process")

--- The open guards, the innermost last.
local open_guards: mut {Innermost.Held} = {}

--- The stamp of the latest signal a guard caught and then closed on
--- while another stayed open, 0 when none: the last guard to close
--- delivers it, where that guard opened after it and so never saw it.
local owed: integer = 0

--- Waits until `fd`, the pipe of a guard or of the watches, wakes, for `timeout_ns` at most. Where there are no
--- signals (a program in a web page) there is no pipe, and the time passes.
local function comes(fd: integer, timeout_ns?: integer): (true) | (nil, Failure)
  if fd >= 0 then return Poll.readable(fd, timeout_ns) end
  local ok, why = Clock.sleep(timeout_ns or Clock.seconds(3600))
  if ok == nil then return nil, why end
  if timeout_ns == nil then return true end
  return nil, Failure.timeout("signal")
end

--- Takes `stamp`, a stamp the core returned, as what `g` has read: a
--- stamp that moved since the last is a signal caught, for both what
--- `cancelled` and what `take` return.
local function noted(g: Guard, stamp: integer)
  if stamp ~= g.state.read then
    local signal = stamp % raw.SIGNAL_STAMP_UNIT
    g._signal = signal
    Innermost.note(g.state, signal, stamp)
  end
end

local function read_guard(self: Guard)
  if self.state.closed then return end
  noted(self, raw.child_signal_read(self == Innermost.active()))
end

--- Closes the guard in the core, once: the last open restores the
--- caller's dispositions. Returns "" or why they could not be
--- restored, kept for every later close or release to return again;
--- whether this was the last; and, for the last, the signal owed it.
local function restore_guard(self: Guard): string, boolean, integer
  Innermost.close(self.state)
  for i = #open_guards, 1, -1 do
    if open_guards[i] == self then
      table.remove(open_guards, i)
      break
    end
  end
  local active = open_guards[#open_guards]
  Innermost.set(active)
  local last = active == nil
  local owing = 0
  if last then owing, owed = owed % raw.SIGNAL_STAMP_UNIT, 0 end
  local fd = raw.child_signal_fd()
  local stamp, trouble = raw.unguard_child_signals(if active ~= nil then active.state.read else 0 end)
  -- Every task waiting on the pipe looks again: one waiting on this
  -- guard finds it closed and returns, and one waiting on a guard
  -- still open finds its stamp unmoved and waits again.
  if fd >= 0 then Poll.closing(fd) end
  if stamp == nil then
    self._trouble = trouble
    return trouble, last, owing
  end
  noted(self, stamp)
  return "", last, owing
end

--- SIGHUP, SIGINT and SIGTERM held for this process until it closes; see
--- [`Signal.guard`].
local class Guard is Innermost.Held
  --- What the guard has read of the signals: the stamp it last read, which a signal moves, whether it has closed, and
  --- the signal delivered since the last take. Internal: [`cosmic.child`]'s waits read it, and no caller reads or writes it.
  state: Innermost.State
  --- The signal delivered last, 0 until one is.
  mut _signal: integer
  --- Why the dispositions could not be restored, "" when they were.
  mut _trouble: string
  --- The stamp as the guard opened, which [`count`] counts from.
  mut _opened: integer

  --- The last SIGHUP, SIGINT or SIGTERM caught, or 0 until one is. It is kept
  --- after the guard closes.
  function cancelled(self): integer
    read_guard(self)
    return self._signal
  end

  --- How many signals the guard has caught since it opened, however
  --- many takes there were: a holder that ends its work harder at a
  --- second signal counts here, where `take` keeps only the last of
  --- several. A terminal's hangup counts once, though it can deliver
  --- SIGHUP twice. It is kept after the guard closes.
  function count(self): integer
    read_guard(self)
    return self.state.read // raw.SIGNAL_STAMP_UNIT - self._opened // raw.SIGNAL_STAMP_UNIT
  end

  --- The last signal caught since the previous take, or 0, and clears
  --- it: the way to pass each signal on to a child.
  function take(self): integer
    read_guard(self)
    return Innermost.take_fresh(self.state)
  end

  --- Closes the guard. The last guard open to close restores the
  --- dispositions the process had and delivers the last signal caught
  --- again; another leaves it to the guards still open. Nil and a
  --- Failure when they cannot be restored, and again on every later close.
  function close(self): (true) | (nil, Failure)
    if self.state.closed then
      if self._trouble ~= "" then return nil, Failure.new(self._trouble) end
      return true
    end
    local trouble, last, owing = restore_guard(self)
    if trouble ~= "" then return nil, Failure.new(trouble) end
    if not last then
      -- The caller's dispositions are not back yet: the guards still
      -- open have seen the signal, if they opened before it, and the
      -- last to close delivers it.
      if self._signal ~= 0 and self.state.read > owed then owed = self.state.read end
      return true
    end
    local signal = if self._signal ~= 0 then self._signal else owing end
    if signal ~= 0 then
      -- The caller's own dispositions are back: deliver it as it came.
      local _, _ = sys.kill(sys.getpid(), signal)
    end
    return true
  end

  --- Closes the guard as `close` does, but keeps the last signal caught
  --- instead of delivering it, and returns that signal, or 0. Nil and
  --- a Failure when the dispositions cannot be restored.
  function release(self): (integer) | (nil, Failure)
    if self.state.closed then
      if self._trouble ~= "" then return nil, Failure.new(self._trouble) end
      return self._signal
    end
    local trouble, last, owing = restore_guard(self)
    if trouble ~= "" then return nil, Failure.new(trouble) end
    if last and self._signal == 0 and owing ~= 0 then
      local _, _ = sys.kill(sys.getpid(), owing)
    end
    return self._signal
  end

  --- In a task of [`Poll.run`], waits for a signal to take, and takes
  --- it; nil and a Failure once `timeout_ns` passes (kind "timeout") or
  --- the task is cancelled first (kind "cancelled"), or the guard is
  --- closed.
  function wait(self, timeout_ns?: integer): (integer) | (nil, Failure)
    if not Poll.in_task() then error("signal: g:wait waits in a task of Poll.run", 2) end
    Poll.checked_ns(timeout_ns, "signal", "timeout_ns", 2)
    local deadline = Clock.deadline(timeout_ns)
    while true do
      -- Asked before each wait and after each wake, never from the
      -- pipe's bytes: another task waiting on it may have drained it.
      local signal = self:take()
      if signal ~= 0 then return signal end
      if self.state.closed then return nil, Failure.new("signal: the guard is closed") end
      local left = Clock.left(deadline)
      local woken, why = comes(raw.child_signal_fd(), left)
      if not woken then return nil, why end
      -- The last close wakes this wait having closed the pipe.
      if not self.state.closed then Innermost.drain_wake(raw.child_signal_fd()) end
    end
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- A watch of one signal that ends nothing; see [`Signal.watch`].
local class Watch
  --- The signal it counts.
  signal: integer
  --- The count the watch has taken up to.
  mut _seen: integer
  --- Whether it has closed.
  mut _closed: boolean

  --- How many times the signal came since the watch opened or last
  --- took, and takes them: 0 when none came, or once it is closed. It
  --- first empties the descriptor `w:fd()` names, so a loop that polls
  --- it calls only this after each wake; a signal after the emptying
  --- leaves it readable again.
  function take(self): integer
    if self._closed then return 0 end
    Innermost.drain_wake(raw.watch_signal_fd())
    local now = raw.watched_signal_count(self.signal)
    local came = now - self._seen
    self._seen = now
    return came
  end

  --- The descriptor that becomes readable when a watched signal comes,
  --- for a loop that waits with [`sys.poll`] rather than in a task: it
  --- is shared by every watch, and its bytes say only that a count may
  --- have moved, so after it wakes, ask `w:take()`, which empties it.
  --- -1 once the watch is closed.
  function fd(self): integer
    if self._closed then return -1 end
    return raw.watch_signal_fd()
  end

  --- In a task of [`Poll.run`], waits for the signal and takes it, as
  --- `take` does: how many times it came, or nil and a Failure once
  --- `timeout_ns` passes (kind "timeout"), the task is cancelled (kind
  --- "cancelled"), or the watch is closed.
  function wait(self, timeout_ns?: integer): (integer) | (nil, Failure)
    if not Poll.in_task() then error("signal: w:wait waits in a task of Poll.run", 2) end
    Poll.checked_ns(timeout_ns, "signal", "timeout_ns", 2)
    local deadline = Clock.deadline(timeout_ns)
    while true do
      if self._closed then return nil, Failure.new("signal: the watch is closed") end
      -- Asked before each wait and after each wake, never from the
      -- pipe's bytes: another task waiting on it may have drained it.
      local came = self:take()
      if came > 0 then return came end
      local left = Clock.left(deadline)
      local woken, why = comes(raw.watch_signal_fd(), left)
      if not woken then return nil, why end
    end
  end

  --- Closes the watch, once: the last watch of its signal to close
  --- restores the disposition the first found. Nil and a Failure when
  --- it cannot be restored.
  function close(self): (true) | (nil, Failure)
    if self._closed then return true end
    self._closed = true
    local fd = raw.watch_signal_fd()
    local count, trouble = raw.unwatch_signal(self.signal)
    -- A task waiting on the pipe looks again, and finds its watch closed
    -- or its count unmoved.
    if fd >= 0 then Poll.closing(fd) end
    if count == nil then return nil, Failure.new("signal: " .. trouble) end
    return true
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- A guard not yet open: [`opened`] opens it.
local function make_guard(): Guard
  local g: Guard = { state = Innermost.fresh_state(), _signal = 0, _trouble = "", _opened = 0 }
  return g
end

--- Opens a guard, the innermost of those open. The guard is made, and
--- given its place, before the core opens it, so nothing between that
--- and the result allocates.
local function opened(): Guard?, string
  local g = make_guard()
  open_guards[#open_guards + 1] = g
  local stamp, trouble = raw.guard_child_signals()
  if stamp == nil then
    open_guards[#open_guards] = nil
    return nil, trouble
  end
  Innermost.set_read(g.state, stamp)
  g._opened = stamp
  Innermost.set(g)
  return g, ""
end

local record Signal
  type Guard = Guard
  type Watch = Watch
end

--- Holds SIGHUP, SIGINT and SIGTERM for this process while it supervises
--- children, so it can end them before it is ended itself: a closed
--- terminal (SIGHUP) ends the work as a Ctrl-C (SIGINT) or a `kill`
--- (SIGTERM) does. Until the guard closes, each is caught rather than
--- acted on:
--- `g:cancelled()` returns the last one delivered, 0 until one is. A signal
--- the process ignores stays ignored (a shell's `cmd &` starts with SIGINT
--- ignored, and `nohup` SIGHUP), and a child it starts has SIGINT and
--- SIGTERM at their default all the same.
--- Of [`cosmic.child`]'s calls, three read the guard. `h:wait`
--- ends its child and fails with "child: cancelled by signal N" once a
--- signal is caught. A stream's read or write fails with the same
--- message and leaves the child running. `h:drain` stops with kind
--- "interrupted" and ends no process. [`Child.wait_any`] and
--- `h:try_wait` do not read it, so a
--- loop over them asks `g:cancelled()` each round. `g:take()` returns the
--- last signal delivered since the previous take, or 0, and clears it,
--- so a caller that passes signals on to its child passes each one on,
--- a repeat included; of signals delivered between two takes, the next
--- take returns the last. In a task of [`Poll.run`], `g:wait(timeout_ns)`
--- waits for the next signal to take while the other tasks run, and takes
--- it: the signal, or nil and a Failure once `timeout_ns` passes (kind
--- "timeout"), the task is cancelled (kind "cancelled"), or the guard
--- closes. A signal this process ignores stays ignored: a non-interactive
--- shell starts `cmd &` with SIGINT ignored, so the guard never catches
--- it there.
---
--- Guards nest: one opened while another is open -- a [`Child.run`]'s
--- too -- is the innermost until it closes, and the waits (`h:wait`,
--- a stream's, [`cosmic.http`]'s) read the innermost. Each guard sees
--- the signals delivered since it opened, and none before: a guard
--- opened after a signal, to run a child during a shutdown, runs it.
--- What an inner guard sees and takes, the outer ones still see.
---
--- Closing the guard -- `g:close()`, or leaving the scope of a
--- `local g <close> = assert(Signal.guard())` -- restores the
--- dispositions the process had and delivers the last signal caught
--- again, so a process that would have died of it dies of it then,
--- its children already ended. Only the last guard to close restores
--- and delivers: one closed while another is open leaves the signal to
--- the guards still open, and the last to close delivers it though it
--- opened after it. `close`
--- returns nil and a Failure when the dispositions could not be restored,
--- and again on every later close; the signal is not delivered then.
--- A guard never closed holds the signals for the rest of the
--- process's life: hold it in a `<close>` variable.
--- `g:release()` restores the dispositions as closing does but keeps
--- the last signal caught rather than delivering it, and returns it,
--- or 0: a caller that passed signals on to its child re-raises one
--- only if the child died of it, or never got it. It returns nil and a
--- Failure when the dispositions could not be restored, and again on every
--- later release. A released guard is closed: closing it again, or
--- releasing it again, does nothing, and a release after a close
--- returns the signal the close delivered. The first guard fails, nil
--- and a Failure, where the process has no descriptor left for the pipe
--- `g:wait` waits on. In [`Poll.run`], a wait another task began while no
--- guard was open is not ended by the signals of one opened after it.
function Signal.guard(): (Guard) | (nil, Failure)
  local guard, why = opened()
  if guard == nil then return nil, Failure.new(why) end
  return guard
end

--- Counts `signal` -- [`sys.SIGWINCH`], [`sys.SIGUSR1`] or
--- [`sys.SIGUSR2`] -- for this process until the watch closes, ending
--- nothing: a caught one only moves the count, and the call it lands in
--- goes on. A terminal program follows its window's size this way, and a
--- server takes SIGUSR1 to reopen its logs or reload its settings.
--- `w:take()` returns how many times the signal came since the watch
--- opened or last took, 0 for none. In a task of [`Poll.run`],
--- `w:wait(timeout_ns)` waits for it while the other tasks run; a loop
--- that waits with [`sys.poll`] puts `w:fd()` among its descriptors, and
--- after it wakes calls `w:take()`.
---
--- Watches nest, of one signal or several: each counts from when it
--- opened. The first watch of a signal catches it whatever its
--- disposition was, an ignore included, and the last to close restores
--- that disposition; a signal that comes as it closes, or after, meets
--- the disposition restored (SIGUSR1's default ends the process). A
--- child started meanwhile has it at its default, though this process
--- ignored it. Close a watch -- `w:close()`, or leave the scope of a
--- `local w <close> = assert(Signal.watch(sys.SIGWINCH))` -- or it holds
--- the signal for the rest of the process's life, and this process
--- cannot be copied (the test runner's forks) while it is open. Raises for another
--- signal: a SIGINT, SIGTERM or SIGHUP ends work, and is a
--- [`Signal.guard`]'s. Nil and a Failure where the process has no
--- descriptor left for the watches' pipe.
function Signal.watch(signal: integer): (Watch) | (nil, Failure)
  if signal ~= sys.SIGWINCH and signal ~= sys.SIGUSR1 and signal ~= sys.SIGUSR2 then
    error("signal: a watch counts SIGWINCH, SIGUSR1 or SIGUSR2, not signal " .. tostring(signal) ..
        "; a signal that ends work is Signal.guard's", 2)
  end
  local w: Watch = { signal = signal, _seen = 0, _closed = true }
  local count, why = raw.watch_signal(signal)
  if count == nil then return nil, Failure.new("signal: " .. why) end
  w._seen, w._closed = count, false
  return w
end

return Signal
