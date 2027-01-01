--- Tasks that wait on descriptors and time together. Many functions run in one thread, each running until it waits
--- while the others take turns, like a server loop handling many connections. A [`Net.Conn`] read or write, a
--- [`Net.Listener`] `accept`, or a [`Net.Datagram`] `receive` may let other tasks run without waiting if its task has
--- held the thread for a millisecond.
---
---     Poll.run(function()
---       local worker = Poll.spawn(function()
---         assert(Poll.readable(fd, Clock.seconds(5)))
---         print(assert(sys.read(fd, 4096)))
---       end)
---       assert(worker:join())
---     end)
---
--- [`Poll.run`] runs its function as the first task and returns once every task has ended. A task waits with `wait`
--- (`readable` and `writable` call it) or a Task's `join`. Each returns true when the event happens, or nil and a
--- [`Failure`] of kind "timeout" if `timeout_ns` passes first, or "cancelled" if the task is cancelled. `ready` waits
--- on several descriptors at once and returns what each had, as [`sys.poll`] does, or nil and the same Failures.
--- [`Clock.sleep`] waits a span and can also fail with "cancelled". A Task's `kill` ends a task outright when it
--- keeps running after its waits fail.
---
--- Where there is no task to wait in (outside a run, in a separate coroutine, or in a finalizer), `wait` and
--- [`Clock.sleep`] hold the thread until they return. This lets a module wait with one call wherever it runs. The
--- other wait functions raise there. In a `<close>` handler of a task that the run ends, `wait` also raises, while
--- [`Clock.sleep`] holds the thread for cleanup that must wait. Nothing else here waits: a call that blocks the
--- thread (such as a blocking read or a SQLite query) holds every task until it returns. Requests in [`cosmic.http`]
--- wait through the run, as waits in [`cosmic.net`] do.
---
--- If a task raises an error, [`Poll.run`] ends at once. Every other task is closed where it waits and its `<close>`
--- variables are closed. `run` then raises the error with the task's stack beneath it, which the run's own stack
--- would not show. A task that must continue after a failure catches it itself.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local errors = require("internal.cosmic.errors")
local Failure = require("cosmic.failure")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local Waits = require("internal.cosmic.waits")

--- The raw process table, for the signal guards' wake pipe and whether
--- the innermost guard has caught a signal it has not read.
local process = require("internal.cosmic.process")

local record Poll
  --- A function running under [`Poll.run`] beside the others, returned by
  --- [`Poll.spawn`].
  interface Task
    --- Whether the task has ended: it returned, it was killed, or its run
    --- is over. It waits for nothing, and may be called outside the run.
    has_ended: function(Task): boolean
    --- Waits for the task to end, for at most `timeout_ns` nanoseconds (no limit when nil). Returns true once the
    --- task has returned, or nil and a Failure of kind "timeout" or "cancelled". Also returns "cancelled" if the task
    --- was killed or closed where it waited by a failed run.
    join: function(Task, timeout_ns?: integer): (true) | (nil, Failure)
    --- Ends the task at its next wait: the wait it is in, if any, and
    --- every one after, fail at once with a Failure of kind "cancelled".
    --- So does a read of a [`Net.Conn`], an `accept` of a
    --- [`Net.Listener`] or a `receive` of a [`Net.Datagram`] that would
    --- not have waited. One in [`Poll.shielded`] goes on as though the
    --- task were not cancelled. A task that has ended is left alone.
    cancel: function(Task)
    --- Ends the task now, where it waits or before it starts, without resuming it. Pending `<close>` variables of its
    --- own coroutine are closed (not those of a coroutine it made and left suspended). None of its waits resumes it
    --- again, and each `join` on it returns nil and a Failure of kind "cancelled". A task that has ended is left
    --- alone.
    ---
    --- Unlike `cancel`, `kill` must be called from a task's own coroutine. It raises elsewhere in the run, and in the
    --- task it would kill. A `<close>` handler of a task being killed cannot wait, spawn or kill. Each raises at
    --- once. [`Poll.in_task`] still returns true there, so a module that waits raises rather than holding the thread.
    --- If a `<close>` handler raises an error, the task still ends and `kill` raises that error in the killing task,
    --- which ends the run unless that task catches it. Only a task that waits can be killed: one that computes
    --- without waiting holds the run and every other task until it waits.
    kill: function(Task)
  end

  --- A place where tasks of one run wait for a notice from another. It belongs to the run that made it: after that
  --- run ends, [`notify_one`] and [`notify_all`] do nothing, and `wait` in another run raises.
  ---
  --- A notice is not remembered: one sent while nothing waits is lost. A waiter checks its condition, then waits, and
  --- waits again until the condition holds. Tasks switch only at waits, so nothing sent between the check and the
  --- wait is missed:
  ---
  ---     while #queue == 0 do
  ---       local ok, why = notifier:wait()
  ---       if not ok then return nil, why end
  ---     end
  ---     local item = table.remove(queue, 1)
  ---
  --- and the sender queues its item, then calls [`notify_one`]. A wait
  --- that returns true is no promise that the condition holds: another
  --- task may have run first.
  interface Notifier
    --- Waits for a notice, for at most `timeout_ns` nanoseconds (no limit when nil). Returns true when a notice
    --- arrives, nil and a Failure of kind "timeout" if `timeout_ns` passes first, or nil and a Failure of kind
    --- "cancelled" if the task is cancelled. Waiters wake in the order they began to wait. Raises outside a task and
    --- in a `<close>` handler of a task being ended.
    wait: function(Notifier, timeout_ns?: integer): (true) | (nil, Failure)
    --- Wakes the task that has waited longest, or does nothing if none waits. The woken task runs on the run's next
    --- turn. It never waits, so any code in the run (a task, a `<close>` handler, or a finalizer) can call it. If a
    --- woken task is killed before it runs, the notice passes to the next waiter. A task cancelled before it runs
    --- still returns true from its wait because it received the notice first.
    notify_one: function(Notifier)
    --- Wakes every task waiting now, in the order they began to wait,
    --- as [`notify_one`] does. A task that begins to wait afterwards is
    --- not woken.
    notify_all: function(Notifier)
    --- Returns how many tasks are waiting now.
    waiting: function(Notifier): integer
  end

  --- Tasks waiting on one thing (a connection, or room in a queue), made by [`Poll.waiters`]. Unlike
  --- [`Poll.Notifier`], it belongs to no run, so a value made before a run or outliving one holds one of these.
  interface Waiters
    --- Waits for a [`wake`], for at most `timeout_ns` nanoseconds (no limit when nil). Returns true when woken, or
    --- nil and a Failure of kind "timeout" or "cancelled" as [`Notifier.wait`] does, returning "timeout" at once for
    --- 0. Outside a task, it fails with the message given to [`Poll.waiters`]. As with a notifier, true does not
    --- guarantee the condition holds: the caller checks again.
    wait: function(Waiters, timeout_ns?: integer): (true) | (nil, Failure)
    --- Wakes every task waiting now. It never waits, and does nothing when none waits.
    wake: function(Waiters)
  end

  --- A turn that one task holds at a time (the right to write to a
  --- stream, line by line), which [`Poll.lock`] makes. Like
  --- [`Poll.Waiters`], it belongs to no run.
  interface Lock
    --- Takes the turn once no other task holds it. Returns true when acquired, or nil and a Failure of kind
    --- "cancelled" (without taking the turn) if the task is cancelled first. Tasks receive the turn in the order they
    --- asked. Outside a task, it takes the turn if it is free, or fails with the message given to [`Poll.lock`] if
    --- another holds it. Like a notifier's wait, it raises if it must wait in a `<close>` handler of a task being
    --- ended.
    ---
    --- The turn stays with the holder until it calls [`release`], however its task ends. Work that a cancel must not
    --- cut short runs in [`Poll.shielded`].
    acquire: function(Lock): (true) | (nil, Failure)
    --- Gives the turn to the task that has waited longest, or lets it go
    --- where none waits. It never waits, and raises where no one holds
    --- the turn. It is not for a finalizer, which may run as another
    --- task is about to wait for the turn and miss it.
    release: function(Lock)
  end

  --- Work done once for all tasks that need it at the same time (a fetch of keys, a sign-in), made by
  --- [`Poll.flight`]. It keeps no result. The caller checks where the work leaves the result, so a task does the work
  --- itself if another's left nothing:
  ---
  ---     while keys == nil do
  ---       if flight:under_way() then
  ---         local ok, why = flight:wait_out()
  ---         if not ok then return nil, why end
  ---       else
  ---         local _ <close> = flight:begin()
  ---         keys = fetch()
  ---         break
  ---       end
  ---     end
  ---
  --- Like [`Poll.Waiters`], it belongs to no run.
  interface Flight
    --- Returns whether a task is doing the work now.
    under_way: function(Flight): boolean
    --- Waits until the work under way ends, however it ends. Returns true then, or at once if no work is under way.
    --- Another task may have begun it again by then, so the caller checks again. Returns nil and a Failure of kind
    --- "cancelled" if the task is cancelled first, or a Failure with the message given to [`Poll.flight`] if work is
    --- under way outside a task. Like a notifier's wait, it raises in a `<close>` handler of a task being ended.
    wait_out: function(Flight): (true) | (nil, Failure)
    --- Marks the work as in progress until the returned handle is closed, which wakes every task in [`wait_out`]. If
    --- the work is already in progress, such as when a caller cannot wait and does the work itself, it stays in
    --- progress until both handles are closed.
    begin: function(Flight): Defer
  end

  --- The message for a wait that exceeded `timeout_ns`. Waits here put it in a "timeout" Failure, and modules that
  --- return string errors ([`cosmic.child`], [`cosmic.net`] connection methods) return it as the reason.
  TIMEOUT: string
  --- The message for a wait whose task was cancelled, used like `TIMEOUT`.
  CANCELLED: string
  --- The message for a wait outside a task that ended because the innermost [`Signal.guard`] caught a signal. Used
  --- like `TIMEOUT`, and carried by a "cancelled" Failure.
  INTERRUPTED: string
  --- The longest timeout [`sys.poll`] accepts, in nanoseconds: 2^31-1 milliseconds (about 24 days). This is also the
  --- limit for waits here, in [`cosmic.child`], and in [`cosmic.net`].
  MOST_NS: integer
  --- [`Poll.MOST_NS`] in whole seconds: the longest timeout a caller can pass in seconds.
  MOST_SECONDS: integer
end

Poll.TIMEOUT = "timed out"
Poll.CANCELLED = "cancelled"
Poll.INTERRUPTED = "interrupted"

--- How long a wait outside a task polls per slice when the guard wake pipe cannot signal it, matching the core's own
--- waits.
local SIGNAL_SLICE_MS <const> = 100

--- How long a task may run through non-blocking calls before yielding to other tasks ([`Waits.give_way`]). Long
--- compared to the yield cost (a few microseconds), and short enough that hundreds of busy tasks still let others run
--- within a second.
local HELD_MOST_NS <const> = Clock.ms(1)

--- The host clock, captured when the module loads. A test using [`cosmic.clock.testing`] replaces the clock in
--- [`sys`] with one that stands still while a task runs, which would stop a busy task from yielding.
local host_clock <const> = sys.clock_gettime

--- Maximum number of unused descriptor entries a run keeps for reuse.
local SPARE_MOST <const> = 64

--- Converts a string-error wait result (`ok`, `why`) into true or nil and a Failure.
local function answered(ok: boolean, why: string): (true) | (nil, Failure)
  if ok then return true end
  return nil, Failure.of_words(why)
end

Poll.MOST_NS = Clock.ms(0x7fffffff)
Poll.MOST_SECONDS = Poll.MOST_NS // Clock.seconds(1)

--- Validates a timeout in seconds (such as a command or tool option). Returns an error message if `seconds` is less
--- than 1 or greater than [`Poll.MOST_SECONDS`], or nil if it is valid or nil (no timeout).
---
---     local bad = Poll.timeout_why(options.timeout)
---     if bad ~= nil then return nil, Failure.new(bad) end
function Poll.timeout_why(seconds?: integer): string?
  if seconds == nil or (seconds >= 1 and seconds <= Poll.MOST_SECONDS) then return nil end
  return "timeout is " .. tostring(seconds) .. ": give 1 to " .. String.counted(Poll.MOST_SECONDS, "second") ..
    " (about 24 days)"
end
--- One millisecond, which [`sys.poll`] counts its waits in.
local MS <const> = Clock.ms(1)
--- The highest descriptor [`sys.poll`] takes: a C `int`.
local MOST_FD <const> = 0x7fffffff
--- Events [`sys.poll`] can report for a descriptor even when not requested.
local UNASKED <const> = sys.POLLERR | sys.POLLHUP | sys.POLLNVAL

--- A wait that a task is parked in, and the conditions that can end it (a ready descriptor, a deadline, or a joined
--- task). Once one condition ends the wait, `done` is set so any other holder ignores it. A task reuses one record
--- for all its single-descriptor waits ([`park_on`]), so nothing may hold a reference past the wait.
local record Wait
  task: State
  --- For a multi-descriptor wait ([`Poll.ready`]): each descriptor, its requested events, and its reported events,
  --- indexed by position. A position absent from `answers` has no events yet.
  fds?: {integer}
  masks?: {integer}
  answers?: mut {integer: integer}
  --- Set for a single-descriptor wait whose owner notifies the run on close ([`Waits.owned`]).
  mut owned?: boolean
  --- The descriptor's watch entry while waiting on a single descriptor.
  mut watch?: Watch
  --- The watch entries while waiting on `fds`.
  mut watches?: mut {Watch}
  --- Deadline timestamp, for a wait with a timeout.
  mut at?: integer
  --- Sequence number assigned when the wait started. Determines wake order when a poll finds several waits ready
  --- together, and breaks ties between timers.
  mut seq: integer
  --- The task a join waits on.
  joined?: State
  --- The notifier this wait is registered on until it ends.
  mut gate?: NotifierState
  --- Its slot in those waiters.
  mut slot?: integer
  --- Set when a poll event or a descriptor close ends the wait.
  mut hit?: boolean
  --- If true, reaching `at` succeeds (used by delays and `ready`, which returns no ready descriptors). Otherwise,
  --- reaching `at` fails with TIMEOUT.
  expiry_ok?: boolean
  mut done?: boolean
end

--- One descriptor watched by a wait, stored in that descriptor's watch list.
local record Watch
  wait: Wait
  mut fd: integer
  mut mask: integer
  --- Index in the wait's `fds`, or 0 for a single-descriptor wait.
  place: integer
  --- Its place in its descriptor's `watches`.
  mut index: integer
end

--- A descriptor tracked by the run and all waits on it: either actively waited on or kept in the epoll set
--- ([`leave`]).
local record Watched
  --- Active watches at indices 1 to `count`. Removing a watch moves the last entry into its slot to keep indices
  --- dense.
  watches: mut {integer: Watch}
  mut count: integer
  --- Bitwise union of event masks requested by active watches.
  mut events: integer
  --- Count of `watches` requesting each mask while there are two or more. `events` is the union of the remaining
  --- masks.
  mut masks?: mut {integer:integer}
  --- Events currently registered in the epoll set (nil if not registered), and the registration tag.
  mut added?: integer
  mut tag: integer
  --- Whether epoll refused this descriptor (EPERM for a regular file, EBADF if not open).
  mut refused?: boolean
end

-- A task is stored as a single record that also serves as the handle `spawn` returns, costing one table and no
-- closure. Its methods live on the record's table (reached via `__index`), and its state lives in fields. See the
-- object-layout note in cosmic/stream.tl for why the public type is an interface ([`Poll.Task`]) implemented by the
-- record, and how the constructor is structured.

local record Ongoing
  mut loop?: Loop
end

local ongoing: Ongoing = {}

--- How many runs the process has begun.
local runs = 0

--- Returns the active run. Every function that touches the run's queues must be called inside a run.
local function running(): Loop
  return (assert(ongoing.loop, "poll: no Poll.run in progress"))
end

-- The run's timers are a binary heap of tasks ordered by `timer_at`, then `timer_seq`, with each task appearing at
-- most once. A task's key is never later than its current wait's deadline, and may be earlier: ending a wait leaves
-- the task in place, and a subsequent wait with a later deadline also leaves it in place. When a key reaches the top,
-- [`trued`] updates it to the task's current wait. A connection whose timed waits usually finish before their
-- deadline therefore moves in the heap about once per timeout interval, not on every wait.

--- Moves `task` up from slot `i` to where no task above it is due after it.
local function timer_up(loop: Loop, task: State, i: integer)
  local heap = loop.timers
  local at, seq = task.timer_at, task.timer_seq
  while i > 1 do
    local parent = i // 2
    local above = assert(heap[parent])
    if above.timer_at < at or (above.timer_at == at and above.timer_seq < seq) then break end
    heap[i], above.timer_slot = above, i
    i = parent
  end
  heap[i], task.timer_slot = task, i
end

--- Moves `task` down from slot `i` to where no task below it is due before it.
local function timer_down(loop: Loop, task: State, i: integer)
  local heap, size = loop.timers, loop.timer_count
  local at, seq = task.timer_at, task.timer_seq
  while 2 * i <= size do
    local child = 2 * i
    local below = assert(heap[child])
    if child < size then
      local other = assert(heap[child + 1])
      if other.timer_at < below.timer_at or
          (other.timer_at == below.timer_at and other.timer_seq < below.timer_seq) then
        child, below = child + 1, other
      end
    end
    if at < below.timer_at or (at == below.timer_at and seq < below.timer_seq) then break end
    heap[i], below.timer_slot = below, i
    i = child
  end
  heap[i], task.timer_slot = task, i
end

--- Ensures `task` is in the timer heap with a key no later than `at` for wait `seq`.
local function timer_by(loop: Loop, task: State, at: integer, seq: integer)
  local slot = task.timer_slot
  if slot > 0 and task.timer_at <= at then return end
  if slot == 0 then
    slot = loop.timer_count + 1
    -- Write the slot first: it is the only operation here that can fail to allocate.
    loop.timers[slot] = task
    loop.timer_count = slot
  end
  task.timer_at, task.timer_seq = at, seq
  timer_up(loop, task, slot)
end

--- Removes `task` from the timer heap if present.
local function timer_drop(loop: Loop, task: State)
  local slot = task.timer_slot
  if slot == 0 then return end
  local heap, size = loop.timers, loop.timer_count
  local last = assert(heap[size])
  heap[size], loop.timer_count, task.timer_slot = nil, size - 1, 0
  if last == task then return end
  timer_up(loop, last, slot)
  timer_down(loop, last, last.timer_slot)
end

--- Returns the wait for the top timer if its key still matches that wait. Otherwise updates the key to the task's
--- current wait (or removes the task if it has no timed wait) and returns nil. Requires at least one timer.
local function trued(loop: Loop): Wait?
  local task = assert(loop.timers[1])
  local w = task.parked
  local at = if w ~= nil then w.at else nil end
  if w == nil or at == nil then
    timer_drop(loop, task)
    return nil
  end
  if w.seq == task.timer_seq then return w end
  task.timer_at, task.timer_seq = at, w.seq
  timer_down(loop, task, 1)
  return nil
end

--- Returns the earliest active deadline, or nil if no wait has a timeout.
local function nearest(loop: Loop): integer?
  while loop.timer_count > 0 do
    local w = trued(loop)
    if w ~= nil then return w.at end
  end
  return nil
end

--- Removes `fd` (which has no waits and is not in epoll) from the watched map and saves its entry for reuse. Does
--- nothing if `fd` is already forgotten: a finalizer closing `fd` can run before this body, and saving an entry twice
--- would alias two descriptors.
local function forget(loop: Loop, fd: integer, entry: Watched)
  if loop.watched[fd] ~= entry then return end
  loop.watched[fd] = nil
  if #loop.spare < SPARE_MOST then loop.spare[#loop.spare + 1] = entry end
end

--- Removes `fd` (which has no active waits) from the epoll set while the descriptor still refers to the registered
--- file, and forgets it. The last wait removes it immediately unless its owner notifies the run on close ([`leave`]);
--- otherwise closing and reusing the descriptor number would leave epoll watching the old file. If `fd` is already
--- closed, epoll at most retains the old file under a tag the run ignores ([`epoll_ready`]). A forked child leaves
--- its parent's epoll set alone ([`epoll_of`]).
local function epoll_drop(loop: Loop, fd: integer, entry: Watched)
  if entry.refused == true then
    entry.refused = nil
    loop.refused = loop.refused - 1
  end
  local added = entry.added ~= nil
  entry.added = nil
  forget(loop, fd, entry)
  local epoll = loop.epoll
  if added and epoll >= 0 and loop.epoll_pid == sys.getpid() then
    local _, _, _ = sys.epoll_ctl(epoll, "del", fd, 0, 0)
  end
end

--- Adds `watch` (with `fd` and `mask` set) to its descriptor's watch list and includes `mask` in the polled events.
--- Allocations happen before updating counts so an out-of-memory error leaves no half-added watch.
local function enter(loop: Loop, watch: Watch)
  local fd, mask = watch.fd, watch.mask
  local entry = loop.watched[fd]
  if entry == nil then
    entry = table.remove(loop.spare) or { watches = {}, count = 0, events = 0, tag = 0 }
    loop.watched[fd] = entry
  end
  local count = entry.count
  local index = count + 1
  local events = if count == 0 then mask else entry.events | mask end
  -- A descriptor already in epoll with these exact events needs no update.
  if entry.added ~= events and loop.epoll_none ~= true then loop.dirty[fd] = true end
  entry.watches[index] = watch
  if count == 0 then
    loop.waited = loop.waited + 1
  else
    local masks: mut {integer:integer} = entry.masks or { [assert(entry.watches[1]).mask] = 1 }
    masks[mask] = (masks[mask] or 0) + 1
    entry.masks = masks
  end
  watch.index, entry.count, entry.events = index, index, events
end

--- Removes `watch` from its descriptor's watch list, and stops polling the descriptor when no watches remain. A
--- descriptor whose owner notifies on close stays in the epoll set for its next wait; an event in the meantime
--- ([`epoll_ready`]) or a close removes it. Only a wait ended by an event leaves it in epoll, because only then is
--- the set known to watch this file rather than a closed one.
local function leave(loop: Loop, watch: Watch)
  local fd = watch.fd
  local entry = assert(loop.watched[fd], "poll: a descriptor stays watched until its last watch leaves")
  local watches = entry.watches
  local left = entry.count - 1
  entry.count = left
  if left == 0 then
    watches[1] = nil
    loop.waited = loop.waited - 1
    local w = watch.wait
    if w.owned ~= true or w.hit ~= true or entry.added == nil then epoll_drop(loop, fd, entry) end
    return
  end
  local last = assert(watches[left + 1])
  watches[watch.index], last.index = last, watch.index
  watches[left + 1] = nil
  local masks = assert(entry.masks, "poll: masks are counted while a descriptor has two waits or more")
  local events: integer
  if left == 1 then
    entry.masks = nil
    events = assert(watches[1]).mask
  else
    local same = assert(masks[watch.mask], "poll: a watch's mask is counted while it is entered") - 1
    if same > 0 then
      masks[watch.mask] = same
      return
    end
    masks[watch.mask] = nil
    events = 0
    for mask in pairs(masks) do
      events = events | mask
    end
  end
  if events ~= entry.events and loop.epoll_none ~= true then loop.dirty[fd] = true end
  entry.events = events
end

--- Removes a join wait from the target task's joiners while preserving order.
local function unjoin(w: Wait)
  local joiners = assert(w.joined).joiners
  for i = #joiners, 1, -1 do
    if joiners[i] == w then
      table.remove(joiners, i)
      return
    end
  end
end

--- Removes a notifier wait from its slot without shifting other waiters, so order is preserved and each removal takes
--- constant time.
local function ungate(w: Wait)
  local gate, slot = assert(w.gate), w.slot
  if slot ~= nil and gate.waiters[slot] == w then
    gate.waiters[slot] = nil
    gate.count = gate.count - 1
  end
end

--- Marks `w` done, removing it from polled descriptors and from any still-running task's joiners. Its task stays in
--- the timer heap ([`trued`]).
local function finish(loop: Loop, w: Wait)
  w.done = true
  local joined = w.joined
  -- An ended task is marked ended before walking and waking its joiners, so this check avoids mutating the list
  -- during iteration.
  if joined ~= nil and not joined.ended then unjoin(w) end
  if w.gate ~= nil then ungate(w) end
  local watch, watches = w.watch, w.watches
  if watch ~= nil then
    w.watch = nil
    leave(loop, watch)
  elseif watches ~= nil then
    -- Clear watches first: a finalizer running before `leave` can kill the task and finish `w` again.
    w.watches = nil
    for _, each in ipairs(watches) do
      leave(loop, each)
    end
  end
end

--- Wakes `w` at most once and queues its task to resume. The wait succeeds if `why` is "", and fails with `why`
--- otherwise.
local function wake(loop: Loop, w: Wait, why: string, notice?: NotifierState)
  if w.done == true then return end
  finish(loop, w)
  local task = w.task
  task.parked = nil
  task.woken_why, task.notice = why, notice
  local queue = loop.ready
  queue[#queue + 1] = task
end

--- Error suffix explaining where to call functions that require an active [`Poll.run`].
local OUTSIDE = ": call it in the function `Poll.run(main)` runs, or in a task that function spawns"

--- Returns the task for the calling coroutine. Raises at `level` if there is none: outside [`Poll.run`], in a
--- coroutine that a task created, or while the run closes its tasks.
local function current(what: string, level: integer): State
  local loop = ongoing.loop
  if loop == nil then error("poll: " .. what .. " outside Poll.run" .. OUTSIDE, level + 1) end
  if loop.closing == true then
    error("poll: " .. what .. " while Poll.run closes its tasks", level + 1)
  end
  local task = loop.tasks[coroutine.running()]
  if task == nil then error("poll: " .. what .. " outside a task's own coroutine", level + 1) end
  if task.killed then error("poll: " .. what .. " while its task is killed", level + 1) end
  return task
end

--- Parks `task` in `w`, once `w` is registered with what can end it, and returns what ended it. A cancelled task
--- still yields and wakes at once, so a task waiting in a loop lets other tasks run. Cancellation is checked here,
--- after `w` is registered, because a finalizer may run while registering `w` and cancel or notify the task.
local function settle_in(task: State, w: Wait): boolean, string
  if w.done ~= true then
    task.parked = w
    if task.cancelled and task.shields == 0 then wake(task.loop, w, Poll.CANCELLED) end
  end
  task.waiting = true
  coroutine.yield()
  -- The run clears `waiting` before resuming a task ([`step`]). If `waiting` is still set, other code resumed the
  -- task.
  local strayed = task.waiting
  task.waiting = false
  if strayed or w.done ~= true then error("poll: a task was resumed other than by Poll.run", 2) end
  local why = task.woken_why
  if why == "" then return true, "" end
  return false, why
end

--- Has `task` wait in `w`, bounded by `timeout_ns`, and returns what ends
--- it.
local function park(task: State, w: Wait, timeout_ns: integer?): boolean, string
  local loop = task.loop
  local seq = loop.seq + 1
  loop.seq, w.seq = seq, seq
  if timeout_ns ~= nil then
    local at = Clock.monotonic_ns() + timeout_ns
    w.at = at
    timer_by(loop, task, at, seq)
  end
  local w_fds = w.fds
  if w_fds ~= nil then
    local watches: mut {Watch} = {}
    w.watches = watches
    local masks = assert(w.masks)
    for place, fd in ipairs(w_fds) do
      local watch: Watch = { wait = w, fd = fd, mask = Array.at(masks, place), place = place, index = 0 }
      enter(loop, watch)
      -- A finalizer ended `w` on an earlier descriptor; nothing else removes `watch` yet.
      if w.done == true then
        leave(loop, watch)
        break
      end
      watches[#watches + 1] = watch
    end
  end
  return settle_in(task, w)
end

--- Has `task` wait on `fd` for `events`, like [`park`]. Nearly every read uses this wait, so `task` creates its
--- records on the first call and reuses them.
local function park_on(task: State, fd: integer, events: integer, timeout_ns: integer?, owned: boolean): boolean, string
  local loop = task.loop
  local seq = loop.seq + 1
  loop.seq = seq
  local watch = task.watch
  if watch == nil then
    watch = { wait = { task = task, seq = seq }, fd = fd, mask = events, place = 0, index = 0 }
    task.watch = watch
  end
  local w = watch.wait
  w.seq, w.owned, w.at, w.hit, w.done = seq, owned, nil, nil, nil
  -- Set the timer before [`enter`]. If [`enter`] runs out of memory, the next wait fixes the timer key, whereas a
  -- leftover watch would be entered twice.
  if timeout_ns ~= nil then
    local at = Clock.monotonic_ns() + timeout_ns
    w.at = at
    timer_by(loop, task, at, seq)
  end
  watch.fd, watch.mask = fd, events
  enter(loop, watch)
  w.watch = watch
  return settle_in(task, w)
end

--- Ends a suspended `task` as `kill` specifies. Marks its wait done and removes its wakes from the ready queue so
--- nothing resumes it. Marks `task` as ended before raising any error from closing it.
local function close_task(task: State)
  task.killed = true
  local loop = task.loop
  local parked = task.parked
  if parked ~= nil then
    finish(loop, parked)
    task.parked = nil
  end
  timer_drop(loop, task)
  local queue = loop.ready
  for i = 1, #queue do
    if queue[i] == task then
      table.remove(queue, i)
      local lost = task.notice
      if lost ~= nil then lost:notify_one() end
      break
    end
  end
  local closed, err: boolean, any = coroutine.close(task.co)
  task.ended = true
  loop.tasks[task.co] = nil
  loop.live = loop.live - 1
  for _, w in ipairs(task.joiners) do
    wake(loop, w, Poll.CANCELLED)
  end
  if not closed then error(err, 0) end
end

--- What a run keeps of a task, which `spawn` returns.
local class State is Poll.Task
  co: Coroutine
  --- The run the task belongs to. A handle kept after the run ends behaves like an ended task.
  loop: Loop
  --- Set while the task is yielded in one of this module's waits, until the run resumes it.
  mut waiting: boolean
  mut ended: boolean
  --- Set when the task is killed, or when a failed run closes it while waiting.
  mut killed: boolean
  mut cancelled: boolean
  --- Number of active [`Poll.shielded`] calls on the task. While nonzero, cancellation does not wake its waits.
  mut shields: integer
  mut parked?: Wait
  --- The task's reusable watch for single-descriptor waits, created on its first such wait.
  mut watch?: Watch
  --- The task's slot in the run's timers (0 when not scheduled) and its key there.
  mut timer_slot: integer
  mut timer_at: integer
  mut timer_seq: integer
  --- Why the task's wait failed once the task is in `ready`, or "" if the wait succeeded.
  mut woken_why: string
  --- The notifier whose [`notify_one`] woke this task. If the task ends before resuming, it passes the notice to the
  --- next waiter.
  mut notice?: NotifierState
  joiners: mut {Wait}

  function join(self, timeout_ns?: integer): (true) | (nil, Failure)
    local task = current("Task:join", 2)
    Poll.checked_ns(timeout_ns, "poll", "timeout_ns", 2)
    if self.killed then return nil, Failure.of_words(Poll.CANCELLED) end
    if self.ended or self.loop ~= ongoing.loop then return true end
    if self == task then error("poll: a task cannot join itself", 2) end
    local w: Wait = { task = task, seq = 0, joined = self }
    self.joiners[#self.joiners + 1] = w
    local ok, why = park(task, w, timeout_ns)
    return answered(ok, why)
  end

  function has_ended(self): boolean
    return self.ended or self.loop ~= ongoing.loop
  end

  function cancel(self)
    if self.loop ~= ongoing.loop or self.ended or self.cancelled then return end
    self.cancelled = true
    local parked = self.parked
    if parked ~= nil and self.shields == 0 then wake(self.loop, parked, Poll.CANCELLED) end
  end

  function kill(self)
    if self.loop ~= ongoing.loop or self.ended then return end
    if self == current("Task:kill", 2) then error("poll: a task cannot kill itself", 2) end
    close_task(self)
  end
end

--- Wakes `w`, which is already removed from its notifier's waiters so `wake` does not search for it.
local function notice(w: Wait, one?: NotifierState)
  w.gate = nil
  wake(w.task.loop, w, "", one)
end

--- Moves the waits of `notifier` down to the slots from 1, in their order.
local function pack(notifier: NotifierState)
  local packed: mut {integer: Wait} = {}
  local count = 0
  for slot = notifier.first, notifier.last do
    local w = notifier.waiters[slot]
    if w ~= nil then
      count = count + 1
      packed[count] = w
    end
  end
  -- Update each wait's `slot` only after building `packed`. If growing `packed` runs out of memory, the old list
  -- remains valid.
  for slot = 1, count do
    assert(packed[slot]).slot = slot
  end
  notifier.waiters, notifier.first, notifier.last = packed, 1, count
end

--- What a run keeps of a notifier, which [`Poll.notifier`] returns.
local class NotifierState is Poll.Notifier
  loop: Loop
  --- Waiting tasks indexed by slot, oldest first, with `count` entries from `first` to `last`. A wait that ends
  --- leaves its slot empty.
  mut waiters: mut {integer: Wait}
  mut first: integer
  mut last: integer
  mut count: integer

  function wait(self, timeout_ns?: integer): (true) | (nil, Failure)
    local task = current("Notifier:wait", 2)
    Poll.checked_ns(timeout_ns, "poll", "timeout_ns", 2)
    if self.loop ~= ongoing.loop then
      error("poll: Notifier:wait on a notifier of another run", 2)
    end
    -- Compact the table once most slots are empty, keeping the slot range within a few times the peak number of
    -- waiters.
    if self.last - self.first >= 2 * self.count + 16 then pack(self) end
    local slot = self.last + 1
    local w: Wait = { task = task, seq = 0, gate = self, slot = slot }
    self.waiters[slot] = w
    self.last, self.count = slot, self.count + 1
    local ok, why = park(task, w, timeout_ns)
    return answered(ok, why)
  end

  function notify_one(self)
    -- Check `count` first because most notifications find no waiters, such as a channel's `send` notifying on every
    -- item.
    if self.count == 0 then return end
    local loop = self.loop
    if loop ~= ongoing.loop or loop.closing == true then return end
    for slot = self.first, self.last do
      local longest = self.waiters[slot]
      if longest ~= nil then
        self.waiters[slot] = nil
        self.first, self.count = slot + 1, self.count - 1
        notice(longest, self)
        return
      end
    end
  end

  function notify_all(self)
    if self.loop ~= ongoing.loop or running().closing == true then return end
    local woken, first, last = self.waiters, self.first, self.last
    self.waiters, self.first, self.last, self.count = {}, 1, 0, 0
    for slot = first, last do
      local w = woken[slot]
      if w ~= nil then notice(w) end
    end
  end

  function waiting(self): integer
    if self.loop ~= ongoing.loop then return 0 end
    return self.count
  end
end

--- A run's state while [`Poll.run`] runs; nil otherwise.
local record Loop
  tasks: mut {Coroutine: State}
  mut live: integer
  --- Tasks ready to resume, each listed once. A task parks in one wait, which wakes it once and stores the result on
  --- the task.
  mut ready: mut {State}
  --- Every descriptor waited on, and those the epoll set still holds.
  watched: mut {integer:Watched}
  --- How many of `watched` are waited on.
  mut waited: integer
  --- Reusable empty `watched` entries whose last wait finished. Reusing them avoids allocating tables for the common
  --- single-descriptor wait.
  spare: mut {Watched}
  --- The tasks whose waits have a limit, a heap from 1 to `timer_count` ([`timer_by`]).
  timers: mut {integer: State}
  mut timer_count: integer
  mut seq: integer
  --- The task last resumed, which is the running task while one is active.
  mut resumed?: State
  --- When the task running now first called [`Waits.give_way`] since it was
  --- resumed; nil before it does.
  mut held_since?: integer
  --- Set while the run closes its tasks, when nothing may start or wait.
  mut closing?: boolean
  --- On Linux, the epoll descriptor for this run, created on the first poll and closed when the run ends (unless the
  --- program took over its descriptor number). Epoll makes each poll scale with ready descriptors rather than all
  --- watched descriptors, such as idle open connections. Holds -1 before creation or when epoll is unavailable, as on
  --- macOS where [`poll_once`] uses [`sys.poll`]. Never nil, so updating it never allocates memory.
  mut epoll: integer
  --- Extra epoll descriptors created when an epoll descriptor collided with a watched descriptor number
  --- ([`epoll_of`]). Each closes when the run ends at the latest, like `epoll`, or holds -1 when unused.
  epoll_held: mut {integer:integer}
  --- PID of the process that created `epoll`. A child forked during the run would otherwise share the instance, so it
  --- creates its own.
  mut epoll_pid?: integer
  --- Whether `epoll_create` failed: the run polls with poll(2) from then on.
  mut epoll_none?: boolean
  --- True if the epoll set may hold descriptors the run does not watch, because an update failed or epoll reported an
  --- unexpected tag. The next poll recreates the epoll set ([`epoll_of`]).
  mut epoll_stale?: boolean
  --- Last tag assigned when adding a descriptor to `epoll`. Each add increments it, wrapping past 2^32 - 1. This
  --- distinguishes events for the current descriptor from a reused descriptor closed while still in the set.
  mut tags: integer
  --- Descriptors whose waits changed since the last [`epoll_sync`]. A wait that starts and ends between two polls
  --- costs epoll nothing.
  mut dirty: mut {integer:boolean}
  --- Count of `watched` descriptors that epoll refused. While nonzero, the run uses poll(2), which reports them
  --- immediately.
  mut refused: integer
end

local function began_first(a: Wait, b: Wait): boolean
  return a.seq < b.seq
end

--- Wakes each of `hits` as ready, in the order they began.
local function wake_hits(loop: Loop, hits: mut {Wait})
  if #hits > 1 then table.sort(hits, began_first) end
  for _, w in ipairs(hits) do
    wake(loop, w, "")
  end
end

--- Raises "`module`: `name` must be ..." unless `value` is nil or an integer from 0 to [`Poll.MOST_NS`]. `level` is
--- the stack level as `error` takes it in the caller (1 is the caller, 2 its caller). `module` is the reader ("net")
--- and `name` is the argument or field ("timeout_ns"), so a bad `timeout_ns` is named where it is read.
function Poll.checked_ns(value: any, module: string, name: string, level: integer)
  if value == nil then return end
  if not (value is integer and value >= 0 and value <= Poll.MOST_NS) then
    error(module .. ": " .. name .. " must be nil or an integer from 0 to " .. tostring(Poll.MOST_NS),
      level + 1)
  end
end

--- Returns the task for the calling coroutine when a wait can also proceed without one. Returns nil outside a run, in
--- a coroutine a task created, or when the task cannot yield (such as in a finalizer). Raises at `level` if the run
--- is closing its tasks or the task is killed, because nothing may wait in a `<close>` handler.
local function waiting_task(what: string, level: integer): State?
  local active = ongoing.loop
  if active == nil then return nil end
  local task = active.tasks[coroutine.running()]
  if task == nil then return nil end
  if active.closing == true then
    error("poll: " .. what .. " while Poll.run closes its tasks", level + 1)
  end
  if task.killed then error("poll: " .. what .. " while its task is killed", level + 1) end
  if not coroutine.isyieldable() then return nil end
  return task
end

--- Checks a descriptor: the caller's `fd`, or `fds[place]`, raising at
--- `level` above this function's caller.
local function checked_fd(fd: any, name: string, level: integer)
  if not (fd is integer and fd >= 0 and fd <= MOST_FD) then
    error("poll: " .. name .. " must be a descriptor", level + 1)
  end
end

--- Checks a mask of POLL* events, as [`checked_fd`] does.
local function checked_events(mask: any, name: string, level: integer)
  if not (mask is integer and mask >= 0 and mask <= 0x7fff) then
    error("poll: " .. name .. " must be a mask of POLL* events", level + 1)
  end
end

--- Returns `timeout_ns` as [`sys.poll`] and the raw socket calls take it: whole milliseconds rounded up, or -1 for no
--- limit. Rounding up ensures a wait with time left never polls for no time. Expects `timeout_ns` to be checked with
--- [`Poll.checked_ns`].
function Poll.milliseconds(timeout_ns: integer?): integer
  if timeout_ns == nil then return -1 end
  return Clock.ceil(timeout_ns, MS)
end

--- Holds the thread in [`sys.poll`] until one of `fds` matches its mask in `masks`, `timeout_ns` passes, or the
--- innermost guard has an unread signal. Returns the ready events for each descriptor by index, or nil and a reason
--- ([`Poll.TIMEOUT`], [`Poll.INTERRUPTED`], or the poll error). If an unrelated signal ends [`sys.poll`] early with
--- nothing ready, the wait continues.
local function held_wait(fds: {integer}, masks: {integer}, timeout_ns: integer?): {integer}?, string
  local deadline = Clock.deadline(timeout_ns)
  -- The wait also ends when the innermost guard catches a signal, like the core's own waits, woken by the guards'
  -- wake pipe. While a run is active (in an unyieldable task, a task-created coroutine, or while closing tasks), do
  -- not drain that pipe or a task in `g:wait` would lose its wake. If stale bytes remain in the pipe with no new
  -- signal, poll the descriptors alone in slices and check between them.
  local drains = ongoing.loop == nil
  local sliced = false
  local count = #fds
  while true do
    if process.child_signal_caught() then return nil, Poll.INTERRUPTED end
    local wake_fd = if sliced then -1 else process.child_signal_fd() end
    local left = Clock.left(deadline)
    local ms = Poll.milliseconds(left)
    if sliced and process.child_signal_fd() >= 0 and (ms < 0 or ms > SIGNAL_SLICE_MS) then
      ms = SIGNAL_SLICE_MS
    end
    local polled, polled_masks = fds, masks
    if wake_fd >= 0 then
      local with, with_masks: mut {integer}, mut {integer} = {}, {}
      for place, fd in ipairs(fds) do
        with[#with + 1], with_masks[#with_masks + 1] = fd, Array.at(masks, place)
      end
      with[#with + 1], with_masks[#with_masks + 1] = wake_fd, sys.POLLIN
      polled, polled_masks = with, with_masks
    end
    local revents, trouble = sys.poll(polled, polled_masks, ms)
    if revents == nil then return nil, trouble end
    local had: mut {integer} = {}
    local any = false
    for place = 1, count do
      local happened = revents[place] or 0
      had[place] = happened
      if happened ~= 0 then any = true end
    end
    if any then return had, "" end
    if wake_fd >= 0 and (revents[count + 1] or 0) ~= 0 and not process.child_signal_caught() then
      -- These bytes are from an already-read signal. Drain them when no task can be waiting on the pipe; otherwise
      -- leave them and poll in slices.
      if drains then
        while true do
          local bytes, _ = sys.read(wake_fd, 512)
          if bytes == nil or #bytes < 512 then break end
        end
      else
        sliced = true
      end
    end
    if deadline ~= nil and Clock.monotonic_ns() >= deadline then return nil, Poll.TIMEOUT end
  end
end

--- Waits for `events` on `fd` through the current task, or with [`held_wait`] when not in a task.
local function wait_on(fd: integer, events: integer, timeout_ns: integer?,
                       what: string): boolean, string
  Poll.checked_ns(timeout_ns, "poll", "timeout_ns", 3)
  checked_fd(fd, "fd", 3)
  checked_events(events, "events", 3)
  local task = waiting_task(what, 3)
  if task ~= nil then
    return park_on(task, fd, events, timeout_ns, false)
  end
  local had, why = held_wait({ fd }, { events }, timeout_ns)
  if had == nil then return false, why end
  return true, ""
end

--- Waits until `fd` has any of `events` ([`sys.POLLIN`], [`sys.POLLOUT`]) or an error, for at most `timeout_ns`
--- nanoseconds (no limit when nil). Returns true when ready. Otherwise returns nil and a Failure of kind "timeout" if
--- `timeout_ns` passes, kind "cancelled" if the task is cancelled, or the reason `fd` cannot be waited on. In a task,
--- other tasks run meanwhile. Outside a task, the wait holds the thread and also ends when the innermost open
--- [`Signal.guard`] has an unread signal. It then returns nil and a Failure of kind "cancelled" with message
--- [`Poll.INTERRUPTED`], like [`cosmic.net`], [`cosmic.http`] and [`cosmic.child`], leaving the signal for the guard
--- to read. In a `<close>` handler of a task the run is ending (killed, or closed as the run fails), this raises,
--- like the other single-descriptor and notifier waits. [`Poll.ready`] and [`Clock.sleep`] hold the thread instead.
--- In a task, true does not promise that `fd` is ready. [`Poll.closing`] wakes a wait as though `fd` were ready, so
--- read or write without blocking (a nonblocking descriptor) and wait again on EAGAIN.
function Poll.wait(fd: integer, events: integer, timeout_ns?: integer): (true) | (nil, Failure)
  local ok, why = wait_on(fd, events, timeout_ns, "Poll.wait")
  return answered(ok, why)
end

--- Waits until `fd` can be read without waiting (data, the end of what the peer sends, a connection to accept, or an
--- error to read). Waits at most `timeout_ns` nanoseconds (no limit when nil). This is [`Poll.wait`] for
--- [`sys.POLLIN`].
function Poll.readable(fd: integer, timeout_ns?: integer): (true) | (nil, Failure)
  local ok, why = wait_on(fd, sys.POLLIN, timeout_ns, "Poll.readable")
  return answered(ok, why)
end

--- Waits until `fd` can be written without waiting, or has failed. Waits at most `timeout_ns` nanoseconds (no limit
--- when nil). This is [`Poll.wait`] for [`sys.POLLOUT`].
function Poll.writable(fd: integer, timeout_ns?: integer): (true) | (nil, Failure)
  local ok, why = wait_on(fd, sys.POLLOUT, timeout_ns, "Poll.writable")
  return answered(ok, why)
end

--- Returns the task of the running loop that the caller runs in, or nil.
local function own_task(): State?
  local loop = ongoing.loop
  if loop == nil or loop.closing == true then return nil end
  return loop.tasks[coroutine.running()]
end

--- Implements [`Poll.ready`] when no task can wait. Holds the thread in [`sys.poll`] until one of `fds` is ready or
--- `timeout_ns` has passed (no limit when nil). Polls again if a signal ends a poll early with nothing ready.
local function held_ready(fds: {integer}, events: {integer}, timeout_ns: integer?): ({integer}) | (nil, Failure)
  local deadline = Clock.deadline(timeout_ns)
  while true do
    local left = Clock.left(deadline)
    local revents, trouble = sys.poll(fds, events, Poll.milliseconds(left))
    if revents == nil then return nil, Failure.new(trouble) end
    for _, happened in ipairs(revents) do
      if happened ~= 0 then return revents end
    end
    if deadline ~= nil and Clock.monotonic_ns() >= deadline then
      return nil, Failure.of_words(Poll.TIMEOUT)
    end
  end
end

--- Waits until any of `fds` is ready for its mask of `events` ([`sys.POLLIN`], [`sys.POLLOUT`]), for at most
--- `timeout_ns` nanoseconds (no limit when nil), like [`sys.poll`]. Returns the events each descriptor had by its
--- index, including [`sys.POLLERR`] and [`sys.POLLHUP`] even when not requested. Returns nil and a Failure of kind
--- "timeout" if `timeout_ns` passes first (like [`Poll.readable`]), or of kind "cancelled" if the task is cancelled.
--- A descriptor that another module is about to close ([`Poll.closing`]) has [`sys.POLLNVAL`].
---
--- When no task can wait, it holds the thread in [`sys.poll`] for the same duration (like [`Clock.sleep`]) and
--- returns the same results. This applies outside a run, in a separate coroutine, in the `<close>` handler of a task
--- being killed, or while a run closes its tasks. A signal does not end the wait. A caller that wants to stop on a
--- signal watches the guards' wake pipe among `fds`. A module's cleanup, which must wait for a child even as its task
--- is killed, waits through this call wherever it runs.
function Poll.ready(fds: {integer}, events: {integer}, timeout_ns?: integer): ({integer}) | (nil, Failure)
  Poll.checked_ns(timeout_ns, "poll", "timeout_ns", 2)
  if #fds == 0 or #events ~= #fds then
    error("poll: Poll.ready takes one or more descriptors, and events for each", 2)
  end
  local watched, masks: mut {integer}, mut {integer} = {}, {}
  local answers: mut {integer: integer} = {}
  for i, fd in ipairs(fds) do
    local mask = events[i]
    checked_fd(fd, "fds[" .. tostring(i) .. "]", 2)
    checked_events(mask, "events[" .. tostring(i) .. "]", 2)
    local checked = assert(mask)
    watched[#watched + 1], masks[#masks + 1] = fd, checked
  end
  local task = own_task()
  if task == nil or task.killed or not coroutine.isyieldable() then
    return held_ready(watched, masks, timeout_ns)
  end
  local ok, why = park(task,
    { task = task, seq = 0, fds = watched, masks = masks, answers = answers }, timeout_ns)
  if not ok then return nil, Failure.of_words(why) end
  local had: mut {integer} = {}
  for place = 1, #watched do
    local answer = answers[place] or 0
    had[#had + 1] = answer
  end
  return had
end

--- Waits until any of `fds` is ready for its mask of `events` ([`sys.POLLIN`], [`sys.POLLOUT`]), for at most
--- `timeout_ns` nanoseconds (no limit when nil). This is [`Poll.wait`] for several descriptors, and returns the
--- events each descriptor had by its index, like [`Poll.ready`].
---
--- It fails like [`Poll.wait`]:
--- - with kind "timeout" if `timeout_ns` passes first,
--- - with kind "cancelled" if the task is cancelled, or
--- - for a caller that is not a task, with kind "cancelled" and [`Poll.INTERRUPTED`] if the innermost open
---   [`Signal.guard`] has caught an unread signal.
---
--- A caller racing several sockets, such as [`Net.dial`], stops on a signal just like one waiting on a single socket.
--- In a `<close>` handler of a task that the run is ending, it raises like [`Poll.wait`]. A cleanup that must wait
--- there calls [`Poll.ready`].
---
---     local had = assert(Poll.wait_any({ a, b }, { sys.POLLIN, sys.POLLIN }, Clock.seconds(1)))
---     if had[2] ~= 0 then print("b is ready") end
function Poll.wait_any(fds: {integer}, events: {integer}, timeout_ns?: integer): ({integer}) | (nil, Failure)
  Poll.checked_ns(timeout_ns, "poll", "timeout_ns", 2)
  if #fds == 0 or #events ~= #fds then
    error("poll: Poll.wait_any takes one or more descriptors, and events for each", 2)
  end
  local watched, masks: mut {integer}, mut {integer} = {}, {}
  for i, fd in ipairs(fds) do
    local mask = events[i]
    checked_fd(fd, "fds[" .. tostring(i) .. "]", 2)
    checked_events(mask, "events[" .. tostring(i) .. "]", 2)
    watched[#watched + 1], masks[#masks + 1] = fd, assert(mask)
  end
  local task = waiting_task("Poll.wait_any", 2)
  if task == nil then
    local had, why = held_wait(watched, masks, timeout_ns)
    if had == nil then return nil, Failure.of_words(why) end
    return had
  end
  local answers: mut {integer: integer} = {}
  local ok, why = park(task,
    { task = task, seq = 0, fds = watched, masks = masks, answers = answers }, timeout_ns)
  if not ok then return nil, Failure.of_words(why) end
  local had: mut {integer} = {}
  for place = 1, #watched do
    had[#had + 1] = answers[place] or 0
  end
  return had
end

--- Waits `ns` nanoseconds (at most [`Poll.MOST_NS`]) while other tasks run. Returns true once the time passes, or nil
--- and a Failure of kind "cancelled" if the task is cancelled first. [`Clock.sleep`] calls this through
--- [`Waits.delay`]; raised errors blame the caller.
local function delay(ns: integer): (true) | (nil, Failure)
  local task = current("Clock.sleep", 4)
  local ok, why = park(task, { task = task, seq = 0, expiry_ok = true }, ns)
  return answered(ok, why)
end

--- Returns a new notifier for tasks in the running [`Poll.run`] to wait on and notify (see [`Poll.Notifier`]). Raises
--- outside a run.
function Poll.notifier(): Poll.Notifier
  local ongoing_loop = ongoing.loop
  if ongoing_loop == nil then error("poll: Poll.notifier outside Poll.run" .. OUTSIDE, 2) end
  local notifier: NotifierState = { loop = ongoing_loop, waiters = {}, first = 1, last = 0, count = 0 }
  return notifier
end

--- Implementation of [`Poll.waiters`]: holds a notifier created for each waiting task.
local class WaitersState is Poll.Waiters
  outside: string
  --- In the order they began to wait, which is the order they are woken in.
  queue: mut {Poll.Notifier}

  function wait(self, timeout_ns?: integer): (true) | (nil, Failure)
    if timeout_ns == 0 then return nil, Failure.of_words(Poll.TIMEOUT) end
    if not Poll.in_task() then return nil, Failure.new(self.outside) end
    local notifier = Poll.notifier()
    self.queue[#self.queue + 1] = notifier
    local ok, why = notifier:wait(timeout_ns)
    for i, waiting in ipairs(self.queue) do
      if waiting == notifier then
        table.remove(self.queue, i)
        break
      end
    end
    if ok == nil then return nil, why end
    return true
  end

  function wake(self)
    for _, notifier in ipairs(self.queue) do
      notifier:notify_all()
    end
  end
end

--- Returns a new [`Poll.Waiters`] with no waiting tasks. Waiting outside a task fails with the message `outside`,
--- which says what the caller cannot do there.
function Poll.waiters(outside: string): Poll.Waiters
  local made: WaitersState = { outside = outside, queue = {} }
  return made
end

--- Implementation of [`Poll.lock`]: queues tasks waiting for the turn in arrival order.
local class LockState is Poll.Lock
  outside: string
  mut held: boolean
  queue: mut {Poll.Notifier}
  --- The waiter given the turn until its task runs and takes it. The lock stays held meanwhile so no later caller can
  --- cut ahead.
  mut given?: Poll.Notifier

  function acquire(self): (true) | (nil, Failure)
    if not self.held then
      self.held = true
      return true
    end
    if not Poll.in_task() then return nil, Failure.new(self.outside) end
    local turn = Poll.notifier()
    local taken = false
    -- Created before the turn is queued so a refused allocation leaves nothing in the queue. A task killed after
    -- receiving the turn hands it on.
    local _ <close> = Defer.new(function()
      if taken then return end
      if self.given == turn then
        self:release()
        return
      end
      for i, each in ipairs(self.queue) do
        if each == turn then
          table.remove(self.queue, i)
          return
        end
      end
    end)
    self.queue[#self.queue + 1] = turn
    while self.given ~= turn do
      local ok, why = turn:wait()
      if not ok then return nil, why end
    end
    self.given, taken = nil, true
    return true
  end

  function release(self)
    if not self.held then error("poll: Lock.release of a lock no one holds", 2) end
    local first = table.remove(self.queue, 1)
    self.given = first
    if first == nil then
      self.held = false
    else
      first:notify_one()
    end
  end
end

--- Returns an unlocked [`Poll.Lock`]. Outside a task, [`Lock.acquire`] on a held lock fails with the message
--- `outside`.
function Poll.lock(outside: string): Poll.Lock
  local made: LockState = { outside = outside, held = false, queue = {}, given = nil }
  return made
end

--- What [`Poll.flight`] makes.
local class FlightState is Poll.Flight
  waiters: Poll.Waiters
  --- Number of callers currently doing the work. Exceeds one only when a caller that could not wait started it.
  mut doing: integer

  function under_way(self): boolean
    return self.doing > 0
  end

  function wait_out(self): (true) | (nil, Failure)
    if self.doing == 0 then return true end
    return self.waiters:wait()
  end

  function begin(self): Defer
    local ended = false
    local closer = Defer.new(function()
      if ended then return end
      ended = true
      self.doing = self.doing - 1
      if self.doing == 0 then self.waiters:wake() end
    end)
    self.doing = self.doing + 1
    return closer
  end
end

--- Returns a [`Poll.Flight`] with no work under way. Outside a task, [`Flight.wait_out`] while work is under way
--- fails with the message `outside`.
function Poll.flight(outside: string): Poll.Flight
  local made: FlightState = { waiters = Poll.waiters(outside), doing = 0 }
  return made
end

--- Creates a new task running `fn`, ready to run.
local function start(fn: function()): Poll.Task
  local loop = running()
  local state: State = {
    co = coroutine.create(fn), loop = loop, waiting = false,
    ended = false, killed = false, cancelled = false, shields = 0, parked = nil, joiners = {},
    woken_why = "", notice = nil, watch = nil, timer_slot = 0, timer_at = 0, timer_seq = 0 }
  loop.tasks[state.co] = state
  loop.live = loop.live + 1
  local queue = loop.ready
  queue[#queue + 1] = state
  return state
end

--- A [`Poll.shielded`] call's hold on its task, let go as the call
--- returns or raises, or as its task is closed.
local class Shielding
  task: State

  function __close(self)
    self.task.shields = self.task.shields - 1
  end
end

--- Calls `fn` in the calling task with its waits shielded from cancellation. A cancel arriving during `fn` does not
--- wake current waits or later waits started by `fn`. Each wait continues normally. Once `fn` returns, the task's
--- next wait fails as "cancelled" immediately, as for any cancelled task.
---
--- Use this for cleanup that must wait (such as ending a child or letting a peer read its last bytes) while other
--- tasks run. A kill still ends the task, and a failed run still closes it, while it waits in `fn`. If `fn` never
--- returns, only those can end the task. If `fn` raises, this call raises the same error.
function Poll.shielded(fn: function())
  local task = current("Poll.shielded", 2)
  -- Created before incrementing the count so a refused allocation leaves it unchanged.
  local _held <close>: Shielding = { task = task }
  task.shields = task.shields + 1
  fn()
end

--- Starts `fn` as a task of its own, run once the calling task waits.
function Poll.spawn(fn: function()): Poll.Task
  current("Poll.spawn", 2)
  return start(fn)
end

--- Ends every task where it waits, closing its pending `<close>` variables, and marks each as ended so any handle
--- kept past the run reflects that. Errors raised by `<close>` handlers are dropped because the run is already ending
--- with its own error.
local function close_all()
  running().closing = true
  local cos: mut {Coroutine} = {}
  for co in pairs(running().tasks) do
    cos[#cos + 1] = co
  end
  for _, co in ipairs(cos) do
    local task = assert(running().tasks[co], "poll: a task stays in tasks until it ends")
    task.ended, task.killed, task.parked = true, true, nil
    if coroutine.status(co) == "suspended" then
      local _, _ = coroutine.close(co)
    end
  end
end

--- Resumes `task`, whose wait returns by its `woken_why`, and settles what it did next: ended, parked in a wait, or
--- raised.
local function step(task: State)
  local loop = task.loop
  loop.held_since, loop.resumed, task.waiting = nil, task, false
  local resumed, err: boolean, any = coroutine.resume(task.co)
  if not resumed then
    -- The stack the error was raised from is the task's, which resume
    -- leaves in place until the coroutine is closed.
    -- A message that already carries a stack keeps its own. The trace
    -- can fail (no memory for it), and the close below must still run.
    if err is string and not err:find("\nstack traceback:", 1, true) then
      local traced, text = pcall(errors.trace_of, task.co, err)
      if traced then
        local _, _ = coroutine.close(task.co)
        error(text, 0)
      end
    end
    -- resume leaves a coroutine that raised with its `<close>` variables
    -- open: close returns the error again, which is already in hand.
    local _, _ = coroutine.close(task.co)
    error(err, 0)
  end
  if task.waiting then return end
  if coroutine.status(task.co) ~= "dead" then
    error("poll: a task yielded other than through cosmic.poll", 0)
  end
  task.ended = true
  loop.tasks[task.co] = nil
  loop.live = loop.live - 1
  timer_drop(loop, task)
  for _, w in ipairs(task.joiners) do
    wake(loop, w, "")
  end
end

--- Returns how long the next `poll` may wait in milliseconds (as [`sys.poll`] expects), rounded up so a wait with
--- time left never polls for 0. Returns 0 when a task is ready, the time until the nearest timer wait, or -1 for no
--- limit.
---
--- The value may be shorter if the nearest timer's task has moved to a later wait ([`trued`]). In that case, the run
--- checks again sooner than required. The value is exact when no descriptor is waited on, so the run can detect that
--- nothing can wake it, and when a test controls the clock, which advances by the returned duration.
local function next_timeout(loop: Loop): integer
  if #loop.ready > 0 then return 0 end
  if loop.waited == 0 or sys.clock_gettime ~= host_clock then local _ = nearest(loop) end
  if loop.timer_count == 0 then return -1 end
  local left = assert(loop.timers[1]).timer_at - Clock.monotonic_ns()
  if left <= 0 then return 0 end
  return math.min(Clock.ceil(left, MS), Clock.ceil(Poll.MOST_NS, MS))
end

--- Syncs the run's epoll set `epoll` with the waits on each descriptor in `dirty`: adds newly watched descriptors and
--- updates those whose events changed. A failed update marks the set stale.
local function epoll_sync(loop: Loop, epoll: integer)
  local dirty = loop.dirty
  if next(dirty) == nil then return end
  -- Use a new table for what a finalizer marks during the walk, because adding a key to the table being walked can
  -- break iteration.
  loop.dirty = {}
  for fd in pairs(dirty) do
    local entry = loop.watched[fd]
    if entry ~= nil and entry.count > 0 then
      local want = entry.events
      if entry.added == nil then
        local tag = loop.tags % 0xFFFFFFFF + 1
        loop.tags = tag
        local ok, _, _ = sys.epoll_ctl(epoll, "add", fd, want, tag)
        if loop.watched[fd] ~= entry then
          -- A finalizer run before the call ended the last wait: the entry is another descriptor's to take.
          if ok then local _, _, _ = sys.epoll_ctl(epoll, "del", fd, 0, 0) end
        else
          if ok then entry.added, entry.tag = want, tag end
          local refused = entry.refused == true
          if ok == refused then
            entry.refused = not ok
            loop.refused = loop.refused + (if ok then -1 else 1 end)
          end
        end
      elseif entry.added ~= want then
        local ok, _, _ = sys.epoll_ctl(epoll, "mod", fd, want, entry.tag)
        if ok then
          if loop.watched[fd] == entry then entry.added = want end
        else
          loop.epoll_stale = true
        end
      end
    end
  end
end

--- Whether anything waits on `fd`.
local function waited_on(loop: Loop, fd: integer): boolean
  local entry = loop.watched[fd]
  return entry ~= nil and entry.count > 0
end

--- Returns a new epoll instance, or -1 if one cannot be created.
local function epoll_new(): integer
  local fd, _, _ = sys.epoll_create()
  return fd or -1
end

--- Returns the run's epoll set synced with the run's waits, or nil if there is none ([`Loop`]'s `epoll`).
---
--- Each descriptor closed or reused for another file since the last poll ([`process.epoll_closed`]) is removed and
--- re-added. A new file on that descriptor is then watched, while a closed descriptor is refused and polled with
--- poll(2), which returns POLLNVAL for it.
---
--- The set is recreated on first use, when it may hold descriptors the run does not watch, when more descriptors were
--- closed than tracked, or when another process created it. A child forked during the run shares the parent's
--- instance, so it leaves the parent's instance untouched and creates its own.
local function epoll_of(loop: Loop): integer?
  if loop.epoll_none == true then return nil end
  local epoll = loop.epoll
  -- If the program closed the epoll descriptor or replaced it with `dup2`, the run must not close it. When more
  -- closes happen than are tracked, the run cannot tell whether that happened, so it drops its descriptor rather than
  -- risk closing the program's.
  local closed = process.epoll_closed(epoll)
  if closed == false then loop.epoll, epoll = -1, -1 end
  local pid = sys.getpid()
  if epoll >= 0 and loop.epoll_stale ~= true and loop.epoll_pid == pid then
    if not closed is boolean then
      for _, fd in ipairs(closed) do
        local entry = loop.watched[fd]
        if entry ~= nil and entry.added ~= nil then
          entry.added = nil
          if entry.count > 0 then loop.dirty[fd] = true else forget(loop, fd, entry) end
          -- Fails if the descriptor is closed or refers to a file not in the set. If the original file is still open
          -- elsewhere, it stays in the set and its events arrive under an unknown tag.
          local _, _, _ = sys.epoll_ctl(epoll, "del", fd, 0, 0)
        end
      end
    end
    epoll_sync(loop, epoll)
    if loop.epoll_stale ~= true then return epoll end
  end
  if epoll >= 0 then
    loop.epoll = -1
    local _ = process.epoll_end(epoll)
  end
  -- Store each instance immediately, with nothing between that can be refused memory, so a run that ends here still
  -- closes it.
  loop.epoll_pid, loop.epoll_stale = pid, true
  loop.epoll = epoll_new()
  -- A descriptor closed while waited on must poll as closed, as poll(2) reports. If the new epoll instance reuses
  -- such a descriptor, create another and hold the previous ones until done so none gets the same number.
  local held, count = loop.epoll_held, 0
  while loop.epoll >= 0 and waited_on(loop, loop.epoll) do
    count = count + 1
    -- The place first, as it alone may be refused memory.
    held[count] = -1
    held[count], loop.epoll = loop.epoll, -1
    loop.epoll = epoll_new()
  end
  for place = 1, count do
    local fd = assert(held[place])
    held[place] = -1
    local _ = process.epoll_end(fd)
  end
  local made = loop.epoll
  if made < 0 then
    loop.epoll_none, loop.dirty = true, {}
    return nil
  end
  loop.epoll_stale = nil
  local idle: mut {integer:Watched} = {}
  loop.refused, loop.dirty = 0, {}
  for fd, entry in pairs(loop.watched) do
    entry.added, entry.refused = nil, nil
    if entry.count > 0 then loop.dirty[fd] = true else idle[fd] = entry end
  end
  -- After the walk: a finalizer run before a `forget` must find no entry still marked refused.
  for fd, entry in pairs(idle) do
    forget(loop, fd, entry)
  end
  epoll_sync(loop, made)
  return made
end

--- Adds to `hits` each wait on `entry`'s descriptor that matches `happened` (the events reported by a poll). Each
--- wait receives only the events it requested plus any error or hang-up, as if it had its own entry.
local function hit(entry: Watched, happened: integer, hits: mut {Wait})
  for index = 1, entry.count do
    local watch = assert(entry.watches[index])
    local answer = happened & (watch.mask | UNASKED)
    if answer ~= 0 then
      local w = watch.wait
      if watch.place > 0 then assert(w.answers)[watch.place] = answer end
      if w.hit ~= true then
        w.hit = true
        hits[#hits + 1] = w
      end
    end
  end
end

--- Returns `timeout`, or 0 if a finalizer ran since `timeout` was set and woke a task. A woken task does not wait for
--- a poll. Calling this function runs any due finalizers, and nothing between this call and the poll makes another
--- due.
local function limit_of(loop: Loop, timeout: integer): integer
  return if #loop.ready > 0 then 0 else timeout end
end

--- Waits on the run's epoll set for up to `timeout`, appends ended waits to `hits`, and returns true. Returns false
--- if the run uses poll(2) instead because there is no set or a descriptor is not in it. An event on a descriptor
--- with no current waits, left in the set for its next wait ([`leave`]), removes it from the set. An event on a
--- descriptor the run did not add under that tag marks the set to be rebuilt.
local function epoll_ready(loop: Loop, timeout: integer, hits: mut {Wait}): boolean
  local epoll = epoll_of(loop)
  if epoll == nil or loop.refused > 0 then return false end
  local ready, trouble = sys.epoll_wait(epoll, limit_of(loop, timeout))
  if ready == nil then error("poll: " .. trouble, 0) end
  for i = 1, #ready, 3 do
    local fd = assert(ready[i])
    local entry = loop.watched[fd]
    if entry == nil or entry.added == nil or entry.tag ~= ready[i + 1] then
      loop.epoll_stale = true
    elseif entry.count == 0 then
      epoll_drop(loop, fd, entry)
    else
      hit(entry, assert(ready[i + 2]), hits)
    end
  end
  return true
end

--- Waits on every watched descriptor for up to `timeout`. Wakes each wait whose descriptor is ready, in error, or
--- hung up, so its next read or write reports the state. Each descriptor is polled once for the union of events its
--- waits ask for. Every descriptor of a wait is recorded before any wait is woken, because waking a wait changes what
--- is polled.
local function poll_once(loop: Loop, timeout: integer)
  if loop.waited == 0 and timeout < 0 then
    error("poll: every task waits on another: none can go on", 0)
  end
  -- No task waits on a descriptor and a task is ready to run, so there is nothing to poll or wait for.
  if loop.waited == 0 and #loop.ready > 0 then return end
  -- A signal caught by Signal.guard only cuts this poll short, and the loop keeps waiting. The run decides what a
  -- signal means (end every wait, or stop taking work and drain it as Net.serve does) through a task waiting on the
  -- guard (`g:wait`).
  local hits: mut {Wait} = {}
  if not epoll_ready(loop, timeout, hits) then
    local all, events: mut {integer}, mut {integer} = {}, {}
    for fd, entry in pairs(loop.watched) do
      if entry.count > 0 then
        all[#all + 1] = fd
        events[#events + 1] = entry.events
      end
    end
    local polled, trouble = sys.poll(all, events, limit_of(loop, timeout))
    if polled == nil then error("poll: " .. trouble, 0) end
    for place, happened in ipairs(polled) do
      local entry = loop.watched[assert(all[place])]
      -- Nil if a finalizer ran since and ended the last wait on this descriptor.
      if happened ~= 0 and entry ~= nil then hit(entry, happened, hits) end
    end
  end
  wake_hits(loop, hits)
end

--- Wakes every time wait whose time has come.
local function expire(loop: Loop)
  if loop.timer_count == 0 then return end
  local t = Clock.monotonic_ns()
  while loop.timer_count > 0 and assert(loop.timers[1]).timer_at <= t do
    local w = trued(loop)
    if w ~= nil then
      timer_drop(loop, w.task)
      if w.expiry_ok == true then
        wake(loop, w, "")
      else
        wake(loop, w, Poll.TIMEOUT)
      end
    end
  end
end

local function turn()
  local loop = running()
  while loop.live > 0 do
    -- Run one ready batch per turn before polling descriptors and timers. This prevents tasks woken immediately, such
    -- as a cancelled task waiting in a loop, from starving tasks waiting on descriptors or time.
    local batch = loop.ready
    loop.ready = {}
    for _, wakened in ipairs(batch) do
      -- Skip a task killed by an earlier task in this batch.
      if not wakened.ended then
        step(wakened)
      else
        local notice_lost = wakened.notice
        if notice_lost ~= nil then notice_lost:notify_one() end
      end
    end
    if loop.live == 0 then break end
    poll_once(loop, next_timeout(loop))
    expire(loop)
  end
end

--- Wakes every wait on `fd` as though it had `answer` (a mask, for a
--- wait on several descriptors).
local function answer_waits(fd: integer, answer: integer)
  local loop = ongoing.loop
  if loop == nil then return end
  local entry = loop.watched[fd]
  if entry == nil or entry.count == 0 then return end
  local hits: mut {Wait} = {}
  for index = 1, entry.count do
    local watch = assert(entry.watches[index])
    local w = watch.wait
    if watch.place > 0 then assert(w.answers)[watch.place] = answer end
    if w.hit ~= true then
      w.hit = true
      hits[#hits + 1] = w
    end
  end
  wake_hits(loop, hits)
end

--- Wakes every wait on `fd` as though it were ready. Call this before closing `fd`. Waiting tasks then re-check and
--- find it closed instead of waiting on a number a later open may reuse. The run stops watching `fd`, even if a copy
--- is open elsewhere. Outside a run, this does nothing.
function Poll.closing(fd: integer)
  answer_waits(fd, sys.POLLNVAL)
  local loop = ongoing.loop
  if loop == nil then return end
  local entry = loop.watched[fd]
  if entry ~= nil and entry.count == 0 then epoll_drop(loop, fd, entry) end
end

--- Wakes each wait on `fd` that asks for any of `events` ([`sys.POLLIN`], [`sys.POLLOUT`]), delivering only the
--- events that wait asked for. Use this when a module reads data into its own buffer while another task waits on
--- `fd`. The reading task consumed what would have woken the waiter. Waking the waiter lets it re-check and find the
--- data in the buffer instead of waiting on an empty descriptor. Outside a run, or when nothing waits on `fd`, this
--- does nothing.
function Poll.answer(fd: integer, events: integer)
  checked_fd(fd, "fd", 2)
  checked_events(events, "events", 2)
  local loop = ongoing.loop
  if loop == nil then return end
  local entry = loop.watched[fd]
  if entry == nil or entry.count == 0 then return end
  local hits: mut {Wait} = {}
  for index = 1, entry.count do
    local watch = assert(entry.watches[index])
    local answer = events & watch.mask
    if answer ~= 0 then
      local w = watch.wait
      if watch.place > 0 then assert(w.answers)[watch.place] = answer end
      if w.hit ~= true then
        w.hit = true
        hits[#hits + 1] = w
      end
    end
  end
  wake_hits(loop, hits)
end

--- Returns true if the caller is a task in a running [`Poll.run`], where waits let other tasks run. Modules use this
--- when they must act differently inside a task, such as refusing a call that cannot run in a task or waiting through
--- the run for something a task holds. Also returns true in a `<close>` handler of a task being killed, where waits
--- do not go through the run. There, waiting on a single descriptor or a notifier raises, and [`Poll.ready`] and
--- [`Clock.sleep`] block the thread.
function Poll.in_task(): boolean
  return own_task() ~= nil
end

Waits.run = function(): integer return if ongoing.loop ~= nil then runs else 0 end end

Waits.parks = function(): boolean
  local task = own_task()
  return task ~= nil and not task.killed and coroutine.isyieldable()
end

Waits.owned = function(fd: integer, events: integer, timeout_ns: integer?): boolean, string
  local task = waiting_task("Poll.wait", 2)
  if task ~= nil and fd >= 0 and (timeout_ns == nil or (timeout_ns >= 0 and timeout_ns <= Poll.MOST_NS)) then
    return park_on(task, fd, events, timeout_ns, true)
  end
  return wait_on(fd, events, timeout_ns, "Poll.wait")
end

Waits.next_at = function(): integer?
  local loop = ongoing.loop
  if loop == nil then return nil end
  return nearest(loop)
end

Waits.give_way = function()
  local loop = ongoing.loop
  if loop == nil then return end
  local now = assert(host_clock(sys.CLOCK_MONOTONIC))
  local since = loop.held_since
  if since == nil then
    loop.held_since = now
    return
  end
  if now - since < HELD_MOST_NS then return end
  local task = own_task()
  if task == nil or task.killed or not coroutine.isyieldable() then return end
  -- A wait that is over already: it ends after the next poll, so what a
  -- descriptor or the clock has for the others comes first.
  local _, _ = park(task, { task = task, seq = 0, expiry_ok = true }, 0)
end

--- Whether the task the run resumed last is cancelled.
local function resumed_is_cancelled(): boolean
  local loop = ongoing.loop
  local resumed = if loop ~= nil then loop.resumed else nil end
  return resumed ~= nil and resumed.cancelled
end

Waits.is_cancelled = resumed_is_cancelled

Waits.cancelled = function(): boolean
  -- Called by every channel and socket operation, so optimize the uncancelled fast path first. Any task that can wait
  -- here is the one the run resumed last.
  if not resumed_is_cancelled() then return false end
  local task = own_task()
  if task == nil or not task.cancelled or task.shields > 0 then return false end
  if task.killed or not coroutine.isyieldable() then return false end
  local _, _ = park(task, { task = task, seq = 0 }, 0)
  return true
end

Waits.delay = function(ns: integer): (true) | (nil, Failure)
  local left = ns
  while left > Poll.MOST_NS do
    local waited, why = delay(Poll.MOST_NS)
    if not waited then return nil, why end
    left = left - Poll.MOST_NS
  end
  return delay(left)
end

--- Starts `main` as the first task and runs the loop until every task
--- has ended.
local function run_tasks(loop: Loop, main: function())
  -- Set here inside the pcall because the pcall itself can fail on stack overflow. Setting it earlier would leave the
  -- loop set for every later run.
  ongoing.loop = loop
  start(main)
  turn()
end

--- Runs `main` as the first task along with every task it spawns, and returns once all have ended. A task
--- that waits without end, such as a loop over `accept`, keeps the run going after `main` returns. End such a task
--- with [`Poll.Task.cancel`], or close what it waits on.
---
--- If a task raises, it closes the other tasks and raises that error with the task's stack beneath a message. Also
--- raises if every remaining task waits on another and none can wake. Cannot be called from within a task.
function Poll.run(main: function())
  if ongoing.loop ~= nil then error("poll: Poll.run is already running", 2) end
  local loop: Loop = { tasks = {}, live = 0, ready = {}, watched = {}, waited = 0, spare = {}, timers = {},
    timer_count = 0, seq = 0, tags = 0, dirty = {}, refused = 0, epoll = -1, epoll_held = {} }
  runs = runs + 1
  local ok, err: boolean, any = pcall(run_tasks, loop, main)
  if not ok then local _, _: boolean, any = pcall(close_all) end
  ongoing.loop = nil
  local run_ended = Waits.run_ended
  if run_ended ~= nil then run_ended(runs) end
  if loop.epoll >= 0 then local _ = process.epoll_end(loop.epoll) end
  for _, fd in pairs(loop.epoll_held) do
    if fd >= 0 then local _ = process.epoll_end(fd) end
  end
  if not ok then error(err, 0) end
end

--- Calls `f` where its tasks can run: in the calling task if a run is already active, or as the first task of a new
--- [`Poll.run`] otherwise. Use this in a function that spawns tasks without knowing whether its caller is in a run.
--- Like [`Poll.run`], it returns nothing, so `f` stores its results in the caller's locals.
---
---     local function fetch_all(urls: {string}): {integer: string}
---       local bodies: mut {integer: string} = {}
---       Poll.within(function()
---         local tasks: mut {Poll.Task} = {}
---         for i, url in ipairs(urls) do
---           tasks[i] = Poll.spawn(function() bodies[i] = fetch(url) end)
---         end
---         for _, task in ipairs(tasks) do assert(task:join()) end
---       end)
---       return bodies
---     end
---
--- The two cases differ in three ways:
---
--- * A task `f` spawned that outlives `f`. Inside a task, `within` returns as soon as `f` does, and the spawned task
---   keeps running in the caller's run, which waits for it. Outside a run, `within` owns the run and returns only
---   once every task has ended, like [`Poll.run`]. If `f` joins or kills every task it spawned before returning, both
---   behave the same.
--- * An error `f` raises. Inside a task, `within` raises it as `f` did for the caller to catch, and the tasks `f`
---   spawned keep running. Outside a run, `within` behaves like [`Poll.run`]: it closes every other task first and
---   raises the message with `f`'s stack beneath it, just as the caller's run does for an uncaught task error.
---   Non-string error values are raised as-is in both cases.
--- * Cancellation. Inside a task, `f`'s waits fail with "cancelled" when the calling task is cancelled. Outside a
---   run, the caller holds no task handle for `within`'s run, so nothing cancels it.
---
--- An error raised by a task that `f` spawned ends the run in both cases, and either the caller's run or `within`
--- raises it. Inside a run but outside a task's own coroutine (such as a coroutine created by a task or a `<close>`
--- handler while the run closes its tasks), `f` runs in place and [`Poll.spawn`] raises as it normally does there.
function Poll.within(f: function())
  if ongoing.loop ~= nil then
    f()
    return
  end
  Poll.run(f)
end

return Poll
