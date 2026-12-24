--- Tasks that wait on descriptors and time together: many functions
--- running in one thread, each running until it waits, while the others
--- run in turn -- the loop a server serves many connections on. A read
--- or a write of a [`Net.Conn`], an `accept` of a [`Net.Listener`] or a
--- `receive` of a [`Net.Datagram`] may let them run though it need not
--- wait, where its task has held the thread for a millisecond.
---
---     Poll.run(function()
---       local worker = Poll.spawn(function()
---         assert(Poll.readable(fd, Clock.seconds(5)))
---         print(assert(sys.read(fd, 4096)))
---       end)
---       assert(worker:join())
---     end)
---
--- [`Poll.run`] runs its function as the first task, and returns once every
--- task has ended. A task waits by calling `wait` (`readable` and
--- `writable` are calls to it) or a Task's `join`, each of which
--- returns true once what it waits for happens, or nil and a
--- [`Failure`] of kind "timeout" once its `timeout_ns` passes first, or of
--- kind "cancelled" once the task is cancelled; `ready` waits on
--- several descriptors at once, and returns what each had, as
--- [`sys.poll`] does, or nil and the same Failures; [`Clock.sleep`]
--- waits a span, failing "cancelled" too; a Task's `kill`
--- ends one outright, for a task that goes on after its waits fail.
--- `wait` and [`Clock.sleep`] go on where there is no task to wait in --
--- outside a run, in a coroutine of its own, in a finalizer -- holding
--- the thread until they return, so a module waits with
--- one call wherever it runs; the others raise there. In a `<close>`
--- handler of a task the run ends, `wait` raises too, and [`Clock.sleep`]
--- holds the thread, as a cleanup that must wait there does. Nothing else
--- here waits: a call that blocks the thread (a blocking read, a
--- SQLite query) holds every task until it returns. [`cosmic.http`]'s
--- requests wait through the run, as [`cosmic.net`]'s waits do.
---
--- An error a task raises ends [`Poll.run`] at once: every other task is
--- closed where it waits, its `<close>` variables closed, and `run`
--- raises the error -- a message with the task's stack beneath it,
--- which the run's own stack would not show. A task that must go on
--- after a failure catches it itself.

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
    --- Waits for the task to end, at most `timeout_ns` nanoseconds (no
    --- limit when nil): true once it has returned, nil and
    --- a Failure of kind "timeout" or "cancelled" otherwise -- "cancelled", too, for
    --- a task killed, or one a failed run closed where it waited.
    join: function(Task, timeout_ns?: integer): (true) | (nil, Failure)
    --- Ends the task at its next wait: the wait it is in, if any, and
    --- every one after, fail at once with a Failure of kind "cancelled".
    --- So does a read of a [`Net.Conn`], an `accept` of a
    --- [`Net.Listener`] or a `receive` of a [`Net.Datagram`] that would
    --- not have waited. One in [`Poll.shielded`] goes on as though the
    --- task were not cancelled. A task that has ended is left alone.
    cancel: function(Task)
    --- Ends the task now, where it waits or before it starts, without
    --- resuming it: the pending `<close>` variables of its own coroutine
    --- are closed (not those of a coroutine it made and left
    --- suspended), none of its waits resumes it again, and each `join` of
    --- it returns nil and a Failure of kind "cancelled". A task that has
    --- ended is left alone. Unlike `cancel`, it is called from a task's
    --- own coroutine, and raises elsewhere in the run, and in the task
    --- it would kill. A `<close>` handler of a task being killed cannot
    --- wait, spawn or kill: each raises at once, and [`Poll.in_task`]
    --- still returns true there, so a module that waits raises rather
    --- than hold the thread. What such a handler raises, `kill` raises,
    --- the task ended all the same -- an error in the killing task,
    --- which ends the run unless that task catches it. Only a task that
    --- waits can be killed: one that computes without waiting holds the
    --- run, and every other task, until it waits.
    kill: function(Task)
  end

  --- A place tasks of one run wait for a notice from another. It belongs
  --- to the run that made it: after that run ends [`notify_one`] and
  --- [`notify_all`] do nothing, and `wait` in another run raises.
  ---
  --- A notice is not remembered: one sent while nothing waits is lost.
  --- A waiter therefore checks its condition, then waits, and waits again
  --- until the condition holds; tasks switch only at waits, so nothing
  --- sent between the check and the wait is missed:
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
    --- Waits for a notice, at most `timeout_ns` nanoseconds (no limit
    --- when nil): true once one came, nil and a Failure of kind "timeout"
    --- once `timeout_ns` passes first, nil and a Failure of kind "cancelled" once
    --- the task is cancelled. Waiters are woken in the order they began
    --- to wait. It raises outside a task, and in a `<close>` handler of a
    --- task being ended.
    wait: function(Notifier, timeout_ns?: integer): (true) | (nil, Failure)
    --- Wakes the task that has waited longest, if any: a no-op when none
    --- waits. The woken task runs on the run's next turn, so it is
    --- callable from any code of the run -- a task, a `<close>` handler,
    --- a finalizer -- and never waits. A woken task that is killed
    --- before it runs hands the notice to the next waiter; one cancelled
    --- before it runs still returns true from its wait, having been
    --- noticed first.
    notify_one: function(Notifier)
    --- Wakes every task waiting now, in the order they began to wait,
    --- as [`notify_one`] does. A task that begins to wait afterwards is
    --- not woken.
    notify_all: function(Notifier)
    --- How many tasks wait now.
    waiting: function(Notifier): integer
  end

  --- Tasks waiting on one thing (a connection, a queue's room), which
  --- [`Poll.waiters`] makes. It belongs to no run, where a
  --- [`Poll.Notifier`] does: a value that outlives the run its waits are
  --- made in, or is made before any, holds one of these.
  interface Waiters
    --- Waits for a [`wake`], at most `timeout_ns` nanoseconds (no limit
    --- when nil): true once one came, or nil and a Failure of kind
    --- "timeout" or "cancelled" as [`Notifier.wait`] fails, "timeout" at
    --- once for 0. Outside a task it fails, in the words
    --- [`Poll.waiters`] was given. As for a notifier, true is no promise
    --- that what is waited for holds: the caller looks again.
    wait: function(Waiters, timeout_ns?: integer): (true) | (nil, Failure)
    --- Wakes every task waiting now. It never waits, and does nothing
    --- where none does.
    wake: function(Waiters)
  end

  --- A turn that one task holds at a time (the right to write to a
  --- stream, line by line), which [`Poll.lock`] makes. Like
  --- [`Poll.Waiters`], it belongs to no run.
  interface Lock
    --- Takes the turn, once no other holds it: true then, or nil and a
    --- Failure of kind "cancelled", the turn not taken, once the task is
    --- cancelled first. Tasks are given the turn in the order they
    --- asked. Outside a task it takes a turn that is free, and fails, in
    --- the words [`Poll.lock`] was given, where another holds it. Like a
    --- notifier's wait, it raises where it must wait in a `<close>`
    --- handler of a task being ended.
    ---
    --- The turn stays with the holder until it calls [`release`],
    --- however its task ends. Work a cancel must not cut short runs in
    --- [`Poll.shielded`].
    acquire: function(Lock): (true) | (nil, Failure)
    --- Gives the turn to the task that has waited longest, or lets it go
    --- where none waits. It never waits, and raises where no one holds
    --- the turn. It is not for a finalizer, which may run as another
    --- task is about to wait for the turn and miss it.
    release: function(Lock)
  end

  --- Work done once for every task that needs it meanwhile (a fetch of
  --- keys, a sign-in), which [`Poll.flight`] makes. It keeps no result:
  --- the caller looks for that where the work leaves it, so that a task
  --- does the work itself where another's left nothing:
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
    --- Whether a task does the work now.
    under_way: function(Flight): boolean
    --- Waits until the work under way ends, however it does: true then,
    --- and at once where none is. Another task may have begun it again by
    --- then: the caller looks again. Nil and a Failure of kind
    --- "cancelled" once the task is cancelled first, and one in the
    --- words [`Poll.flight`] was given where the work is under way and
    --- there is no task to wait in. Like a notifier's wait, it raises in
    --- a `<close>` handler of a task being ended.
    wait_out: function(Flight): (true) | (nil, Failure)
    --- Marks the work under way until what it returns is closed, which
    --- wakes every task in [`wait_out`]. Where it is under way already,
    --- as for a caller that cannot wait and does the work itself, it
    --- stays so until both are closed.
    begin: function(Flight): Defer
  end

  --- The words of a wait that ran past its `timeout_ns`: the message of
  --- the "timeout" Failure a wait here returns, and the reason a module
  --- that still returns its failure in words ([`cosmic.child`], a
  --- [`cosmic.net`] connection's methods) gives for one.
  TIMEOUT: string
  --- The words of a wait whose task was cancelled, as `TIMEOUT` is.
  CANCELLED: string
  --- The words of a wait outside a task that a signal the innermost
  --- [`Signal.guard`] caught ended, as `TIMEOUT` is: a Failure of kind
  --- "cancelled" carries them.
  INTERRUPTED: string
  --- The longest wait [`sys.poll`] takes, in nanoseconds, and so the
  --- longest timeout any wait here, in [`cosmic.child`] and in
  --- [`cosmic.net`] takes: 2^31-1 milliseconds, about 24 days.
  MOST_NS: integer
  --- [`Poll.MOST_NS`] in whole seconds: the longest timeout a caller given seconds may ask for.
  MOST_SECONDS: integer
end

Poll.TIMEOUT = "timed out"
Poll.CANCELLED = "cancelled"
Poll.INTERRUPTED = "interrupted"

--- How long a wait outside a task polls at a time where the guards' wake
--- pipe cannot tell it of a signal, as the core's own waits do.
local SIGNAL_SLICE_MS <const> = 100

--- How long a task may go on through calls that found no need to wait
--- before one of them gives the others a turn ([`Waits.give_way`]): long
--- beside the turn's own cost, a few microseconds, and short enough that
--- hundreds of such tasks leave the others served within a second.
local HELD_MOST_NS <const> = Clock.ms(1)

--- The host's clock, taken as the module loads. A test that holds the clock ([`cosmic.clock.testing`]) puts its own in
--- [`sys`], and that one stands still while a task runs: by it, a busy task would never give way.
local host_clock <const> = sys.clock_gettime

--- How many emptied descriptor entries a run keeps to take again.
local SPARE_MOST <const> = 64

--- `ok` and `why` from a wait in words, as a wait returns them.
local function answered(ok: boolean, why: string): (true) | (nil, Failure)
  if ok then return true end
  return nil, Failure.of_words(why)
end

Poll.MOST_NS = Clock.ms(0x7fffffff)
Poll.MOST_SECONDS = Poll.MOST_NS // Clock.seconds(1)

--- Why `seconds`, a timeout a caller was given in seconds (a command's, a tool's), cannot be waited for: it is less
--- than 1 or past [`Poll.MOST_SECONDS`]. nil where it can, or is nil (no timeout).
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
--- What [`sys.poll`] returns of a descriptor whether asked or not.
local UNASKED <const> = sys.POLLERR | sys.POLLHUP | sys.POLLNVAL

--- One wait a task is parked in, and what ends it: a descriptor ready, a
--- time reached, a task joined. `done` is set once one of them has
--- ended it, so the others that still hold it pass it by. A task has one
--- record for all its waits on one descriptor, filled anew by each
--- ([`park_on`]): nothing may keep one past its wait.
local record Wait
  task: State
  --- For a wait on several descriptors ([`Poll.ready`]): each
  --- descriptor, its events, and what happened
  --- to it, by place: a place absent from `answers` has nothing yet.
  fds?: {integer}
  masks?: {integer}
  answers?: mut {integer: integer}
  --- Set for a wait on one descriptor whose owner says of its close ([`Waits.owned`]).
  mut owned?: boolean
  --- Its descriptor's entry among the run's, while it waits on one.
  mut watch?: Watch
  --- Its descriptors' entries among the run's, while it waits on `fds`.
  mut watches?: mut {Watch}
  --- When its time is up, for a wait with a limit.
  mut at?: integer
  --- When it began among the run's waits: the order those a poll finds
  --- ready together are woken in, and the tie-break between timers.
  mut seq: integer
  --- The task a join waits on.
  joined?: State
  --- The notifier a wait for a notice is in the waiters of, until it ends.
  mut gate?: NotifierState
  --- Its slot in those waiters.
  mut slot?: integer
  --- Set once a poll, or a descriptor closing, has ended it.
  mut hit?: boolean
  --- What the wait returns once `at` is reached: a delay's success, or
  --- a `ready`'s, which returns no descriptor ready; any other wait's
  --- TIMEOUT.
  expiry_ok?: boolean
  mut done?: boolean
end

--- One descriptor of a wait, among the waits on that descriptor.
local record Watch
  wait: Wait
  mut fd: integer
  mut mask: integer
  --- Its place among the wait's `fds`, 0 for a wait on one descriptor.
  place: integer
  --- Its place in its descriptor's `watches`.
  mut index: integer
end

--- A descriptor the run knows, and every wait on it: one that is waited on, or is in the epoll set still ([`leave`]).
local record Watched
  --- Its waits, from 1 to `count`: a wait that ends is replaced by the
  --- last, so a map keeps no hole in an array.
  watches: mut {integer: Watch}
  mut count: integer
  --- The union of what its waits ask, while it has any.
  mut events: integer
  --- How many of `watches` ask each mask, while there are two or more: `events` is the union of those left.
  mut masks?: mut {integer:integer}
  --- The events it is in the epoll set for, nil where it is not in it, and the tag it was added under.
  mut added?: integer
  mut tag: integer
  --- Whether the epoll set refused it (a regular file, EPERM; one not open, EBADF).
  mut refused?: boolean
end

-- How a task is made. What a run keeps of a task is one record, which is
-- also the handle `spawn` returns, so a task costs one table and no
-- closure: its methods are defined once, on the record's own table, which
-- a task reaches through `__index`, and its state is in fields. The
-- note on how an object is made in cosmic/stream.tl says why Teal
-- makes the public type an interface ([`Poll.Task`]) and the record
-- implement it, and how the constructor is written.

local record Ongoing
  mut loop?: Loop
end

local ongoing: Ongoing = {}

--- How many runs the process has begun.
local runs = 0

--- The run in progress, which every function that touches its queues is
--- called inside.
local function running(): Loop
  return (assert(ongoing.loop, "poll: no Poll.run in progress"))
end

-- The run's timers: a binary heap of tasks, each in it once at most, by `timer_at` then `timer_seq`. A task's key is
-- no later than when its wait's time is up, and may be earlier: a wait that ends leaves the task where it is, and the
-- next, which mostly ends later, leaves it there too. A key whose time comes is brought up to the wait the task is in
-- then ([`trued`]). So a connection whose waits all have a limit, and mostly end before it, moves in the heap
-- about once a limit, not at each wait.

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

--- Has `task` in the timers no later than `at`, when its wait `seq` is up.
local function timer_by(loop: Loop, task: State, at: integer, seq: integer)
  local slot = task.timer_slot
  if slot > 0 and task.timer_at <= at then return end
  if slot == 0 then
    slot = loop.timer_count + 1
    -- First, as it alone may be refused memory.
    loop.timers[slot] = task
    loop.timer_count = slot
  end
  task.timer_at, task.timer_seq = at, seq
  timer_up(loop, task, slot)
end

--- Takes `task` out of the timers, where it is in them.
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

--- The wait the nearest of the timers is for, where its key is that wait's; else nil, the key brought up to the wait
--- its task is in, or the task taken out where it waits for no time. There is one timer or more.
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

--- When the first wait to be up is, exactly; nil where none has a limit.
local function nearest(loop: Loop): integer?
  while loop.timer_count > 0 do
    local w = trued(loop)
    if w ~= nil then return w.at end
  end
  return nil
end

--- Forgets `fd`, which nothing waits on and the epoll set does not hold; its entry is kept to be taken again.
--- Nothing where `fd` is forgotten already: a finalizer runs before a call's body, as one that closes `fd` may here, and
--- an entry kept twice would be two descriptors'.
local function forget(loop: Loop, fd: integer, entry: Watched)
  if loop.watched[fd] ~= entry then return end
  loop.watched[fd] = nil
  if #loop.spare < SPARE_MOST then loop.spare[#loop.spare + 1] = entry end
end

--- Takes `fd`, which nothing waits on now, out of the run's epoll set, while the number still names the file
--- added, and forgets it. The last wait on it to leave does so at once, unless its owner says of its close
--- ([`leave`]): a module that closes it next and opens another under its number, as c-ares closes its
--- sockets, tells no one, and the set would watch the old file in the new one's place. A failure (the number closed
--- already) leaves at most the old file, whose events come under a tag the run no longer knows ([`epoll_ready`]). A child
--- forked during the run leaves its parent's set alone ([`epoll_of`]).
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

--- Enters `watch`, whose `fd` and `mask` are set, among the waits on its descriptor, whose polled events take in its
--- mask. What may be refused memory comes before what counts the watch, so a refusal leaves none half entered.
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
  -- A descriptor left in the set for these very events costs it nothing.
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

--- Takes `watch` from among the waits on its descriptor, and the
--- descriptor from what is polled once none is left. One whose owner says
--- of its close stays in the epoll set, for its next wait: an event of it
--- meanwhile takes it out ([`epoll_ready`]), and so does its close. Only
--- a wait an event ended leaves it there: the set is known to watch this
--- file then, not one a library closed under the same number.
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

--- Takes a join's wait from the joiners of the task it waits on, the
--- rest left in their order.
local function unjoin(w: Wait)
  local joiners = assert(w.joined).joiners
  for i = #joiners, 1, -1 do
    if joiners[i] == w then
      table.remove(joiners, i)
      return
    end
  end
end

--- Takes a notifier wait from its waiters, the rest left in their order
--- and their slots, so many waits that end cost each the same.
local function ungate(w: Wait)
  local gate, slot = assert(w.gate), w.slot
  if slot ~= nil and gate.waiters[slot] == w then
    gate.waiters[slot] = nil
    gate.count = gate.count - 1
  end
end

--- Marks `w` done: it leaves what is polled now, and the joiners of
--- a task still running. Its task stays in the timers ([`trued`]).
local function finish(loop: Loop, w: Wait)
  w.done = true
  local joined = w.joined
  -- A task that has ended wakes its joiners while it walks them, and
  -- is marked ended first, so none is taken from under the walk.
  if joined ~= nil and not joined.ended then unjoin(w) end
  if w.gate ~= nil then ungate(w) end
  local watch, watches = w.watch, w.watches
  if watch ~= nil then
    w.watch = nil
    leave(loop, watch)
  elseif watches ~= nil then
    -- First: a finalizer run before a `leave` may kill the task, which finishes `w` again.
    w.watches = nil
    for _, each in ipairs(watches) do
      leave(loop, each)
    end
  end
end

--- Wakes `w`, once: the run resumes its task, whose wait fails with `why`,
--- or succeeds for "".
local function wake(loop: Loop, w: Wait, why: string, notice?: NotifierState)
  if w.done == true then return end
  finish(loop, w)
  local task = w.task
  task.parked = nil
  task.woken_why, task.notice = why, notice
  local queue = loop.ready
  queue[#queue + 1] = task
end

--- Where to make a call that needs a running [`Poll.run`], for the error of one made outside it.
local OUTSIDE = ": call it in the function `Poll.run(main)` runs, or in a task that function spawns"

--- The task the calling coroutine is, raising at `level` where there is
--- none: a wait outside [`Poll.run`], in a coroutine a task made of its
--- own, or while the run closes its tasks.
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

--- Parks `task` in `w`, entered wherever what ends it is kept, and returns what ended it. A cancelled task still
--- yields, woken at once, so a task that waits in a loop lets the others run. That is asked here, last, and not before
--- `w` is entered: a finalizer may run at any call that enters it, and cancel the task, or notify it.
local function settle_in(task: State, w: Wait): boolean, string
  if w.done ~= true then
    task.parked = w
    if task.cancelled and task.shields == 0 then wake(task.loop, w, Poll.CANCELLED) end
  end
  task.waiting = true
  coroutine.yield()
  -- The run clears `waiting` before it resumes a task ([`step`]), so where it is still set, other code did.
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
      -- Ended by a finalizer that closes or answers a descriptor entered before: nothing takes out what is entered now.
      if w.done == true then
        leave(loop, watch)
        break
      end
      watches[#watches + 1] = watch
    end
  end
  return settle_in(task, w)
end

--- Has `task` wait on `fd` for `events`, as [`park`] does: the wait of
--- nearly every read, so its records are the task's, made by its first.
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
  -- The timer first: refused memory by [`enter`], the task goes on with a key its next wait puts right, while a watch
  -- left behind would be entered twice.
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

--- Ends `task`, suspended, as a Task's `kill` says: its wait is marked
--- done and its wakes taken from the ready queue, so nothing resumes
--- it, and it is settled as ended before what its closing raised is
--- raised.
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
  --- The run the task belongs to: a handle kept past it behaves as a
  --- task that has ended.
  loop: Loop
  --- Set while the task is yielded in one of this module's waits, until the run resumes it.
  mut waiting: boolean
  mut ended: boolean
  --- Set for a task killed, or one a failed run closed where it waited.
  mut killed: boolean
  mut cancelled: boolean
  --- How many [`Poll.shielded`] calls the task is in: while any, a
  --- cancel wakes none of its waits.
  mut shields: integer
  mut parked?: Wait
  --- Its entry for each wait of its on one descriptor, once it made one.
  mut watch?: Watch
  --- Its slot in the run's timers, 0 while it is not in them, and its key there.
  mut timer_slot: integer
  mut timer_at: integer
  mut timer_seq: integer
  --- Why its wait failed, once the task is among the run's `ready`: ""
  --- for one that did not.
  mut woken_why: string
  --- The notifier whose [`notify_one`] woke it, so that a task ended
  --- before it resumes passes the notice to the next waiter.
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

--- Wakes `w`, taken from its notifier's waiters already so that `wake`
--- need not search for it.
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
  -- Told once the new list is whole: a table that grows may be refused memory, and the old list still stands then.
  for slot = 1, count do
    assert(packed[slot]).slot = slot
  end
  notifier.waiters, notifier.first, notifier.last = packed, 1, count
end

--- What a run keeps of a notifier, which [`Poll.notifier`] returns.
local class NotifierState is Poll.Notifier
  loop: Loop
  --- The waits in it by slot, longest first, `count` of them from `first`
  --- to `last`: one that ends leaves its slot empty.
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
    -- Once most slots are empty the waits move down, so the slots stay within a few times the most that wait at once.
    if self.last - self.first >= 2 * self.count + 16 then pack(self) end
    local slot = self.last + 1
    local w: Wait = { task = task, seq = 0, gate = self, slot = slot }
    self.waiters[slot] = w
    self.last, self.count = slot, self.count + 1
    local ok, why = park(task, w, timeout_ns)
    return answered(ok, why)
  end

  function notify_one(self)
    -- First, as most notices find none: a channel's `send` gives one for each item.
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
  --- The tasks to resume, each once: a task is parked in one wait, which
  --- wakes it once, and what it returns is kept on the task.
  mut ready: mut {State}
  --- Every descriptor waited on, and those the epoll set still holds.
  watched: mut {integer:Watched}
  --- How many of `watched` are waited on.
  mut waited: integer
  --- Entries of `watched` whose last wait left, kept to be taken again,
  --- empty, by the next descriptor watched: a wait on a descriptor
  --- alone, the common one, then makes no tables for it.
  spare: mut {Watched}
  --- The tasks whose waits have a limit, a heap from 1 to `timer_count` ([`timer_by`]).
  timers: mut {integer: State}
  mut timer_count: integer
  mut seq: integer
  --- The task resumed last: the one running, while one is.
  mut resumed?: State
  --- When the task running now first called [`Waits.give_way`] since it was
  --- resumed; nil before it does.
  mut held_since?: integer
  --- Set while the run closes its tasks, when nothing may start or wait.
  mut closing?: boolean
  --- On Linux, the epoll instance its descriptors are watched in, made at the run's first poll and closed with it (one
  --- whose number a program took is not the run's to close): a poll then costs what is ready, not every descriptor
  --- watched, which an idle connection held open would add to. -1 before that, and where there is none, as on macOS,
  --- where [`poll_once`] hands them to [`sys.poll`]. Never nil, so that to set it is never refused memory.
  mut epoll: integer
  --- The instances made while one took a number waited on ([`epoll_of`]), each closed with the run at the latest, as `epoll` is; -1
  --- where there is none.
  epoll_held: mut {integer:integer}
  --- The process that made `epoll`: a child forked during the run would share the instance, and makes its own.
  mut epoll_pid?: integer
  --- Whether `epoll_create` failed: the run polls with poll(2) from then on.
  mut epoll_none?: boolean
  --- Whether the epoll set may hold what the run does not watch: a change of it failed, or it reported a descriptor
  --- under a tag the run did not add it with. The next poll makes it again ([`epoll_of`]).
  mut epoll_stale?: boolean
  --- The last tag a descriptor was added to `epoll` under: each add takes the next, wrapping past 2^32 - 1, so an event
  --- of a descriptor of the same number added before, and closed without leaving the set, is told from one of the
  --- descriptor watched now.
  mut tags: integer
  --- Descriptors whose waits changed since the set was last brought up to them ([`epoll_sync`]): a wait entered and
  --- left between two polls costs the set nothing.
  mut dirty: mut {integer:boolean}
  --- How many of `watched` the epoll set refused: the run polls with poll(2) while there is any, which returns those at
  --- once.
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

--- Raises "`module`: `name` must be ...", `name` the argument or field
--- and `module` the one that reads it ("net", "timeout_ns"), at `level`
--- as `error` takes it in the
--- function that calls this (1 is that function, 2 its caller), unless
--- `value` is nil or an integer from 0 to [`Poll.MOST_NS`]: what every
--- `timeout_ns` is held to, so a field or argument set wrong is named
--- where it is read.
function Poll.checked_ns(value: any, module: string, name: string, level: integer)
  if value == nil then return end
  if not (value is integer and value >= 0 and value <= Poll.MOST_NS) then
    error(module .. ": " .. name .. " must be nil or an integer from 0 to " .. tostring(Poll.MOST_NS),
      level + 1)
  end
end

--- The task the calling coroutine is, for a wait that goes on without
--- one: nil where there is none -- outside a run, in a coroutine a task
--- made of its own, or where the task cannot yield (a finalizer).
--- Raises at `level` for a task whose `<close>` handler is running, as
--- the run closes its tasks or one is killed: nothing may wait there.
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

--- `timeout_ns`, which [`Poll.checked_ns`] has held to what a wait can
--- last, as [`sys.poll`] and the raw socket calls count it: in whole
--- milliseconds rounded up so a wait with time left never polls for none,
--- or -1 for no limit.
function Poll.milliseconds(timeout_ns: integer?): integer
  if timeout_ns == nil then return -1 end
  return Clock.ceil(timeout_ns, MS)
end

--- Holds the thread in [`sys.poll`] until one of `fds` has its mask of
--- `masks`, `timeout_ns` passes, or a signal the innermost guard caught
--- and has not read ends the wait: the events each descriptor had, by
--- its place, or nil and why ([`Poll.TIMEOUT`], [`Poll.INTERRUPTED`],
--- or why the poll failed). A signal that ends [`sys.poll`] early with
--- nothing ready and is not the guard's leaves it waiting.
local function held_wait(fds: {integer}, masks: {integer}, timeout_ns: integer?): {integer}?, string
  local deadline = Clock.deadline(timeout_ns)
  -- The wait also ends at a signal the innermost guard caught, as the
  -- core's own waits do: the guards' wake pipe wakes it.
  -- While a run is going -- a task that cannot yield, a coroutine of its
  -- own inside one, a run closing its tasks -- this must not drain that
  -- pipe: a task waiting on it (`g:wait`) would lose its wake. Where
  -- bytes are left in it that tell of no new signal, it then polls the
  -- descriptors alone in slices and asks between them.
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
      -- Bytes of a signal already read: emptied where no task can be
      -- waiting on them, and otherwise left, waiting in slices.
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

--- Waits for `fd` to have `events` through the run's task, or, for a
--- caller that is none, by [`held_wait`].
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

--- Waits until `fd` has any of `events` ([`sys.POLLIN`], [`sys.POLLOUT`])
--- or has failed, at most `timeout_ns` nanoseconds (no limit when nil):
--- true once it has, nil and a Failure of kind "timeout" once `timeout_ns`
--- passes first, nil and a Failure of kind "cancelled" once the task is cancelled,
--- or nil and why the descriptor could not be waited on. In a task
--- the other tasks run meanwhile. A caller that is none holds the thread,
--- and the wait also ends once the innermost open [`Signal.guard`] has
--- caught a signal it has not read: nil and a Failure of kind "cancelled"
--- whose message is [`Poll.INTERRUPTED`], as the waits of
--- [`cosmic.net`], [`cosmic.http`] and [`cosmic.child`] end. The signal
--- is left for the guard to read.
--- In a `<close>` handler of a task the run is ending -- killed, or
--- closed as the run fails -- it raises, as the other waits on one
--- descriptor and a notifier's do, where [`Poll.ready`] and
--- [`Clock.sleep`] hold the thread. In a task, true is no
--- promise that `fd` is ready: [`Poll.closing`] wakes a wait as though
--- it were, so a caller reads or writes without waiting
--- (a nonblocking descriptor) and waits again on EAGAIN.
function Poll.wait(fd: integer, events: integer, timeout_ns?: integer): (true) | (nil, Failure)
  local ok, why = wait_on(fd, events, timeout_ns, "Poll.wait")
  return answered(ok, why)
end

--- Waits until `fd` can be read without waiting -- data, the end of what
--- the peer sends, a connection to accept, or an error to read -- at most
--- `timeout_ns` nanoseconds (no limit when nil): [`Poll.wait`] for
--- [`sys.POLLIN`].
function Poll.readable(fd: integer, timeout_ns?: integer): (true) | (nil, Failure)
  local ok, why = wait_on(fd, sys.POLLIN, timeout_ns, "Poll.readable")
  return answered(ok, why)
end

--- Waits until `fd` can be written without waiting, or has failed, at
--- most `timeout_ns` nanoseconds (no limit when nil): [`Poll.wait`] for
--- [`sys.POLLOUT`].
function Poll.writable(fd: integer, timeout_ns?: integer): (true) | (nil, Failure)
  local ok, why = wait_on(fd, sys.POLLOUT, timeout_ns, "Poll.writable")
  return answered(ok, why)
end

--- The task of a running loop the caller runs in, or nil.
local function own_task(): State?
  local loop = ongoing.loop
  if loop == nil or loop.closing == true then return nil end
  return loop.tasks[coroutine.running()]
end

--- [`Poll.ready`] where no task can wait: holds the thread in
--- [`sys.poll`] until one of `fds` is ready or `timeout_ns` (no limit when
--- nil) has passed, polling again where a signal ends a poll early with
--- nothing ready.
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

--- Waits until any of `fds` is ready for its mask of `events`
--- ([`sys.POLLIN`], [`sys.POLLOUT`]), at most `timeout_ns` nanoseconds
--- (no limit when nil), as [`sys.poll`] does: the events each descriptor
--- had, by its place -- [`sys.POLLERR`] and [`sys.POLLHUP`] among them,
--- unasked -- or nil and a Failure of kind "timeout" once `timeout_ns` passes
--- first, as [`Poll.readable`] fails, or nil and a Failure of kind "cancelled" once
--- the task is cancelled. A descriptor another module is about to close
--- ([`Poll.closing`]) has [`sys.POLLNVAL`].
---
--- Where no task can wait -- outside a run, in a coroutine of its own,
--- in the `<close>` handler of a task being killed, or while a run closes
--- its tasks -- it holds the thread in [`sys.poll`] for as long as it
--- would have waited, as [`Clock.sleep`] does there, and returns as a
--- task's wait does. A signal does not end it: a caller that would stop
--- at one watches the guards' wake pipe among `fds`. So a module's
--- cleanup, which must wait for a child even as its task is killed, waits
--- through this one call wherever it runs.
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

--- [`Poll.wait`] on several descriptors: waits until any of `fds` is
--- ready for its mask of `events` ([`sys.POLLIN`], [`sys.POLLOUT`]), at
--- most `timeout_ns` nanoseconds (no limit when nil), and returns the
--- events each descriptor had, by its place, as [`Poll.ready`] does.
--- It fails as [`Poll.wait`] does: of kind "timeout" once `timeout_ns`
--- passes, "cancelled" once the task is cancelled, and, for a caller
--- that is no task, "cancelled" with [`Poll.INTERRUPTED`] once the
--- innermost open [`Signal.guard`] has caught a signal it has not read.
--- So a caller racing several sockets -- [`Net.dial`] -- stops at a
--- signal as one waiting on a single socket does. In a `<close>` handler
--- of a task the run is ending it raises, as [`Poll.wait`] does; a
--- cleanup that must wait there calls [`Poll.ready`].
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

--- Waits `ns` nanoseconds, at most [`Poll.MOST_NS`], while the other
--- tasks run: true once they have passed, nil and a Failure of kind
--- "cancelled" once the task is cancelled first. [`Clock.sleep`] calls it
--- through [`Waits.delay`], whose caller a raise blames.
local function delay(ns: integer): (true) | (nil, Failure)
  local task = current("Clock.sleep", 4)
  local ok, why = park(task, { task = task, seq = 0, expiry_ok = true }, ns)
  return answered(ok, why)
end

--- A new notifier for the tasks of the running [`Poll.run`] to wait on
--- and notify, as [`Poll.Notifier`] says. It raises outside a run.
function Poll.notifier(): Poll.Notifier
  local ongoing_loop = ongoing.loop
  if ongoing_loop == nil then error("poll: Poll.notifier outside Poll.run" .. OUTSIDE, 2) end
  local notifier: NotifierState = { loop = ongoing_loop, waiters = {}, first = 1, last = 0, count = 0 }
  return notifier
end

--- What [`Poll.waiters`] makes: each waiting task's notifier, made for
--- the wait.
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

--- No tasks waiting yet, as [`Poll.Waiters`] says. A wait outside a task
--- fails with the message `outside`, which says what the caller cannot do there.
function Poll.waiters(outside: string): Poll.Waiters
  local made: WaitersState = { outside = outside, queue = {} }
  return made
end

--- What [`Poll.lock`] makes: who waits for the turn, the first to ask
--- first.
local class LockState is Poll.Lock
  outside: string
  mut held: boolean
  queue: mut {Poll.Notifier}
  --- The waiter the turn was given to, until its task runs and takes it:
  --- the turn is held meanwhile, so none that asks then goes before it.
  mut given?: Poll.Notifier

  function acquire(self): (true) | (nil, Failure)
    if not self.held then
      self.held = true
      return true
    end
    if not Poll.in_task() then return nil, Failure.new(self.outside) end
    local turn = Poll.notifier()
    local taken = false
    -- Made before the turn is queued, so a refused allocation leaves nothing there. A task killed once it was given the
    -- turn hands it on.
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

--- A lock no one holds, as [`Poll.Lock`] says. Outside a task,
--- [`Lock.acquire`] of one held fails with the message `outside`.
function Poll.lock(outside: string): Poll.Lock
  local made: LockState = { outside = outside, held = false, queue = {}, given = nil }
  return made
end

--- What [`Poll.flight`] makes.
local class FlightState is Poll.Flight
  waiters: Poll.Waiters
  --- How many do the work now: more than one only where one began it
  --- that could not wait.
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

--- Work not under way, as [`Poll.Flight`] says. Where there is no task
--- to wait in, [`Flight.wait_out`] of work under way fails with the
--- message `outside`.
function Poll.flight(outside: string): Poll.Flight
  local made: FlightState = { waiters = Poll.waiters(outside), doing = 0 }
  return made
end

--- A new task running `fn`, ready to run.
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

--- Calls `fn` in the calling task with its waits shielded from a
--- cancel: one that comes meanwhile wakes none of them, nor the
--- waits `fn` begins after it, which each wait for what they wait for.
--- Once `fn` returns, the task's next wait fails as "cancelled" at
--- once, as a cancelled task's do. It is for a cleanup that must wait --
--- a child to be ended, a peer to read its last bytes -- while the other
--- tasks run. A kill still ends the task, and a failed run still closes
--- it, where it waits in `fn`; a shield whose `fn` never returns leaves
--- only those to end it. What `fn` raises, it raises.
function Poll.shielded(fn: function())
  local task = current("Poll.shielded", 2)
  -- Made before the count moves, so a refused allocation leaves it be.
  local _held <close>: Shielding = { task = task }
  task.shields = task.shields + 1
  fn()
end

--- Starts `fn` as a task of its own, run once the calling task waits.
function Poll.spawn(fn: function()): Poll.Task
  current("Poll.spawn", 2)
  return start(fn)
end

--- Ends every task where it waits, closing its pending `<close>`
--- variables, and marks each ended, so a handle kept past the run
--- behaves as one. What a `<close>` handler raises is dropped: the run
--- is already ending with an error of its own.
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

--- How long the next `poll` may wait, in the milliseconds [`sys.poll`]
--- counts, rounded up so a wait with time left never polls for none: 0
--- while a task is ready, until the nearest time wait, or -1 for no limit.
--- It may be less where the nearest timer's task has gone on to a later
--- wait ([`trued`]): the run then looks again, sooner than it must. It is
--- exact where no descriptor is waited on, so a run none can wake is
--- known, and on a clock a test holds, which goes on by what it is told
--- here.
local function next_timeout(loop: Loop): integer
  if #loop.ready > 0 then return 0 end
  if loop.waited == 0 or sys.clock_gettime ~= host_clock then local _ = nearest(loop) end
  if loop.timer_count == 0 then return -1 end
  local left = assert(loop.timers[1]).timer_at - Clock.monotonic_ns()
  if left <= 0 then return 0 end
  return math.min(Clock.ceil(left, MS), Clock.ceil(Poll.MOST_NS, MS))
end

--- Brings the run's epoll set `epoll` up to the waits on each descriptor of `dirty`: adds one newly watched, and
--- changes one whose events changed. A change that fails marks the set stale.
local function epoll_sync(loop: Loop, epoll: integer)
  local dirty = loop.dirty
  if next(dirty) == nil then return end
  -- Another table for what a finalizer marks meanwhile: a key set in the one walked may end the walk.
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

--- A new epoll instance; -1 where there is none to be had.
local function epoll_new(): integer
  local fd, _, _ = sys.epoll_create()
  return fd or -1
end

--- The run's epoll set, brought up to the run's waits; nil where there is none ([`Loop`]'s `epoll`). A descriptor
--- number closed or made another file's since the last poll ([`process.epoll_closed`]) is taken out and added again, so
--- a file that took the number is watched, and a number left closed is refused and polled with poll(2), which
--- returns POLLNVAL for it. The set is made anew the first time, where it may hold what the run does not watch, where more numbers
--- were closed than are kept, and where another process made it: a child forked during the run shares the parent's
--- instance, so it changes nothing in it and makes its own.
local function epoll_of(loop: Loop): integer?
  if loop.epoll_none == true then return nil end
  local epoll = loop.epoll
  -- An instance whose number a program closed, or put a file on with `dup2`, is no longer the run's to close. Past the
  -- numbers kept that cannot be told: the run gives its own up rather than close the program's.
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
          -- Fails where the number is closed, or names a file the set does not hold: the file added under it, if still
          -- open elsewhere, stays, and its events come under a tag the run no longer knows.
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
  -- Each instance is the run's as soon as it is made, with nothing between that may be refused memory: a run that ends
  -- there closes it.
  loop.epoll_pid, loop.epoll_stale = pid, true
  loop.epoll = epoll_new()
  -- A number closed under a wait must poll as closed, as poll(2) returns it: the instance is made again while it took
  -- one, each held until the next is made so none takes the same number.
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

--- Adds to `hits` each wait on the descriptor of `entry` that `happened`, what a poll found of it, answers: each is
--- given only the events it asked for, and an error or hang-up, as an entry of its own would be.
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

--- `timeout`, or 0 where a finalizer run since it was settled woke a task, which waits for no poll. A call of it runs
--- the finalizers due, and nothing after it before the poll makes another due.
local function limit_of(loop: Loop, timeout: integer): integer
  return if #loop.ready > 0 then 0 else timeout end
end

--- Waits in the run's epoll set for as long as `timeout` and adds to `hits` the waits it ends; false
--- where the run polls with poll(2) instead -- there is no set, or a descriptor is not in it. An event of a
--- descriptor nothing waits on now, left in the set for its next wait ([`leave`]), takes it out; one of a descriptor
--- the run did not add under that tag marks the set to be made again.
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

--- Waits on every watched descriptor for as long as `timeout`, and
--- wakes each wait whose descriptor is ready, or in error or hung up,
--- which its read or write then reports. A descriptor is polled once
--- for the union of what its waits ask. Every descriptor of a wait is
--- recorded before any wait is woken, which changes what is polled.
local function poll_once(loop: Loop, timeout: integer)
  if loop.waited == 0 and timeout < 0 then
    error("poll: every task waits on another: none can go on", 0)
  end
  -- Nothing to ask the system: no task waits on a descriptor, and one is ready to go on, so there is no time to pass.
  if loop.waited == 0 and #loop.ready > 0 then return end
  -- A signal a Signal.guard catches only cuts this poll short, and the
  -- loop waits on: what one means -- end every wait, or stop taking
  -- work and drain it, as Net.serve does -- is the run's to say, by a
  -- task that waits on the guard (`g:wait`).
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
      -- None where a finalizer run since ended the last wait on it.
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
    -- One batch a turn, then the poll and the clock, so tasks woken
    -- at once -- a cancelled one waiting in a loop -- cannot hold back
    -- those waiting on a descriptor or on time.
    local batch = loop.ready
    loop.ready = {}
    for _, wakened in ipairs(batch) do
      -- One killed by a task earlier in the batch is passed by.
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

--- Wakes every wait on `fd` as though it were ready, for a module
--- about to close it: each waiting task, looking again, finds it closed
--- rather than waiting on a number the next descriptor opened may take.
--- The run then watches it no more, though a copy of it is open elsewhere.
--- Outside a run it does nothing.
function Poll.closing(fd: integer)
  answer_waits(fd, sys.POLLNVAL)
  local loop = ongoing.loop
  if loop == nil then return end
  local entry = loop.watched[fd]
  if entry ~= nil and entry.count == 0 then epoll_drop(loop, fd, entry) end
end

--- Wakes each wait on `fd` that asks for any of `events` ([`sys.POLLIN`], [`sys.POLLOUT`]) as though it had them, each
--- given only what it asked: for a module that read what
--- they wait for into a buffer of its own: a task that read a descriptor another waits on has taken what would have
--- woken it, and the other, looking again, finds it in the buffer rather than waiting on a descriptor now empty.
--- Outside a run, and for a descriptor nothing waits on, it does nothing.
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

--- Whether the caller is a task of a running [`Poll.run`], whose waits
--- let the other tasks run: what a module asks that must act
--- differently there -- refuse a call that cannot run in a task, or
--- wait through the run for what a task of it holds. It returns true,
--- too, in a `<close>` handler of a task being killed, where no wait
--- goes through the run: a wait on one descriptor or a notifier raises
--- there, and [`Poll.ready`] and [`Clock.sleep`] hold the thread.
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
  -- Asked by each channel and socket call, so what a task that is not cancelled pays comes first: a task that may wait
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
  -- Set here, under the pcall, whose own call may be refused the stack it needs: set before it, a refusal would leave
  -- the loop set for every later run.
  ongoing.loop = loop
  start(main)
  turn()
end

--- Runs `main` as the first task and every task it spawns, returning
--- once all have ended. It raises what a task raised, with the task's
--- stack beneath a message, having closed the rest; and raises when
--- every task left waits on another, which none could ever wake. It
--- cannot be called from within a task.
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

--- Calls `f` where its tasks can run: in the calling task where a run
--- is in progress, and as the first task of a [`Poll.run`] of its own
--- otherwise. It is for a function that spawns tasks and does not know
--- which its caller is in. Like [`Poll.run`] it returns nothing: `f`
--- keeps what it made in a local of the caller's.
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
--- The two differ in three things, each of which is the run's:
---
--- * A task `f` spawned that outlives it. In a task, `within` returns as
---   `f` does, a plain call, and the task goes on in the caller's run,
---   which waits for it. Outside a run the run is `within`'s own, and
---   returns only once every task has ended, as [`Poll.run`] does. An `f`
---   that joins or kills what it spawned before it returns leaves
---   nothing to differ.
--- * An error `f` raises. In a task `within` raises it as `f` did, for
---   the caller to catch, and the tasks `f` spawned go on. Outside a run
---   it raises what [`Poll.run`] does: every other task closed first, and
---   a message with `f`'s stack beneath it -- what the caller's run
---   raises too, of an error its task did not catch. A value that is no
---   string is raised as it is in both.
--- * A cancel. In a task, `f`'s waits fail as "cancelled" once the
---   calling task is cancelled. A run of `within`'s own has no task the
---   caller holds, and nothing cancels it.
---
--- An error a task `f` spawned raises ends the run in both: the caller's
--- run, or `within`, raises it. In a run but outside a task's own
--- coroutine (a coroutine a task made, a `<close>` handler as the run
--- closes its tasks) `f` is called where it is, and its
--- [`Poll.spawn`] raises as it does there.
function Poll.within(f: function())
  if ongoing.loop ~= nil then
    f()
    return
  end
  Poll.run(f)
end

return Poll
