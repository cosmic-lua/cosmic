--- Holds SIGHUP, SIGINT and SIGTERM while this process supervises children or serves connections, so it can end that
--- work before a signal ends the process. [`Signal.guard`] opens a guard that catches these signals instead of acting
--- on them until it closes, then delivers the signal again.
---
--- [`Child.run`] and [`Net.serve`] each hold a guard of their own. The waits in [`cosmic.child`], [`cosmic.net`] and
--- [`cosmic.http`] end once the innermost open guard catches a signal.
---
--- A signal the process ignores stays ignored and is never caught. A non-interactive shell starts a background job
--- (`cmd &`) with SIGINT ignored, so `kill -INT` of that job does nothing; send SIGTERM or start the job with SIGINT
--- restored.
---
--- [`Signal.watch`] counts a signal (SIGWINCH, SIGUSR1 or SIGUSR2) without ending anything, and wakes a wait when one
--- arrives.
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

--- The stamp of the latest signal caught by a guard that closed while another guard stayed open, or 0 if none. The
--- last guard to close delivers it if that guard opened after the signal and never saw it.
local owed: integer = 0

--- Records `stamp` (returned by the core) as read by `g`. A stamp that changed since the last read means a signal was
--- caught, updating what `cancelled` and `take` return.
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

--- Closes the guard in the core once; closing the last open guard restores the caller's dispositions. Returns three
--- values:
---
--- - "" or the reason dispositions could not be restored (saved for every later close or release)
--- - whether this was the last open guard
--- - the signal owed to it, if this was the last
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
  local stamp, trouble = raw.unguard_child_signals(if active ~= nil then active.state.read else 0 end, active ~= nil and active.state.passes)
  -- Every task waiting on the pipe checks again. A task waiting on this guard sees it closed and returns; a task
  -- waiting on a still-open guard sees its stamp unchanged and waits again.
  Poll.closing(fd)
  if stamp == nil then
    self._trouble = trouble
    return trouble, last, owing
  end
  noted(self, stamp)
  return "", last, owing
end

--- The signals of a guard, in the order that a take returns those that came together.
local GUARDED <const> = { sys.SIGHUP, sys.SIGINT, sys.SIGTERM }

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
  --- How many of each signal were caught before it opened or have been taken, for a guard that only passes them on.
  _taken: mut {integer: integer}

  --- Returns the last SIGHUP, SIGINT or SIGTERM caught, or 0 if none. The value is kept after the guard closes.
  function cancelled(self): integer
    read_guard(self)
    return self._signal
  end

  --- Returns how many signals the guard has caught since it opened, regardless of how many times `take` was called.
  --- Use this to escalate shutdown on a second signal, since `take` keeps only the latest signal. A terminal hangup
  --- counts once, even if it delivers SIGHUP twice, but not for a guard with `ends_waits = false`. The count is kept after the guard closes.
  function count(self): integer
    read_guard(self)
    return self.state.read // raw.SIGNAL_STAMP_UNIT - self._opened // raw.SIGNAL_STAMP_UNIT
  end

  --- Returns the last signal caught since the previous take, or 0 if none, and clears it. Use this to forward each
  --- signal to a child. A guard with `ends_waits = false` returns each signal that it caught, one a take, also if several came
  --- between two takes: SIGHUP first, and SIGTERM last.
  function take(self): integer
    read_guard(self)
    local last = Innermost.take_fresh(self.state)
    local taken = self._taken
    if next(taken) == nil or self.state.closed then return last end
    for _, signal in ipairs(GUARDED) do
      if raw.child_signal_count(signal) > taken[signal]! then
        taken[signal] = taken[signal]! + 1
        return signal
      end
    end
    return 0
  end

  --- Closes the guard. The last open guard to close restores the process's previous dispositions and delivers the
  --- last caught signal again. Earlier closes leave that to the guards still open. Returns nil and a Failure if the
  --- dispositions cannot be restored, and again on every later close.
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

  --- Closes the guard as `close` does, but keeps the last caught signal instead of delivering it. Returns that
  --- signal, or 0. Returns nil and a Failure if the dispositions cannot be restored.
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

  --- Waits for a signal in a task of [`Poll.run`], takes it, and returns it. Returns nil and a Failure if
  --- `timeout_ns` passes (kind "timeout"), the task is cancelled (kind "cancelled"), or the guard is closed.
  function wait(self, timeout_ns?: integer): (integer) | (nil, Failure)
    if not Poll.in_task() then error("signal: g:wait waits in a task of Poll.run", 2) end
    Poll.checked_ns(timeout_ns, "signal", "timeout_ns", 2)
    local deadline = Clock.deadline(timeout_ns)
    while true do
      -- Check `take` before each wait and after each wake instead of reading the pipe's bytes: another waiting task
      -- may have drained the pipe.
      local signal = self:take()
      if signal ~= 0 then return signal end
      if self.state.closed then return nil, Failure.new("signal: the guard is closed") end
      local left = Clock.left(deadline)
      local woken, why = Poll.readable(raw.child_signal_fd(), left)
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

  --- Returns how many times the signal came since the watch opened or the last `take`, and takes them. Returns 0 when
  --- none came or the watch is closed. Empties the `w:fd()` descriptor first, so a polling loop calls only `take`
  --- after each wake. A signal after that leaves the descriptor readable again.
  function take(self): integer
    if self._closed then return 0 end
    Innermost.drain_wake(raw.watch_signal_fd())
    local now = raw.watched_signal_count(self.signal)
    local came = now - self._seen
    self._seen = now
    return came
  end

  --- Returns the descriptor that becomes readable when a watched signal comes, for a loop that waits with
  --- [`sys.poll`] rather than in a task. Every watch shares this descriptor, and its bytes mean only that a count may
  --- have moved. After it wakes, call `w:take()`, which empties it. Returns -1 once the watch is closed.
  function fd(self): integer
    if self._closed then return -1 end
    return raw.watch_signal_fd()
  end

  --- Waits for the signal in a task of [`Poll.run`], takes it as `take` does, and returns how many times it came.
  --- Returns nil and a Failure if `timeout_ns` passes (kind "timeout"), the task is cancelled (kind "cancelled"), or
  --- the watch is closed.
  function wait(self, timeout_ns?: integer): (integer) | (nil, Failure)
    if not Poll.in_task() then error("signal: w:wait waits in a task of Poll.run", 2) end
    Poll.checked_ns(timeout_ns, "signal", "timeout_ns", 2)
    local deadline = Clock.deadline(timeout_ns)
    while true do
      if self._closed then return nil, Failure.new("signal: the watch is closed") end
      -- Check `take` before each wait and after each wake instead of reading the pipe's bytes: another waiting task
      -- may have drained the pipe.
      local came = self:take()
      if came > 0 then return came end
      local left = Clock.left(deadline)
      local woken, why = Poll.readable(raw.watch_signal_fd(), left)
      if not woken then return nil, why end
    end
  end

  --- Closes the watch; later closes do nothing. The last watch of its signal to close restores the disposition the
  --- first watch found. Returns nil and a Failure if the disposition cannot be restored.
  function close(self): (true) | (nil, Failure)
    if self._closed then return true end
    self._closed = true
    local fd = raw.watch_signal_fd()
    local count, trouble = raw.unwatch_signal(self.signal)
    -- A task waiting on the pipe looks again, and finds its watch closed
    -- or its count unmoved.
    Poll.closing(fd)
    if count == nil then return nil, Failure.new("signal: " .. trouble) end
    return true
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- A guard not yet open: [`opened`] opens it.
local function make_guard(passes: boolean): Guard
  local taken: mut {integer: integer} = {}
  -- In a page they are not counted apart, and the last one stands for all.
  if passes and raw.child_signal_count(sys.SIGTERM) >= 0 then
    for _, signal in ipairs(GUARDED) do
      taken[signal] = raw.child_signal_count(signal)
    end
  end
  local g: Guard = { state = Innermost.fresh_state(passes), _signal = 0, _trouble = "", _opened = 0, _taken = taken }
  return g
end

--- Opens a guard, the innermost of those open. The guard is made, and
--- given its place, before the core opens it, so nothing between that
--- and the result allocates.
local function opened(passes: boolean): Guard?, string
  local g = make_guard(passes)
  open_guards[#open_guards + 1] = g
  local stamp, trouble = raw.guard_child_signals(passes)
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

  --- How [`Signal.guard`] holds the signals.
  record GuardOptions
    --- False for a holder that passes each signal on to a child and goes on meanwhile, also after it: a caught signal then ends no wait in
    --- [`cosmic.child`], [`cosmic.net`], [`cosmic.http`] or [`cosmic.sqlite`] while this guard is the innermost. Each SIGHUP counts
    --- then, as a server may take it to reload. Nil means true.
    ends_waits?: boolean
  end
end

--- Holds SIGHUP, SIGINT and SIGTERM for this process while it supervises children, so it can end them before a signal
--- ends the process. A closed terminal (SIGHUP) ends the work as Ctrl-C (SIGINT) or `kill` (SIGTERM) does. Until the
--- guard closes, each signal is caught rather than acted on. `g:cancelled()` returns the last signal delivered, or 0
--- until one is. A signal the process ignores stays ignored and is never caught (a non-interactive shell starts
--- `cmd &` with SIGINT ignored, and `nohup` ignores SIGHUP), while a child this process starts still has SIGINT and
--- SIGTERM at their default.
---
--- Three calls in [`cosmic.child`] read the guard. `h:wait` ends its child and fails with "child: cancelled by signal
--- N" once a signal is caught. A stream's read or write fails with the same message and leaves the child running.
--- `h:drain` stops with kind "interrupted" and ends no process. [`Child.wait_any`] and `h:try_wait` do not read the
--- guard, so a loop over them checks `g:cancelled()` each round.
---
--- `g:take()` returns the last signal delivered since the previous take, or 0, and clears it. A caller that forwards
--- signals to its child can pass each one on, including repeats. If several signals arrive between two takes, the
--- next take returns the last. In a task of [`Poll.run`], `g:wait(timeout_ns)` waits for the next signal while other
--- tasks run, takes it, and returns it. It returns nil and a Failure if `timeout_ns` passes (kind "timeout"), the
--- task is cancelled (kind "cancelled"), or the guard closes.
---
--- Guards nest. A guard opened while another is open (including one from [`Child.run`]) is the innermost until it
--- closes, and waits (`h:wait`, stream waits, and [`cosmic.http`]) read the innermost guard. Each guard sees only
--- signals delivered since it opened, so a guard opened after a signal can still run a child during shutdown. Outer
--- guards still see what an inner guard sees and takes.
---
--- Closing the guard with `g:close()`, or leaving the scope of `local g <close> = assert(Signal.guard())`, restores
--- the process's previous dispositions and delivers the last caught signal again. A process that would have died from
--- that signal dies then, with its children already ended. Only the last open guard to close restores dispositions
--- and delivers the signal. Closing an earlier guard leaves the signal to the guards still open, and the last to
--- close delivers it even if that guard opened after the signal. `close` returns nil and a Failure if the
--- dispositions cannot be restored, and again on every later close; the signal is not delivered then. A guard that is
--- never closed holds the signals for the rest of the process's life, so hold it in a `<close>` variable.
---
--- `g:release()` restores the dispositions as `close` does, keeps the last caught signal instead of delivering it,
--- and returns that signal or 0. A caller that forwarded signals to its child delivers a signal again only if the
--- child died of it or never received it. `release` returns nil and a Failure if the dispositions cannot be restored,
--- and again on every later release. A released guard is closed: closing or releasing it again does nothing, and
--- calling `release` after `close` returns the signal that `close` delivered.
---
--- The first guard fails with nil and a Failure if the process has no descriptor left for the pipe `g:wait` waits on.
--- In [`Poll.run`], a wait that another task started while no guard was open is not ended by signals from a guard
--- opened later.
---
--- With `ends_waits = false` in `options`, a caught signal ends no wait: `g:wait()` passes each one on, and the work of this process goes on.
function Signal.guard(options?: Signal.GuardOptions): (Guard) | (nil, Failure)
  local guard, why = opened(options ~= nil and options.ends_waits == false)
  if guard == nil then return nil, Failure.new(why) end
  return guard
end

--- Counts `signal` ([`sys.SIGWINCH`], [`sys.SIGUSR1`] or [`sys.SIGUSR2`]) for this process until the watch closes,
--- ending nothing. A caught signal only increments the count, and the interrupted call continues. A terminal program
--- tracks its window size this way, and a server uses SIGUSR1 to reopen its logs or reload its settings. `w:take()`
--- returns how many times the signal came since the watch opened or the last take, or 0 for none. In a task of
--- [`Poll.run`], `w:wait(timeout_ns)` waits for the signal while other tasks run. A loop that waits with [`sys.poll`]
--- includes `w:fd()` in its descriptors and calls `w:take()` after it wakes.
---
--- Watches nest for one signal or several, and each counts from when it opened. The first watch of a signal catches
--- it regardless of its previous disposition, including ignore. The last watch to close restores that disposition. A
--- signal that arrives during or after the last close meets the restored disposition (SIGUSR1's default ends the
--- process). A child started while a watch is open has the signal at its default, even if this process ignored it.
--- Close a watch with `w:close()`, or by leaving the scope of `local w <close> = assert(Signal.watch(sys.SIGWINCH))`.
--- An unclosed watch holds the signal for the rest of the process's life, and this process cannot be copied (such as
--- the test runner's forks) while a watch is open. Raises for any other signal: SIGINT, SIGTERM and SIGHUP end work
--- and belong to [`Signal.guard`]. Returns nil and a Failure if the process has no descriptor left for the watches'
--- pipe.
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
