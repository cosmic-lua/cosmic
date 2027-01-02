--- Shared test support for verb tests that run `cosmic <words>` from a directory and inspect how it ended. The
--- sandbox tool tests pass descriptors and need 60 s. They use [`cmd/cosmic/sandbox_tool_fixture.tl`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

local record tool_fixture
  --- How a run of the program ended and what it printed.
  record Ran
    code: integer
    out: string
    err: string
  end
end

--- Runs `cosmic <words>` in `dir`, feeding it `input` if given, and returns how it ended. A child ended by a signal
--- has no exit code, so `code` is -1 (a value no test expects). `words` are the arguments after the program. It ends
--- after `limit_s` seconds, 30 by default.
function tool_fixture.cosmic(dir: string, words: {string}, input?: string, limit_s?: integer): tool_fixture.Ran
  local started = Test.cosmic(words, {
    cwd = dir, stdout = "capture", stderr = "capture", input = input,
    timeout_ns = Clock.seconds(limit_s or 30),
  })
  local result = assert(Child.run(started.argv, started.options))
  return { code = result.code or -1, out = result.stdout or "", err = result.stderr or "" }
end

--- Returns the set of modules loaded from the store by processes that wrote their profiles to `dir`
--- (`COSMIC_PROFILE`). Matches each `[require:<module>]` span in those profiles (core/profile.h) by pattern alone, so
--- a test checking what a process loads does not load a profile reader of its own. Returns an empty set if no
--- profiles were written.
function tool_fixture.loaded(dir: string): {string: boolean}
  local out: mut {string: boolean} = {}
  local names, _ = Fs.list(dir)
  for _, name in ipairs(names or {}) do
    local text, _ = Fs.read(dir .. "/" .. name)
    for module in (text or ""):gmatch("%[require:([^%]]+)%] %d") do
      out[module] = true
    end
  end
  return out
end

--- Runs the program at `path` with no arguments and returns the result.
function tool_fixture.run_program(path: string): Child.Result
  return (assert(Child.run({ path }, {
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })))
end

--- Returns true if the stderr of `r` contains `text`.
function tool_fixture.says(r: Child.Result, text: string): boolean
  return (r.stderr or ""):find(text, 1, true) ~= nil
end

return tool_fixture
