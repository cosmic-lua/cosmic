--- Runs a nested `cosmic test` from a test of the tree on its own project or tree. It runs this program
--- ([`Test.cosmic`]) with `test` and the given arguments, capturing stdout and stderr together or writing them to one
--- file. Its workers run unsandboxed by default so the run behaves the same everywhere. A host may refuse a sandbox
--- nested inside the test's own sandbox (root nests a sandbox only two levels deep, where its runner cannot run its
--- workers as their own user).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

local record nested_test_fixture
  --- Options for [`nested_test_fixture.run`].
  record Options
    --- The directory it runs in.
    cwd: string
    --- The full environment for the nested run. Defaults to this test's environment ([`Test.environment`]) with
    --- workers unsandboxed (COSMIC_TEST_SANDBOX=0).
    env?: {string:string}
    --- Variables removed from the environment after it is constructed.
    unset?: {string}
    --- Environment variables set on the run's environment.
    set?: {string:string}
    --- Maximum run time in nanoseconds. Defaults to 120 s. Use [`Child.FOREVER`] for no limit except the test's own.
    timeout_ns?: integer
    --- File path to write stdout and stderr to instead of capturing them. The file is kept for the test to read
    --- afterward, and `text` holds its contents once the run ends.
    output?: string
    --- If true, captures stdout and stderr separately in `result`, and `text` holds stdout followed by stderr. Has no
    --- effect if `output` is set (the output file holds both).
    apart?: boolean
  end

  --- Result and output of a nested run.
  record Ran
    result: Child.Result
    --- Combined stdout and stderr in the order written (except when `apart` is true).
    text: string
  end
end

--- Returns the `cosmic test` command arguments with `words` appended, and the environment from `opts`.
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

--- Runs `cosmic test` with `words` appended according to `opts`, and returns its result and output. Raises an error
--- with the reason if the run cannot be started or supervised.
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

--- Calls [`nested_test_fixture.run`] with `words` in `root`, using `tmp` as its temporary directory.
function nested_test_fixture.run_in(root: string, tmp: string, words: {string}): nested_test_fixture.Ran
  return nested_test_fixture.run(words, { cwd = root, set = { TMPDIR = tmp } })
end

--- Starts `cosmic test` with `words` appended in `root`, using `env` as its full environment and writing stdout and
--- stderr to `output`. Use this for a test that stops the run before it exits on its own. Like
--- [`nested_test_fixture.run`], the child leads its own process group, and a signal to it reaches the entire group.
function nested_test_fixture.start(words: {string}, root: string, env: {string:string}, output: string): Child.Handle
  local argv, given = prepared(words, { cwd = root, env = env })
  local out = assert(Fs.open_write(output))
  local started = Test.cosmic(argv, { cwd = root, env = given, stdout = out.fd, stderr = out.fd,
    process_group = true, timeout_ns = Child.FOREVER })
  local handle, trouble = Child.start(started.argv, started.options)
  assert(out:close())
  return (assert(handle, trouble))
end

--- Waits until `begun` returns true for `handle`, leaving the run alive. Fails the test with the contents of `output`
--- if the run exits earlier or takes more than 60 s.
function nested_test_fixture.await(handle: Child.Handle, output: string, begun: function(): boolean)
  local deadline = Clock.monotonic_ns() + Clock.seconds(60)
  while not begun() do
    assert(Clock.monotonic_ns() < deadline, assert(Fs.read(output)))
    -- Leaves the runner running, unlike a timed `wait`.
    local done, _ = Child.wait_any({ handle }, Clock.ms(10))
    assert(done == nil, "the runner ended before its tests started\n" .. assert(Fs.read(output)))
  end
end

--- Sends `signal` to `handle`, asserts that it exited from `signal` as a cancelled run, and returns the contents of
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
