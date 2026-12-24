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
  --- (core/syscalls.c's `cosmic_fd_closed`: `close`, `dup2`, a socket's close).
  --- The run then keeps the descriptor in its epoll set from one wait to
  --- the next. A descriptor a library closes by itself, as c-ares
  --- does, is waited on by [`Poll.wait`] alone: the next file under
  --- its number would be taken for it, and never watched. True, or false
  --- and why, in the words of [`Poll.wait`]'s Failure.
  mut owned?: function(fd: integer, events: integer, timeout_ns: integer?): boolean, string
  --- Gives the run's other tasks a turn where the calling task has held
  --- the thread a while: called by what waits only where it has nothing
  --- to do (a read of a socket whose bytes are here already, a write there is
  --- room for, an accept or a receive of what is queued), so a peer that
  --- never lets it wait cannot keep the others from running. It returns
  --- at once anywhere [`parks`] is false, and fails for nothing: a cancel
  --- is for a wait to report, or for what asks [`cancelled`].
  mut give_way?: function()
  --- Whether the calling task is cancelled, and nothing more: it gives no
  --- turn, and counts a [`Poll.shielded`] call's cancel too, so a true
  --- answer is for [`cancelled`] to settle.
  mut is_cancelled?: function(): boolean
  --- Whether the calling task is cancelled, outside a [`Poll.shielded`] call:
  --- asked by what may never wait, and so never fail as a wait does. One
  --- that is gives the others a turn first, as its next wait would, so a
  --- loop that takes no notice still lets them run. False anywhere
  --- [`parks`] is.
  mut cancelled?: function(): boolean
  --- The number of the run in progress, which no other of the process
  --- has; 0 outside one.
  mut run?: function(): integer
  --- Called with a run's number once it has ended, when set: closes what
  --- [`cosmic.http.fetch`] kept for later requests of that run
  --- alone. A connection of its own to the network serves later runs too.
  mut run_ended?: function(run: integer)
  --- When the nearest time wait of the run in progress ends, by
  --- [`Clock.monotonic_ns`]; nil outside a run, and where none waits.
  mut next_at?: function(): integer?
end

return Waits
