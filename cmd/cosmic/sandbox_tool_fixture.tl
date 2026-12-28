--- Shared test support for `cosmic sandbox` (cmd/cosmic/sandbox_tool_test.tl, sandbox_refusal_tool_test.tl,
--- sandbox_seal_tool_test.tl and sandbox_closure_tool_test.tl). Runs the verb from a directory and checks what a run
--- left in the directories it seals into. Tests of other verbs, which feed standard input and need 30 s, use
--- [`internal.build.tool_fixture`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local searchable = require("internal.build.searchable")

local record sandbox_tool_fixture
  --- How a run of the program ended and what it printed.
  record Ran
    code: integer
    out: string
    err: string
  end

  --- A directory that runs seal their programs in ([`sandbox_tool_fixture.starts`]).
  record Starts
    path: string
    --- The names that were in it before the runs.
    before: {string:boolean}
  end
end

--- Runs `cosmic <words>` in `dir` with the descriptors `fds` handed on, and returns how it ended. A root caller's
--- program runs as its own user and needs search access to `dir`, so the caller makes `dir` searchable first
--- ([`internal.build.searchable`]). `words` is the command line after the program. `fds` holds descriptors of this
--- process to hand on, by their number there.
function sandbox_tool_fixture.cosmic(dir: string, words: {string}, fds?: {integer:integer}): sandbox_tool_fixture.Ran
  local started = Test.cosmic(words, {
    cwd = dir, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60), fds = fds,
  })
  local result = assert(Child.run(started.argv, started.options))
  return { code = result.code or -1, out = result.stdout or "", err = result.stderr or "" }
end

local type Starts = sandbox_tool_fixture.Starts

--- Returns the directory a run seals into and its current entries. It uses `cache` as XDG_CACHE_HOME, or this test's
--- environment ([`Test.environment`]) when `cache` is nil. For a root caller, it uses the host's single directory
--- regardless of `cache`, which other tests' runs share concurrently. Any other directory is created here if missing.
function sandbox_tool_fixture.starts(cache?: string): Starts
  local path = "/run/cosmic-sandbox-starts"
  if sys.geteuid() ~= 0 then
    local env = Test.environment()
    if cache ~= nil then env["XDG_CACHE_HOME"] = cache end
    path = assert(Fs.cache_dir("starts", { environment = env }))
  end
  local before: mut {string:boolean} = {}
  -- A root caller's directory is missing before the host's first run.
  local names, _ = Fs.list(path)
  for _, name in ipairs(names or {}) do
    before[name] = true
  end
  return { path = path, before = before }
end

--- Returns the names in `starts` that were not there before.
function sandbox_tool_fixture.made(starts: Starts): {string}
  local found: mut {string} = {}
  local names, _ = Fs.list(starts.path)
  for _, name in ipairs(names or {}) do
    if not (starts.before[name] == true) then found[#found + 1] = name end
  end
  return found
end

--- Returns the names left in `starts` by ended runs. A root caller's directory also holds entries from other tests'
--- runs, which disappear as they end. There, a name counts only if it stays for 60 s.
function sandbox_tool_fixture.left(starts: Starts): {string}
  local found = sandbox_tool_fixture.made(starts)
  if sys.geteuid() ~= 0 then return found end
  local deadline = Clock.monotonic_ns() + Clock.seconds(60)
  while true do
    local still: mut {string} = {}
    for _, name in ipairs(found) do
      local st, _ = sys.lstat(starts.path .. "/" .. name)
      if st ~= nil then still[#still + 1] = name end
    end
    found = still
    if #found == 0 or Clock.monotonic_ns() > deadline then return found end
    local _, _ = Clock.sleep(Clock.ms(20))
  end
end

--- What the last run of [`sandbox_tool_fixture.sealing`] seals in.
local last: Starts? = nil

--- Runs `cosmic <words>` in `dir` under this test's environment ([`Test.environment`]) with a 120 s timeout, for a
--- run that seals a database. Makes `dir` searchable first so a root caller's child, which runs as its own user, can
--- reach it. `words` is the command line after the program. `cache` sets `XDG_CACHE_HOME` in place of the test's;
--- unless the caller is root, the run seals in its `cosmic/starts`.
function sandbox_tool_fixture.sealing(dir: string, words: {string}, cache?: string): sandbox_tool_fixture.Ran
  searchable.open(dir)
  local env: mut {string:string} = {}
  for name, value in pairs(Test.environment()) do
    env[name] = value
  end
  if cache ~= nil then env["XDG_CACHE_HOME"] = cache end
  last = sandbox_tool_fixture.starts(cache)
  local started = Test.cosmic(words, {
    cwd = dir, env = env, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(120),
  })
  local result = assert(Child.run(started.argv, started.options))
  return { code = result.code or -1, out = result.stdout or "", err = result.stderr or "" }
end

--- Returns what the last run of [`sandbox_tool_fixture.sealing`] left in the directory it sealed in.
function sandbox_tool_fixture.left_over(): {string}
  return sandbox_tool_fixture.left((assert(last, "nothing ran")))
end

return sandbox_tool_fixture
