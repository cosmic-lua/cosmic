--- Internal: how the library tells of what it did, and how long that took, without requiring what keeps it. cosmic.measure sets
--- `tell` while the program measures itself; until then it is nil, and a call costs one look at it.

local type raw_sqlite = require("internal.cosmic.sqlite")

local record Measured
  --- Told of one thing that was done: its kind ("request", "serve", "sql", "child"), what it was, when it began by
  --- [`Clock.monotonic_ns`], and whether it failed.
  mut tell?: function(kind: string, name: string, began: integer, failed: boolean)
  --- Writes what was told and is not yet kept, before a [`Proc.exit`], which runs no finalizer.
  mut flush?: function()
  --- The databases whose statements are not told of, by their connection: those that a part of the library keeps for work of its own, as
  --- [`cosmic.volume`] does for each call on a file. Such statements are not the program's, and most programs would write measures for them alone.
  silent: mut {raw_sqlite.Handle: boolean}
end

Measured.silent = setmetatable({}, { __mode = "k" })

return Measured
