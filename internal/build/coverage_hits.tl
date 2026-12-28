--- Reads the lines hit so far in the open coverage window without ending it, for tests of the collector itself. A
--- program that collects lines starts and stops a window with [`cosmic.coverage`]. Only a test of the collector has a
--- window open that it did not start (opened around it by [`internal.build.test`]) and reads it in place.

-- Among the build's modules, only this wrapper receives the raw collector (via `raw_modules` in core/store.c), as
-- cosmic.coverage does, and only when this module loads from the binary's own tree.
local type NativeCoverage = require("internal.cosmic.debug")

local extra: any = select(2, ...) -- checked: any_use
local native: NativeCoverage
if type(extra) == "table" then
  native = extra as NativeCoverage -- checked: cast_refused
else
  native = require("internal.cosmic.debug")
end

local record coverage_hits
end

--- Returns a copy of every line hit so far in the open window, by module import path, in the form
--- [`cosmic.coverage`]'s `stop` returns. Leaves the window unchanged, and is empty if no window is open.
function coverage_hits.snapshot(): NativeCoverage.Hits
  return native.snapshot()
end

return coverage_hits
