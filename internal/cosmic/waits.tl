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
  --- Gives the run's other tasks a turn where the calling task has held
  --- the thread a while: called by what waits only where it has nothing
  --- to do (a read of a socket whose bytes are here already), so a peer
  --- that never lets it wait cannot keep the others from running. It
  --- returns at once anywhere [`parks`] is false, and fails for nothing: a
  --- cancel is the next wait's to report.
  mut give_way?: function()
  --- Puts `monotonic` and `wall` in place of the readings of
  --- [`Clock.monotonic_ns`] and [`Clock.now_ns`], or the host's back where
  --- they are nil. cosmic.clock sets it, and only cosmic.clock.testing calls it:
  --- the functions themselves are replaced, so a reading costs no more for it.
  mut read_by?: function(monotonic?: function(): integer, wall?: function(): integer)
  --- While a test holds the clock, what waits in place of the thread; nil
  --- otherwise. It waits at most `ms` milliseconds (-1 for no limit) and
  --- not past `at`, calling `look` to poll for a span of real milliseconds, and returns
  --- once `look` says something happened or the held clock has come to the end.
  mut held_for?: function(look: function(ms: integer): boolean, ms: integer, at?: integer)
  --- While a test holds the clock, what a sleep of the thread calls.
  mut held_sleep?: function(ns: integer)
end

return Waits
