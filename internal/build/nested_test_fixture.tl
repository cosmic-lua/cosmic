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
    --- Captures its stdout and its stderr each by itself, in `result`; `text` is the one after the other. Nothing
    --- where `output` is given, whose file holds both.
    apart?: boolean
  end

  --- How a nested run ended and what it said.
  record Ran
    result: Child.Result
    --- Its stdout and stderr together, in the order it wrote them (but with `apart`).
    text: string
  end
end

--- The words of `cosmic test` with `words` after it, and the environment `opts` gives it.
local function prepared(words: {string}, opts: nested_test_fixture.Options): {string}, {string:string}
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
  return argv, env
end

--- Runs `cosmic test` with `words` after it as `opts` says, and returns how it ended and what it said. A run that
--- could not be started or supervised raises, saying why.
function nested_test_fixture.run(words: {string}, opts: nested_test_fixture.Options): nested_test_fixture.Ran
  local argv, env = prepared(words, opts)
  local timeout_ns = opts.timeout_ns or Clock.seconds(120)
  local output = opts.output
  if output == nil then
    local started = Test.cosmic(argv, {
      cwd = opts.cwd, env = env, stdout = "capture",
      stderr = if opts.apart == true then "capture" else "stdout" end, process_group = true, timeout_ns = timeout_ns,
    })
    local result, trouble = Child.run(started.argv, started.options)
    if result == nil then error("nested cosmic test: " .. tostring(trouble), 2) end
    return { result = result, text = (result.stdout or "") .. (result.stderr or "") }
  end
  local out = assert(Fs.open_write(output))
  local started = Test.cosmic(argv, {
    cwd = opts.cwd, env = env, stdout = out.fd, stderr = out.fd, process_group = true, timeout_ns = timeout_ns,
  })
  local result, trouble = Child.run(started.argv, started.options)
  assert(out:close())
  local text = assert(Fs.read(output))
  if result == nil then error("nested cosmic test: " .. tostring(trouble) .. "\n" .. text, 2) end
  return { result = result, text = text }
end

--- [`nested_test_fixture.run`] of `words` in `root`, with `tmp` as its temporary directory.
function nested_test_fixture.run_in(root: string, tmp: string, words: {string}): nested_test_fixture.Ran
  return nested_test_fixture.run(words, { cwd = root, set = { TMPDIR = tmp } })
end

--- Starts `cosmic test` with `words` after it in `root`, its whole environment `env` and its stdout and stderr written
--- to the file `output`, for a test that ends it before it ends itself. It leads a process group of its own, as
--- [`nested_test_fixture.run`]'s does, which a signal to it reaches whole.
function nested_test_fixture.start(words: {string}, root: string, env: {string:string}, output: string): Child.Handle
  local argv, given = prepared(words, { cwd = root, env = env })
  local out = assert(Fs.open_write(output))
  local started = Test.cosmic(argv, { cwd = root, env = given, stdout = out.fd, stderr = out.fd,
    process_group = true, timeout_ns = Child.FOREVER })
  local handle, trouble = Child.start(started.argv, started.options)
  assert(out:close())
  return (assert(handle, trouble))
end

--- Waits until `begun` holds of the run `handle`, which it leaves running. A run that ends before, or takes over 60 s,
--- fails the test with what it wrote to `output`.
function nested_test_fixture.await(handle: Child.Handle, output: string, begun: function(): boolean)
  local deadline = Clock.monotonic_ns() + Clock.seconds(60)
  while not begun() do
    assert(Clock.monotonic_ns() < deadline, assert(Fs.read(output)))
    -- Leaves the runner running, as a timed `wait` would not.
    local done, _ = Child.wait_any({ handle }, Clock.ms(10))
    assert(done == nil, "the runner ended before its tests started\n" .. assert(Fs.read(output)))
  end
end

--- Sends `signal` to the run `handle`, checks that it ended by it as a cancelled run does, and returns what it wrote to
--- `output`.
function nested_test_fixture.cancel(handle: Child.Handle, output: string, signal: integer): string
  assert(handle:stop(signal))
  local result = assert(handle:wait(Clock.seconds(30)))
  local text = assert(Fs.read(output))
  assert(not result.timed_out and result.signal == signal, text)
  assert(text:find("test: cancelled; all running tests were stopped", 1, true), text)
  return text
end

return nested_test_fixture
