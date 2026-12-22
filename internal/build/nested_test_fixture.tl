--- A nested `cosmic test` a test of the tree runs on a project or tree of its own: this very program
--- ([`Test.cosmic`]) with `test` and the words given, its stdout and stderr captured together or written to one file. Its workers run
--- unsandboxed by default: a sandbox nested in the test's own is one a host may refuse (root nests one only two deep,
--- where its runner cannot run its workers as a user of their own), so the run means the same everywhere.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

local record nested_test_fixture
  --- How [`nested_test_fixture.run`] runs it.
  record Options
    --- The directory it runs in.
    cwd: string
    --- Its whole environment; nil for this test's own ([`Test.environment`]) with its workers unsandboxed
    --- (COSMIC_TEST_SANDBOX=0).
    env?: {string:string}
    --- Variables taken from that environment, once it is made.
    unset?: {string}
    --- Variables then set on it.
    set?: {string:string}
    --- How long it may run, in nanoseconds ([`Child.FOREVER`] for no limit but the test's own); 120 s by default.
    timeout_ns?: integer
    --- A file its stdout and stderr are written to in place of a capture, kept for the test to read again after;
    --- `text` is what it holds once the run has ended.
    output?: string
  end

  --- How a nested run ended and what it said.
  record Ran
    result: Child.Result
    --- Its stdout and stderr together, in the order it wrote them.
    text: string
  end
end

--- Runs `cosmic test` with `words` after it as `opts` says, and returns how it ended and what it said. A run that
--- could not be started or supervised raises, saying why.
--- @param words the words after `test`
--- @param opts where and how it runs
--- @return its end and its output
function nested_test_fixture.run(words: {string}, opts: nested_test_fixture.Options): nested_test_fixture.Ran
  local env: mut {string:string} = {}
  if opts.env ~= nil then
    for name, value in pairs(opts.env) do
      env[name] = value
    end
  else
    env = Test.environment()
    env["COSMIC_TEST_SANDBOX"] = "0"
  end
  for _, name in ipairs(opts.unset or {}) do
    env[name] = nil
  end
  for name, value in pairs(opts.set or {}) do
    env[name] = value
  end
  local argv: mut {string} = { "test" }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local timeout_ns = opts.timeout_ns or Clock.seconds(120)
  local output = opts.output
  if output == nil then
    local started = Test.cosmic(argv, {
      cwd = opts.cwd, env = env, stdout = "capture", stderr = "stdout", process_group = true, timeout_ns = timeout_ns,
    })
    local result, trouble = Child.run(started.argv, started.options)
    if result == nil then error("nested cosmic test: " .. tostring(trouble), 2) end
    return { result = result, text = result.stdout or "" }
  end
  local fd = assert(Fs.open_write(output)):release()
  local started = Test.cosmic(argv, {
    cwd = opts.cwd, env = env, stdout = fd, stderr = fd, process_group = true, timeout_ns = timeout_ns,
  })
  local result, trouble = Child.run(started.argv, started.options)
  assert(Fs.close(fd))
  local text = assert(Fs.read(output))
  if result == nil then error("nested cosmic test: " .. tostring(trouble) .. "\n" .. text, 2) end
  return { result = result, text = text }
end

--- [`nested_test_fixture.run`] of `words` in `root`, with `tmp` as its temporary directory.
function nested_test_fixture.run_in(root: string, tmp: string, words: {string}): nested_test_fixture.Ran
  return nested_test_fixture.run(words, { cwd = root, set = { TMPDIR = tmp } })
end

return nested_test_fixture
