--- Line coverage for test tooling: which source lines ran between
--- `start` and `stop`. A core built with native coverage also reports
--- the lines of its own C, by repository path (see
--- [`Coverage.native_lines`]).
---
--- Only one collection window may be open. `start` refuses, changing
--- nothing, while another is active, and `stop` accepts only the
--- session that `start` returned. All callers share this state.

-- The collector is exposed as [`internal.cosmic.debug`] only while this
-- trusted wrapper loads from the binary's own tree. The wrapper keeps
-- the raw table private and exposes collection windows guarded by an
-- opaque session token. Lua's `debug` library is never opened.

local Failure = require("cosmic.failure")
local type NativeCoverage = require("internal.cosmic.debug")

local extra: any = select(2, ...) -- checked: any_use
local native: NativeCoverage
if type(extra) == "table" then
  native = extra as NativeCoverage -- checked: cast_refused
else
  native = require("internal.cosmic.debug")
end

local record Coverage
  --- The lines hit, as a map from a module's import path to the set of
  --- its line numbers (`hits[path][line] == true`). The path is the
  --- chunk's full source identifier with its leading `@` removed.
  type Hits = NativeCoverage.Hits

  --- [`Hits`] that a holder adds lines to in place, as a test run does
  --- when it folds each test's hits into the run's: a module's set of
  --- lines is written, not copied.
  type Tally = mut {string: mut {integer: boolean}}

  --- One of the core's own C functions: `path` is its repository path, `line` is its starting line, and `name` is its
  --- name. A hit on `line` means the function was entered.
  type Function = NativeCoverage.Function

  --- An opaque handle to one open collection window, compared only by identity. Only the value `start` returns can
  --- close that window in `stop`. It carries no fields, so a caller cannot read it or forge a lookalike.
  record Session
  end
end

--- The open window's session, nil while none is open.
--- What a function returns for a failure of this module: nil and a Failure of `why`
--- under the module's name.
local refuse <const> = Failure.refuser("coverage")

local record Window
  mut session?: Coverage.Session
end

--- The window `start` opened and `stop` has not closed.
local active: Window = {}

--- Starts collecting line hits, discards any earlier hits, and returns the session that `stop` needs to close this
--- window. Fails without changing shared state if a window from an earlier `start` is still open, so an unrelated
--- caller cannot silently reset an active collection.
function Coverage.start(): (Coverage.Session) | (nil, Failure)
  if active.session ~= nil then
    return refuse("collection is already active")
  end
  local session: Coverage.Session = {}
  active.session = session
  native.start()
  return session
end

--- Stops collecting and returns every line hit since the matching `start`, keyed by module import path. Accepts only
--- the exact `session` that `start` returned. For any other value, or when no collection is open, it fails without
--- touching the active window. The hook stays installed, the window stays open, and gathered hits stay intact. This
--- prevents another caller from ending or corrupting the window. The caller owns the returned [`Tally`] and may add
--- lines to it in place.
function Coverage.stop(session: Coverage.Session): (Coverage.Tally) | (nil, Failure)
  local active_session = active.session
  if active_session == nil or session ~= active_session then
    return refuse("no matching open collection for this session")
  end
  active.session = nil
  return native.stop()
end

--- Returns every line of the core's own C that a hit can land on, keyed by repository path in the same form as hits.
--- Every core that cosmic ships and tests with has native coverage. In a core built without native coverage (such as
--- a test fixture), this returns an empty table and hits never name a C file.
function Coverage.native_lines(): Coverage.Hits
  return native.lines()
end

--- Returns the core's own C functions, each with its name and starting line. A hit on that line means the function
--- was entered. Returns an empty table in a core built without native coverage.
function Coverage.native_functions(): {Coverage.Function}
  return native.functions()
end

--- Makes every child process started from now on, and its descendants, write the core's C lines it ran into
--- `directory` on exit. This holds regardless of the child's environment. Each process writes one file, with each
--- line holding a repository path, a tab, and a line number. The core carries `directory` to each process itself, so
--- the program never sees how.
function Coverage.children(directory: string)
  native.children(directory)
end

return Coverage
