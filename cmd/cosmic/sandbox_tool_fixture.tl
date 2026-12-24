--- What the tests of `cosmic sandbox` share (cmd/cosmic/sandbox_tool_test.tl,
--- sandbox_refusal_tool_test.tl, sandbox_seal_tool_test.tl and
--- sandbox_closure_tool_test.tl): a run of the verb as this program from a
--- directory, and what a run left of the directories it seals into. Test
--- support. The tests of other verbs, which feed standard input and need
--- 30 s, have [`internal.build.tool_fixture`].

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

--- Runs `cosmic <words>` in `dir` with the descriptors `fds` handed on,
--- and returns how it ended. A root caller's program runs as a user of its
--- own, who must be able to search `dir`: a caller makes it searchable
--- first ([`internal.build.searchable`]). `words` is its command line after
--- the program. `fds`: descriptors of this process to hand on, by their
--- number there.
function sandbox_tool_fixture.cosmic(dir: string, words: {string}, fds?: {integer:integer}): sandbox_tool_fixture.Ran
  local started = Test.cosmic(words, {
    cwd = dir, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60), fds = fds,
  })
  local result = assert(Child.run(started.argv, started.options))
  return { code = result.code or -1, out = result.stdout or "", err = result.stderr or "" }
end

local type Starts = sandbox_tool_fixture.Starts

--- The directory a run seals in whose XDG_CACHE_HOME is `cache`, or this test's environment's where there is none
--- ([`Test.environment`]), and what is in it now. A root caller's is the host's one directory, whatever `cache` is,
--- which other tests' runs use meanwhile; any other is made here where it is missing.
function sandbox_tool_fixture.starts(cache?: string): Starts
  local path = "/run/cosmic-sandbox-starts"
  if sys.geteuid() ~= 0 then
    local env = Test.environment()
    if cache ~= nil then env["XDG_CACHE_HOME"] = cache end
    path = assert(Fs.cache_dir("starts", { environment = env }))
  end
  local before: mut {string:boolean} = {}
  -- A root caller's is missing before the host's first run.
  local names, _ = Fs.list(path)
  for _, name in ipairs(names or {}) do
    before[name] = true
  end
  return { path = path, before = before }
end

--- The names in `starts` that were not there before.
function sandbox_tool_fixture.made(starts: Starts): {string}
  local found: mut {string} = {}
  local names, _ = Fs.list(starts.path)
  for _, name in ipairs(names or {}) do
    if not (starts.before[name] == true) then found[#found + 1] = name end
  end
  return found
end

--- What runs that have ended left in `starts`. A root caller's directory also holds what the runs of other tests
--- have there now, which goes as they end: a name counts there once it has stayed for 60 s.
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

--- Runs `cosmic <words>` in `dir`, made searchable first, under this test's environment ([`Test.environment`]),
--- within 120 s: a run that seals a database, which a root caller's child runs as a user of its own must reach.
--- `words` is its command line after the program. `cache` is its XDG_CACHE_HOME, whose `cosmic/starts` it seals in
--- (but for a root caller), in place of the test's.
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

--- What the last run of [`sandbox_tool_fixture.sealing`] left of the directory it sealed in.
function sandbox_tool_fixture.left_over(): {string}
  return sandbox_tool_fixture.left((assert(last, "nothing ran")))
end

return sandbox_tool_fixture
