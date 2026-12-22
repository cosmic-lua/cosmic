--- Internal: how a wait of cosmic.clock reaches the event loop without
--- requiring cosmic.poll, which requires cosmic.clock. cosmic.poll sets
--- these when it loads; before then no task can be running, so a wait
--- blocks the process.

local type Failure = require("cosmic.failure")

local record Waits
  --- Whether the caller is a task of a running loop that can park: not
  --- killed, and not under a C call it cannot yield across.
  mut parks?: function(): boolean
  --- Parks the calling task for `ns` nanoseconds, of any length.
  mut delay?: function(ns: integer): (true) | (nil, Failure)
  --- [`Poll.wait`] on a descriptor whose owner says of its close: before
  --- it closes it, or puts another file on its number, it calls
  --- [`Poll.closing`], or does it through a call the core notes
  --- (`epoll_closed` of cosmic.sys: `close`, `dup2`, a socket's close).
  --- The run then keeps the descriptor in its epoll set from one wait to
  --- the next. A descriptor a library closes by itself, as curl and
  --- c-ares do, is waited on by [`Poll.wait`] alone: the next file under
  --- its number would be taken for it, and never watched. True, or false
  --- and why, in the words of [`Poll.wait`]'s Failure.
  mut owned?: function(fd: integer, events: integer, timeout_ns: integer?): boolean, string
  --- Gives the run's other tasks a turn where the calling task has held
  --- the thread a while: called by what waits only where it has nothing
  --- to do (a read of a socket whose bytes are here already), so a peer
  --- that never lets it wait cannot keep the others from running. It
  --- returns at once anywhere [`parks`] is false, and fails for nothing: a
  --- cancel is the next wait's to report.
  mut give_way?: function()
  --- The number of the run in progress, which no other of the process
  --- has; 0 outside one.
  mut run?: function(): integer
  --- While a test holds the clock, what [`Clock.monotonic_ns`] reads; nil otherwise, as are the rest below.
  mut held_monotonic?: function(): integer
  --- While a test holds the clock, what [`Clock.now_ns`] reads.
  mut held_wall?: function(): integer
  --- While a test holds the clock, what waits in place of the thread; nil
  --- otherwise. It waits at most `ms` milliseconds (-1 for no limit) and
  --- not past `at`, calling `look` to poll for a span of real milliseconds, and returns
  --- once `look` says something happened or the held clock has come to the end.
  mut held_for?: function(look: function(ms: integer): boolean, ms: integer, at?: integer)
  --- While a test holds the clock, what a sleep of the thread calls.
  mut held_sleep?: function(ns: integer)
end

return Waits
