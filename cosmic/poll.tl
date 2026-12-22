--- Tasks that wait on descriptors and time together: many functions
--- running in one thread, each running until it waits, while the others
--- run in turn -- the loop a server serves many connections on. A read
--- or a write of a [`Net.Conn`] may let them run though it need not wait,
--- where its task has held the thread for a millisecond.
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
local errors = require("internal.cosmic.errors")
local Failure = require("cosmic.failure")
local Heap = require("internal.cosmic.heap")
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
    --- every one after, fail at once with a Failure of kind "cancelled" --
    --- but for one in [`Poll.shielded`], which waits on as though the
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
--- How many done waits the timer heap holds before it is rebuilt
--- without them, however few are live: rebuilding a small heap saves
--- nothing.
local STALE_FLOOR <const> = 64

--- One wait a task is parked in, and what ends it: a descriptor ready, a
--- time reached, a task joined. `done` is set once one of them has
--- ended it, so the others that still hold it pass it by.
local record Wait
  task: State
  fd?: integer
  events?: integer
  --- For a wait on several descriptors ([`Poll.ready`]) in place of
  --- `fd` and `events`: each descriptor, its events, and what happened
  --- to it, by place: a place absent from `answers` has nothing yet.
  fds?: {integer}
  masks?: {integer}
  answers?: mut {integer: integer}
  --- Set for a wait on one descriptor whose owner says of its close ([`Waits.owned`]).
  owned?: boolean
  --- Its descriptor's entry among the run's, while it waits on `fd`.
  mut watch?: Watch
  --- Its descriptors' entries among the run's, while it waits on `fds`.
  mut watches?: mut {Watch}
  mut at?: integer
  --- When it began among the run's waits: the order those a poll finds
  --- ready together are woken in, and the tie-break between timers.
  mut seq?: integer
  --- Set while it is in the run's `timers`, done or not.
  mut in_heap?: boolean
  --- The task a join waits on.
  joined?: State
  --- The notifier a wait for a notice is in the waiters of, until it ends.
  mut gate?: NotifierState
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
  fd: integer
  mask: integer
  --- Its place among the wait's `fds`, 0 for a wait on one descriptor.
  place: integer
  --- Its place in its descriptor's `watches`.
  mut index: integer
end

--- A descriptor the run polls, and every wait on it.
local record Watched
  --- Its place in the run's `fds` and `events`.
  mut slot: integer
  --- Its waits, from 1 to `count`: a wait that ends is replaced by the
  --- last, so a map keeps no hole in an array.
  watches: mut {integer: Watch}
  mut count: integer
  --- How many of `watches` ask each mask: the descriptor's events are
  --- their union.
  masks: mut {integer:integer}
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

--- The wait in slot `i` of `heap`, which holds a wait in each slot from 1 to
--- the run's `timer_count`; every caller reads one of those.
local function wait_at(heap: {integer: Wait}, i: integer): Wait
  return (assert(heap[i], "poll: the timer heap holds a wait in every slot to timer_count"))
end

local function earlier(a: Wait, b: Wait): boolean
  local a_at, b_at = assert(a.at), assert(b.at)
  if a_at ~= b_at then return a_at < b_at end
  return assert(a.seq) < assert(b.seq)
end

--- Rebuilds the run's timers from the waits not done. `at` then `seq`
--- orders every pair of waits, so the rebuilt heap pops them in the same
--- order the old one would have.
local function compact_timers()
  local loop = running()
  local heap, kept = loop.timers, 0
  local size = loop.timer_count
  for i = 1, size do
    local w = wait_at(heap, i)
    if w.done == true then
      w.in_heap = false
    else
      kept = kept + 1
      heap[kept] = w
    end
  end
  for i = size, kept + 1, -1 do
    heap[i] = nil
  end
  loop.timer_count = kept
  loop.stale = 0
  Heap.make(heap, kept, earlier)
end

--- Takes `fd`, which nothing waits on now, out of the run's epoll set, while the number still names the file
--- added. The last wait on it to leave does so at once, unless its owner says of its close ([`leave`]): a module that closes it next and opens another under its number, as curl and c-ares close their sockets,
--- tells no one, and the set would watch the old file in the new one's place. A failure (the number closed already)
--- leaves at most the old file, whose events come under a tag the run no longer knows ([`epoll_ready`]). A child
--- forked during the run leaves its parent's set alone ([`epoll_of`]).
local function epoll_drop(loop: Loop, fd: integer)
  loop.unadded[fd] = nil
  if loop.registered[fd] == nil then return end
  loop.registered[fd], loop.tagged[fd] = nil, nil
  local epoll = loop.epoll
  if epoll ~= nil and loop.epoll_pid == sys.getpid() then
    local _, _, _ = sys.epoll_ctl(epoll, "del", fd, 0, 0)
  end
end

--- Enters `w`'s wait on `fd` for `mask` among the waits on `fd`, whose
--- polled events take in `mask`, and returns its entry there.
local function enter(loop: Loop, w: Wait, fd: integer, mask: integer, place: integer): Watch
  local entry = loop.watched[fd]
  if entry == nil then
    local slot = loop.slots + 1
    local made = table.remove(loop.spare)
    if made ~= nil then
      made.slot = slot
    else
      made = { slot = slot, watches = {}, count = 0, masks = {} }
    end
    loop.slots = slot
    loop.fds[slot], loop.events[slot] = fd, 0
    loop.watched[fd] = made
    entry = made
  end
  local index = entry.count + 1
  local watch: Watch = { wait = w, fd = fd, mask = mask, place = place, index = index }
  entry.watches[index] = watch
  entry.count = index
  entry.masks[mask] = (entry.masks[mask] or 0) + 1
  local was = assert(loop.events[entry.slot])
  loop.events[entry.slot] = was | mask
  -- A descriptor left in the set for these very events costs it nothing.
  if loop.registered[fd] ~= was | mask and loop.epoll_none ~= true then loop.dirty[fd] = true end
  return watch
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
  local count = entry.count
  local last = assert(watches[count])
  watches[watch.index], last.index = last, watch.index
  watches[count] = nil
  entry.count = count - 1
  if count == 1 then
    if watch.wait.owned ~= true or watch.wait.hit ~= true or loop.registered[fd] == nil then
      epoll_drop(loop, fd)
    end
    local slot, top = entry.slot, loop.slots
    local moved = assert(loop.fds[top])
    local moved_events = assert(loop.events[top])
    loop.fds[slot], loop.events[slot] = moved, moved_events
    local moved_entry = assert(loop.watched[moved], "poll: every polled descriptor is watched")
    moved_entry.slot = slot
    loop.fds[top], loop.events[top] = nil, nil
    loop.slots = top - 1
    loop.watched[fd] = nil
    -- Emptied whole, so an enter cut short (memory refused) leaves no
    -- mask to the descriptor that takes it next.
    for mask in pairs(entry.masks) do
      entry.masks[mask] = nil
    end
    if #loop.spare < SPARE_MOST then loop.spare[#loop.spare + 1] = entry end
    return
  end
  local left = assert(entry.masks[watch.mask], "poll: a watch's mask is counted while it is entered") - 1
  if left > 0 then
    entry.masks[watch.mask] = left
    return
  end
  entry.masks[watch.mask] = nil
  local events = 0
  for mask in pairs(entry.masks) do
    events = events | mask
  end
  if events ~= loop.events[entry.slot] and loop.epoll_none ~= true then loop.dirty[fd] = true end
  loop.events[entry.slot] = events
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

--- Takes a notifier wait from its waiters, the rest left in their order.
--- Linear in the waiters, as is the removal in [`notify_one`]: a list is
--- the tasks parked on one condition, and a wake costs more than the shift.
local function ungate(w: Wait)
  local waiters = assert(w.gate).waiters
  for i = 1, #waiters do
    if waiters[i] == w then
      table.remove(waiters, i)
      return
    end
  end
end

--- Marks `w` done: it leaves what is polled now, and the joiners of
--- a task still running; and the timer heap once it reaches the top,
--- or once the done waits there outnumber the live ones and the heap is
--- rebuilt without them.
local function finish(loop: Loop, w: Wait)
  w.done = true
  local joined = w.joined
  -- A task that has ended wakes its joiners while it walks them, and
  -- is marked ended first, so none is taken from under the walk.
  if joined ~= nil and not joined.ended then unjoin(w) end
  if w.gate ~= nil then ungate(w) end
  local watch, watches = w.watch, w.watches
  if watch ~= nil then
    leave(loop, watch)
    w.watch = nil
  elseif watches ~= nil then
    for _, each in ipairs(watches) do
      leave(loop, each)
    end
    w.watches = nil
  end
  if w.in_heap == true then
    local stale = loop.stale + 1
    loop.stale = stale
    if stale > STALE_FLOOR and stale * 2 > loop.timer_count then
      compact_timers()
    end
  end
end

--- Wakes `w`, once: the run resumes its task with `ok` and `why`.
local function wake(w: Wait, ok: boolean, why: string, notice?: NotifierState)
  if w.done == true then return end
  local loop = running()
  finish(loop, w)
  local task = w.task
  task.parked = nil
  task.woken_ok, task.woken_why, task.notice = ok, why, notice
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
  local task = loop.tasks[coroutine.running()] -- checked: field_unknown -- untyped: call
  if task == nil then error("poll: " .. what .. " outside a task's own coroutine", level + 1) end
  if task.killed then error("poll: " .. what .. " while its task is killed", level + 1) end
  return task
end

--- Parks `task` in `w`, bounded by `timeout_ns`, and returns what ends
--- it. A cancelled task still yields, woken at once, so a task that
--- waits in a loop lets the others run.
local function park(task: State, w: Wait, timeout_ns: integer?): boolean, string
  task.parked = w
  local loop = running()
  local seq = loop.seq + 1
  loop.seq = seq
  w.seq = seq
  if task.cancelled and task.shields == 0 then
    wake(w, false, Poll.CANCELLED)
  else
    local w_fd = w.fd
    local w_fds = w.fds
    if w_fd ~= nil then
      w.watch = enter(loop, w, w_fd, assert(w.events), 0)
    elseif w_fds ~= nil then
      local watches: mut {Watch} = {}
      w.watches = watches
      local masks = assert(w.masks)
      for place, fd in ipairs(w_fds) do
        local watch = enter(loop, w, fd, Array.at(masks, place), place)
        watches[#watches + 1] = watch
      end
    end
    if timeout_ns ~= nil then
      w.at, w.in_heap = Clock.monotonic_ns() + timeout_ns, true
      local count = loop.timer_count + 1
      loop.timer_count = count
      Heap.push(loop.timers, count, w, earlier)
    end
  end
  task.waiting = true
  local ok, why = coroutine.yield(w) -- checked: field_unknown -- untyped: call
  task.waiting = false
  if w.done ~= true then error("poll: a task was resumed other than by Poll.run", 2) end
  if ok == true then return true, "" end
  if ok == false and why is string then return false, why end
  error("poll: a task was resumed other than by Poll.run", 2)
end

--- Ends `task`, suspended, as a Task's `kill` says: its wait is marked
--- done and its wakes taken from the ready queue, so nothing resumes
--- it, and it is settled as ended before what its closing raised is
--- raised.
local function close_task(task: State)
  task.killed = true
  local parked = task.parked
  if parked ~= nil then
    finish(running(), parked)
    task.parked = nil
  end
  local queue = running().ready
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
  running().tasks[task.co] = nil
  running().live = running().live - 1
  for _, w in ipairs(task.joiners) do
    wake(w, false, Poll.CANCELLED)
  end
  if not closed then error(err, 0) end
end

--- What a run keeps of a task, which `spawn` returns.
local class State is Poll.Task
  co: thread -- declared: thread_type
  --- The run the task belongs to: a handle kept past it behaves as a
  --- task that has ended.
  loop: Loop
  mut started: boolean
  --- Set while the task is yielded in one of this module's waits.
  mut waiting: boolean
  mut ended: boolean
  --- Set for a task killed, or one a failed run closed where it waited.
  mut killed: boolean
  mut cancelled: boolean
  --- How many [`Poll.shielded`] calls the task is in: while any, a
  --- cancel wakes none of its waits.
  mut shields: integer
  mut parked?: Wait
  --- What its wait returns, once the task is among the run's `ready`.
  mut woken_ok: boolean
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
    local w: Wait = { task = task, joined = self }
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
    if parked ~= nil and self.shields == 0 then wake(parked, false, Poll.CANCELLED) end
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
  wake(w, true, "", one)
end

--- What a run keeps of a notifier, which [`Poll.notifier`] returns.
local class NotifierState is Poll.Notifier
  loop: Loop
  --- The waits in it, longest first.
  mut waiters: mut {Wait}

  function wait(self, timeout_ns?: integer): (true) | (nil, Failure)
    local task = current("Notifier:wait", 2)
    Poll.checked_ns(timeout_ns, "poll", "timeout_ns", 2)
    if self.loop ~= ongoing.loop then
      error("poll: Notifier:wait on a notifier of another run", 2)
    end
    local w: Wait = { task = task, gate = self }
    self.waiters[#self.waiters + 1] = w
    local ok, why = park(task, w, timeout_ns)
    return answered(ok, why)
  end

  function notify_one(self)
    if self.loop ~= ongoing.loop or running().closing == true then return end
    local first = table.remove(self.waiters, 1)
    if first ~= nil then notice(first, self) end
  end

  function notify_all(self)
    if self.loop ~= ongoing.loop or running().closing == true then return end
    local woken = self.waiters
    self.waiters = {}
    for _, w in ipairs(woken) do
      notice(w)
    end
  end

  function waiting(self): integer
    if self.loop ~= ongoing.loop then return 0 end
    return #self.waiters
  end
end

--- A run's state while [`Poll.run`] runs; nil otherwise.
local record Loop
  tasks: mut {thread: State} -- declared: thread_type
  mut live: integer
  --- The tasks to resume, each once: a task is parked in one wait, which
  --- wakes it once, and what it returns is kept on the task.
  mut ready: mut {State}
  --- What [`sys.poll`] is handed, kept as waits begin and end: each
  --- descriptor waited on, and the union of the events its waits ask,
  --- by slot, from 1 to `slots`. A descriptor that leaves is replaced by
  --- the last, so these are maps that keep no hole in an array;
  --- [`poll_once`] copies them into the arrays [`sys.poll`] takes.
  fds: mut {integer: integer}
  events: mut {integer: integer}
  mut slots: integer
  watched: mut {integer:Watched}
  --- Entries of `watched` whose last wait left, kept to be taken again,
  --- empty, by the next descriptor watched: a wait on a descriptor
  --- alone, the common one, then makes no tables for it.
  spare: mut {Watched}
  --- Time waits, a binary heap on `at` then `seq`.
  timers: mut {integer: Wait}
  --- How many slots of `timers`, from 1, hold a wait.
  mut timer_count: integer
  --- How many of `timers` are done: each leaves only on reaching the
  --- top, or when the heap is rebuilt without them.
  mut stale: integer
  mut seq: integer
  --- When the task running now first called [`Waits.give_way`] since it was
  --- resumed; nil before it does.
  mut held_since?: integer
  --- Set while the run closes its tasks, when nothing may start or wait.
  mut closing?: boolean
  --- On Linux, the epoll instance its descriptors are watched in, made at the run's first poll and closed with it (one
  --- whose number a program took is not the run's to close): a poll then costs what is ready, not every descriptor
  --- watched, which an idle connection held open would add to. Nil before that, and where there is none, as on macOS,
  --- where `fds` and `events` go to [`sys.poll`].
  mut epoll?: integer
  --- The process that made `epoll`: a child forked during the run would share the instance, and makes its own.
  mut epoll_pid?: integer
  --- Whether `epoll_create` failed: the run polls `fds` from then on.
  mut epoll_none?: boolean
  --- Whether the epoll set may hold what the run does not watch: a change of it failed, or it reported a descriptor
  --- under a tag the run did not add it with. The next poll makes it again ([`epoll_of`]).
  mut epoll_stale?: boolean
  --- The last tag a descriptor was added to `epoll` under: each add takes the next, wrapping past 2^32 - 1, so an event
  --- of a descriptor of the same number added before, and closed without leaving the set, is told from one of the
  --- descriptor watched now.
  mut tags: integer
  --- The events each descriptor is in the epoll set for, and the tag it was added under.
  mut registered: mut {integer:integer}
  mut tagged: mut {integer:integer}
  --- Descriptors whose waits changed since the set was last brought up to them ([`epoll_sync`]): a wait entered and
  --- left between two polls costs the set nothing.
  mut dirty: mut {integer:boolean}
  --- Descriptors the epoll set refused (a regular file, EPERM; one not open, EBADF): the run polls with poll(2) while
  --- any is watched, which returns those at once.
  mut unadded: mut {integer:boolean}
end

--- Takes the nearest wait from the run's timers.
local function pop_timer(): Wait
  local loop = running()
  local top = Heap.pop(loop.timers, loop.timer_count, earlier)
  loop.timer_count = loop.timer_count - 1
  top.in_heap = false
  if top.done == true then loop.stale = loop.stale - 1 end
  return top
end

local function began_first(a: Wait, b: Wait): boolean
  return assert(a.seq) < assert(b.seq)
end

--- Wakes each of `hits` as ready, in the order they began.
local function wake_hits(hits: mut {Wait})
  if #hits > 1 then table.sort(hits, began_first) end
  for _, w in ipairs(hits) do
    wake(w, true, "")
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
  local task = active.tasks[coroutine.running()] -- checked: field_unknown -- untyped: call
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

--- [`sys.poll`] for `ms` milliseconds, or, while a test holds the clock, for as long on that clock, which `deadline`
--- is a reading of.
local function polled_for(fds: {integer}, masks: {integer}, ms: integer, deadline: integer?): ({integer}) | (nil, string, integer)
  local held_for = Waits.held_for
  if held_for == nil then return sys.poll(fds, masks, ms) end
  held_for(function(slice: integer): boolean
    local revents, _ = sys.poll(fds, masks, slice)
    if revents == nil then return true end
    for _, happened in ipairs(revents) do
      if happened ~= 0 then return true end
    end
    return false
  end, ms, deadline)
  -- What the look found is there still.
  return sys.poll(fds, masks, 0)
end

--- Holds the thread in [`sys.poll`] until one of `fds` has its mask of
--- `masks`, `timeout_ns` passes, or a signal the innermost guard caught
--- and has not read ends the wait: the events each descriptor had, by
--- its place, or nil and why ([`Poll.TIMEOUT`], [`Poll.INTERRUPTED`],
--- or why the poll failed). A signal that ends [`sys.poll`] early with
--- nothing ready and is not the guard's leaves it waiting.
local function held_wait(fds: {integer}, masks: {integer}, timeout_ns: integer?): {integer}?, string
  local deadline = if timeout_ns ~= nil then Clock.monotonic_ns() + timeout_ns else nil end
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
    local revents, trouble = polled_for(polled, polled_masks, ms, deadline)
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
                       what: string, owned?: boolean): boolean, string
  Poll.checked_ns(timeout_ns, "poll", "timeout_ns", 3)
  checked_fd(fd, "fd", 3)
  checked_events(events, "events", 3)
  local task = waiting_task(what, 3)
  if task ~= nil then
    return park(task, { task = task, fd = fd, events = events, owned = owned }, timeout_ns)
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
  return loop.tasks[coroutine.running()] -- checked: field_unknown -- untyped: call
end

--- [`Poll.ready`] where no task can wait: holds the thread in
--- [`sys.poll`] until one of `fds` is ready or `timeout_ns` (no limit when
--- nil) has passed, polling again where a signal ends a poll early with
--- nothing ready.
local function held_ready(fds: {integer}, events: {integer}, timeout_ns: integer?): ({integer}) | (nil, Failure)
  local deadline = if timeout_ns ~= nil then Clock.monotonic_ns() + timeout_ns else nil end
  while true do
    local left = Clock.left(deadline)
    local revents, trouble = polled_for(fds, events, Poll.milliseconds(left), deadline)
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
    { task = task, fds = watched, masks = masks, answers = answers }, timeout_ns)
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
    { task = task, fds = watched, masks = masks, answers = answers }, timeout_ns)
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
  local ok, why = park(task, { task = task, expiry_ok = true }, ns)
  return answered(ok, why)
end

--- A new notifier for the tasks of the running [`Poll.run`] to wait on
--- and notify, as [`Poll.Notifier`] says. It raises outside a run.
function Poll.notifier(): Poll.Notifier
  local ongoing_loop = ongoing.loop
  if ongoing_loop == nil then error("poll: Poll.notifier outside Poll.run" .. OUTSIDE, 2) end
  local notifier: NotifierState = { loop = ongoing_loop, waiters = {} }
  return notifier
end

--- What [`Poll.waiters`] makes: each waiting task's notifier, made for
--- the wait.
local class WaitersState is Poll.Waiters
  outside: string
  set: mut {Poll.Notifier: boolean}

  function wait(self, timeout_ns?: integer): (true) | (nil, Failure)
    if timeout_ns == 0 then return nil, Failure.of_words(Poll.TIMEOUT) end
    if not Poll.in_task() then return nil, Failure.new(self.outside) end
    local notifier = Poll.notifier()
    self.set[notifier] = true
    local ok, why = notifier:wait(timeout_ns)
    self.set[notifier] = nil
    if ok == nil then return nil, why end
    return true
  end

  function wake(self)
    for notifier in pairs(self.set) do
      notifier:notify_all()
    end
  end
end

--- No tasks waiting yet, as [`Poll.Waiters`] says. A wait outside a task
--- fails with the message `outside`, which says what the caller cannot do there.
function Poll.waiters(outside: string): Poll.Waiters
  local made: WaitersState = { outside = outside, set = {} }
  return made
end

--- A new task running `fn`, ready to run.
local function start(fn: function()): Poll.Task
  local state: State = {
    co = coroutine.create(fn), loop = running(), started = false, waiting = false,
    ended = false, killed = false, cancelled = false, shields = 0, parked = nil, joiners = {},
    woken_ok = true, woken_why = "", notice = nil }
  running().tasks[state.co] = state
  running().live = running().live + 1
  local queue = running().ready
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
  local cos: mut {thread} = {} -- declared: thread_type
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

--- Resumes `task` with a wait's result and settles what it did next:
--- ended, parked in a wait, or raised.
local function step(task: State, ok: boolean, why: string)
  running().held_since = nil
  local resumed, err: boolean, any
  if task.started then
    resumed, err = coroutine.resume(task.co, ok, why) -- checked: overload_none -- untyped: call
  else
    task.started = true
    resumed, err = coroutine.resume(task.co)
  end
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
  if coroutine.status(task.co) == "dead" then
    task.ended = true
    running().tasks[task.co] = nil
    running().live = running().live - 1
    for _, w in ipairs(task.joiners) do
      wake(w, true, "")
    end
  elseif not task.waiting then
    error("poll: a task yielded other than through cosmic.poll", 0)
  end
end

--- How long the next `poll` may wait, in the milliseconds [`sys.poll`]
--- counts, rounded up so a wait with time left never polls for none: 0
--- while a task is ready, until the nearest time wait, or -1 for no limit.
local function next_timeout(): integer
  local loop = running()
  if #loop.ready > 0 then return 0 end
  while loop.timer_count > 0 and wait_at(loop.timers, 1).done == true do pop_timer() end
  if loop.timer_count == 0 then return -1 end
  local left = assert(wait_at(loop.timers, 1).at) - Clock.monotonic_ns()
  if left <= 0 then return 0 end
  return math.min(Clock.ceil(left, MS), Clock.ceil(Poll.MOST_NS, MS))
end

--- Brings the run's epoll set `epoll` up to the waits on each descriptor of `dirty`: adds one newly watched, and
--- changes one whose events changed. A change that fails marks the set stale.
local function epoll_sync(loop: Loop, epoll: integer)
  local registered, tagged, unadded = loop.registered, loop.tagged, loop.unadded
  for fd in pairs(loop.dirty) do
    loop.dirty[fd] = nil
    local entry = loop.watched[fd]
    local have = registered[fd]
    if entry ~= nil then
      local want = assert(loop.events[entry.slot])
      if have == nil then
        local tag = loop.tags % 0xFFFFFFFF + 1
        loop.tags = tag
        local ok, _, _ = sys.epoll_ctl(epoll, "add", fd, want, tag)
        if ok then
          registered[fd], tagged[fd], unadded[fd] = want, tag, nil
        else
          unadded[fd] = true
        end
      elseif have ~= want then
        local ok, _, _ = sys.epoll_ctl(epoll, "mod", fd, want, assert(tagged[fd]))
        if ok then
          registered[fd] = want
        else
          loop.epoll_stale = true
        end
      end
    end
  end
end

--- Whether the run's epoll descriptor `epoll` is still the instance it made, given `closed`, what
--- [`sys.epoll_closed`] read: a program that closes descriptors it did not open, or puts a file on that number with
--- `dup2`, takes it from the run, which then neither waits in it nor closes it.
local function epoll_kept(epoll: integer, closed: {integer} | boolean): boolean
  -- Past the kept numbers, an epoll instance on the number may be the program's own: the run gives up its own rather
  -- than close what it cannot tell apart.
  if closed is boolean then return closed end
  for _, fd in ipairs(closed) do
    if fd == epoll then return false end
  end
  return true
end

--- The run's epoll set, brought up to the run's waits; nil where there is none ([`Loop`]'s `epoll`). A descriptor
--- number closed or made another file's since the last poll ([`sys.epoll_closed`]) is taken out and added again, so
--- a file that took the number is watched, and a number left closed is refused and polled with poll(2), which
--- returns POLLNVAL for it. The set is made anew the first time, where it may hold what the run does not watch, where more numbers
--- were closed than are kept, and where another process made it: a child forked during the run shares the parent's
--- instance, so it changes nothing in it and makes its own.
local function epoll_of(loop: Loop): integer?
  if loop.epoll_none == true then return nil end
  local closed = sys.epoll_closed()
  local pid = sys.getpid()
  local epoll = loop.epoll
  if epoll ~= nil and not epoll_kept(epoll, closed) then
    loop.epoll, epoll = nil, nil
  end
  if epoll ~= nil and loop.epoll_stale ~= true and loop.epoll_pid == pid then
    if not closed is boolean then
      for _, fd in ipairs(closed) do
        if loop.registered[fd] ~= nil then
          loop.registered[fd], loop.tagged[fd] = nil, nil
          -- Fails where the number is closed, or names a file the set does not hold: the file added under it, if still
          -- open elsewhere, stays, and its events come under a tag the run no longer knows.
          local _, _, _ = sys.epoll_ctl(epoll, "del", fd, 0, 0)
          loop.dirty[fd] = true
        end
      end
    end
    epoll_sync(loop, epoll)
    if loop.epoll_stale ~= true then return epoll end
  end
  if epoll ~= nil then
    loop.epoll = nil
    local _, _ = sys.close(epoll)
  end
  local made, _, _ = sys.epoll_create()
  -- A number closed under a wait must poll as closed, as poll(2) returns it: the instance is made again while it took
  -- one, each held until the next is made so none takes the same number.
  local held: mut {integer} = {}
  while made ~= nil and loop.watched[made] ~= nil do
    held[#held + 1] = made
    local again, _, _ = sys.epoll_create()
    made = again
  end
  for _, fd in ipairs(held) do
    local _, _ = sys.close(fd)
  end
  -- The run's own closes, which the next poll would read as a program's close of the new instance's number.
  local _ = sys.epoll_closed()
  if made == nil then
    loop.epoll_none, loop.dirty = true, {}
    return nil
  end
  loop.epoll, loop.epoll_pid, loop.epoll_stale = made, pid, nil
  loop.registered, loop.tagged, loop.unadded, loop.dirty = {}, {}, {}, {}
  for fd in pairs(loop.watched) do
    loop.dirty[fd] = true
  end
  epoll_sync(loop, made)
  return made
end

--- Adds to `hits` each wait on `fd` that `happened`, what a poll found of it, answers: each is given only the events it
--- asked for, and an error or hang-up, as an entry of its own would be.
local function hit(loop: Loop, fd: integer, happened: integer, hits: mut {Wait})
  local entry = assert(loop.watched[fd], "poll: every polled descriptor is watched")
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

--- Waits in the run's epoll set for as long as `timeout` and adds to `hits` the waits it ends; false
--- where the run polls with poll(2) instead -- there is no set, or a descriptor is not in it. An event of a
--- descriptor nothing waits on now, left in the set for its next wait ([`leave`]), takes it out; one of a descriptor
--- the run did not add under that tag marks the set to be made again.
local function epoll_ready(loop: Loop, timeout: integer, hits: mut {Wait}): boolean
  local epoll = epoll_of(loop)
  if epoll == nil or next(loop.unadded) ~= nil then return false end
  local ready, trouble = sys.epoll_wait(epoll, timeout)
  if ready == nil then error("poll: " .. trouble, 0) end
  for i = 1, #ready, 3 do
    local fd = assert(ready[i])
    if loop.tagged[fd] ~= ready[i + 1] then
      loop.epoll_stale = true
    elseif loop.watched[fd] == nil then
      epoll_drop(loop, fd)
    else
      hit(loop, fd, assert(ready[i + 2]), hits)
    end
  end
  return true
end

--- Waits on every watched descriptor for as long as `timeout`, and
--- wakes each wait whose descriptor is ready, or in error or hung up,
--- which its read or write then reports. A descriptor is polled once
--- for the union of what its waits ask. Every descriptor of a wait is
--- recorded before any wait is woken, which changes what is polled.
local function poll_once(timeout: integer): boolean
  local loop = running()
  if loop.slots == 0 and timeout < 0 then
    error("poll: every task waits on another: none can go on", 0)
  end
  -- A signal a Signal.guard catches only cuts this poll short, and the
  -- loop waits on: what one means -- end every wait, or stop taking
  -- work and drain it, as Net.serve does -- is the run's to say, by a
  -- task that waits on the guard (`g:wait`).
  local hits: mut {Wait} = {}
  if not epoll_ready(loop, timeout, hits) then
    local all, events: mut {integer}, mut {integer} = {}, {}
    for slot = 1, loop.slots do
      local fd, asked = assert(loop.fds[slot]), assert(loop.events[slot])
      all[#all + 1] = fd
      events[#events + 1] = asked
    end
    local polled, trouble = sys.poll(all, events, timeout)
    if polled == nil then error("poll: " .. trouble, 0) end
    for slot, happened in ipairs(polled) do
      if happened ~= 0 then hit(loop, assert(all[slot]), happened, hits) end
    end
  end
  wake_hits(hits)
  return #hits > 0
end

--- Wakes every time wait whose time has come.
local function expire()
  local loop = running()
  if loop.timer_count == 0 then return end
  local t = Clock.monotonic_ns()
  while loop.timer_count > 0 and (wait_at(loop.timers, 1).done == true or assert(wait_at(loop.timers, 1).at) <= t) do
    local w = pop_timer()
    if w.done ~= true then
      if w.expiry_ok == true then wake(w, true, "") else wake(w, false, Poll.TIMEOUT) end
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
        step(wakened, wakened.woken_ok, wakened.woken_why)
      else
        local notice_lost = wakened.notice
        if notice_lost ~= nil then notice_lost:notify_one() end
      end
    end
    if loop.live == 0 then break end
    local timeout = next_timeout()
    local held_for = Waits.held_for
    if held_for ~= nil and timeout ~= 0 then
      held_for(poll_once, timeout, if loop.timer_count > 0 then wait_at(loop.timers, 1).at else nil end)
    else
      local _ = poll_once(timeout)
    end
    expire()
  end
end

--- Wakes every wait on `fd` as though it had `answer` (a mask, for a
--- wait on several descriptors).
local function answer_waits(fd: integer, answer: integer)
  local loop = ongoing.loop
  if loop == nil then return end
  local entry = loop.watched[fd]
  if entry == nil then return end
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
  wake_hits(hits)
end

--- Wakes every wait on `fd` as though it were ready, for a module
--- about to close it: each waiting task, looking again, finds it closed
--- rather than waiting on a number the next descriptor opened may take.
--- The run then watches it no more, though a copy of it is open elsewhere.
--- Outside a run it does nothing.
function Poll.closing(fd: integer)
  answer_waits(fd, sys.POLLNVAL)
  local loop = ongoing.loop
  if loop ~= nil then epoll_drop(loop, fd) end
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
  if entry == nil then return end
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
  wake_hits(hits)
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

--- The host's clock, which a turn is measured on even while a test holds the clock: a held one stands still while a
--- task runs, so a busy one would never give way.
local function host_monotonic(): integer
  return (assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)))
end

Waits.owned = function(fd: integer, events: integer, timeout_ns: integer?): boolean, string
  local ok, why = wait_on(fd, events, timeout_ns, "Poll.wait", true)
  if not ok then return false, why end
  return true, ""
end

Waits.give_way = function()
  local loop = ongoing.loop
  if loop == nil then return end
  local now = host_monotonic()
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
  local _, _ = park(task, { task = task, expiry_ok = true }, 0)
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
local function run_tasks(main: function())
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
  local loop: Loop = { tasks = {}, live = 0, ready = {}, fds = {}, events = {}, slots = 0, watched = {}, spare = {}, timers = {},
    timer_count = 0, stale = 0, seq = 0, tags = 0, registered = {}, tagged = {}, dirty = {}, unadded = {} }
  runs = runs + 1
  ongoing.loop = loop
  -- Nothing may allocate between setting `loop` and the pcall, or a
  -- refused allocation would raise past the teardown and leave `loop`
  -- set for every later run: so no closure is made here.
  local ok, err: boolean, any = pcall(run_tasks, main)
  if not ok then local _, _: boolean, any = pcall(close_all) end
  ongoing.loop = nil
  local epoll = loop.epoll
  if epoll ~= nil then
    loop.epoll = nil
    if epoll_kept(epoll, sys.epoll_closed()) then local _, _ = sys.close(epoll) end
  end
  if not ok then error(err, 0) end
end

--- Calls `f` where its tasks can run: in the calling task where a run
--- is in progress, and as the first task of a [`Poll.run`] of its own
--- otherwise. It is for a function that spawns tasks and does not know
--- which its caller is in. Like [`Poll.run`] it returns nothing: `f`
--- keeps what it made in a local of the caller's.
---
---     local function fetch_all(urls: {string}): {string}
---       local bodies: mut {string} = {}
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
