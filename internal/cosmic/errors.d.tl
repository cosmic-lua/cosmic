--- Reporting a failure, as the core provides it.
--- @kind binding

local record errors
  --- The call stack as text, with `message` at the top when one is
  --- given. `level` says how many frames to skip; 1 is the caller.
  trace: function(message?: string, level?: integer): string
  --- The place of the Lua frame at or above `level` (1 is the caller),
  --- "source:line", skipping a frame that runs C; nil where the stack has
  --- none. It costs a frame, not a traceback.
  where: function(level?: integer): string?
  --- Where the error a message handler was called with was raised, asked by
  --- the handler itself: "chunk:line" of the first Lua frame outside the
  --- standard library, or else of the first Lua frame; nil where there is none.
  --- One a coroutine raised is placed where it was resumed.
  raised: function(): string?
  --- The call stack of coroutine `co` as text, from its top -- from the
  --- caller, for the running one -- with `message` at the top when one
  --- is given: for one that raised, where it raised, kept until the
  --- coroutine is closed. `level` says how many frames of the running
  --- coroutine to skip, as for `trace`; another coroutine is read from
  --- its top whatever it is.
  trace_of: function(co: thread, message?: string, level?: integer): string -- declared: thread_type
end

return errors
