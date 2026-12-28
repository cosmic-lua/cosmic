--- Shared test support for cmd/cosmic/verbs_tool_test.tl and cmd/cosmic/verbs_store_test.tl. Provides a tree to run
--- verbs in, a runner (in-process where possible, otherwise as a child process), and assertions on exit codes and
--- output. The tables of each verb's cases live in [`cmd.cosmic.verb_cases`], which the tests read themselves.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local invoke = require("cmd.cosmic.invoke")
local Test = require("cosmic.test")
local verb_list = require("cmd.cosmic.verb_list")
local String = require("cosmic.string")
local Clock = require("cosmic.clock")

local record verbs_fixture
end

--- Creates a tree under `tmp` with a passing test, a failing test and a file `fix` would change. Also creates a
--- module that does not type-check and an empty directory beside it. Returns the tree path.
function verbs_fixture.write_tree(tmp: string): string
  local tree = tmp .. "/tree"
  assert(Fs.mkdirs(tree .. "/good"))
  assert(Fs.mkdirs(tree .. "/bad"))
  assert(Fs.write(tree .. "/good/ok_test.tl", "local function test_ok()\n  assert(true)\nend\n"))
  assert(Fs.write(tree .. "/bad/no_test.tl",
    "local function test_no()\n  error(\"meant to fail\")\nend\n"))
  assert(Fs.write(tree .. "/messy.tl", "--- One, which links to [`Nothing.here`].\nlocal x: integer = 1\nreturn x\n"))
  assert(Fs.mkdirs(tmp .. "/broken"))
  assert(Fs.write(tmp .. "/broken/wrong.tl", "local x: integer = \"text\"\nreturn x\n"))
  assert(Fs.mkdirs(tmp .. "/empty"))
  return tree
end

--- Returns why `args` must run in its own process, or nil if it can run in-process via [`cmd.cosmic.invoke`].
local function needs_a_process(args: {string}): string?
  local asks_help = false
  for _, word in ipairs(args) do
    if word == "--" then break end
    if word == "--help" or word == "-h" then asks_help = true end
  end
  if args[1] == "test" and not asks_help then
    return "it starts a process for each test, and coverage this one is keeping"
  elseif args[1] == "--standalone" or (args[1] ~= nil and args[1]:match("%.tl$") ~= nil) then
    return "a file run loads its tree's modules into the process"
  end
  return nil
end

--- Runs `cosmic <args>` in `dir`, in-process via [`cmd.cosmic.invoke`] where possible and otherwise as a child
--- process.
function verbs_fixture.run(dir: string, args: {string}): invoke.Result
  if needs_a_process(args) == nil then
    return invoke.run(args, { cwd = dir })
  end
  -- Keep the child's temporary files (such as the kept directory of a failing `cosmic test bad`) inside this test's
  -- directory. Run `cosmic test` workers unsandboxed: this tests the command line, and a host may refuse a sandbox
  -- nested inside this test's sandbox.
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  local started = Test.cosmic(args, {
    cwd = dir, env = env, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(60),
  })
  local result, trouble = Child.run(started.argv, started.options)
  local ran = assert(result, trouble)
  -- `code` is nil only where a signal ended the command, which no test of a verb expects.
  local code = assert(ran.code, "the command was ended by signal " .. tostring(ran.signal))
  return { code = code, stdout = ran.stdout or "", stderr = ran.stderr or "" }
end

--- The last line of `text`, or "" when it has none.
local function last_line(text: string): string
  local last = ""
  for line in text:gmatch("[^\n]+") do
    last = line
  end
  return last
end

--- Asserts that `cosmic <args>` in `dir` exits with `code` and produces the expected output:
---
--- - Refused command line (2): error on stderr, nothing on stdout, and no summary.
--- - Passing run: ends with its summary (`verb: ...`) last on stderr, or last on stdout for `test`.
--- - Failing run: explains why on stderr, with a summary only when its spec sets `summarizes_failure` (or in its
---   summary for `test`).
---
--- No line may be a verdict line (`verb: PASS` or `verb: FAIL`).
function verbs_fixture.expect(dir: string, verb: string, args: {string}, code: integer): invoke.Result
  local result = verbs_fixture.run(dir, args)
  local out, err = result.stdout, result.stderr
  local shown = table.concat(args, " ") .. " exited " .. tostring(result.code) ..
    "\nstdout:\n" .. out .. "\nstderr:\n" .. err
  assert(result.code == code, shown)
  for line in (out .. "\n" .. err):gmatch("[^\n]+") do
    assert(line ~= verb .. ": PASS" and line ~= verb .. ": FAIL" and
        not String.starts_with(line, verb .. ": PASS (") and
        not String.starts_with(line, verb .. ": FAIL ("), "a verdict line in " .. shown)
  end
  if code == 2 then
    assert(out == "" and err ~= "", "expected a complaint and no output from " .. shown)
    for line in err:gmatch("[^\n]+") do
      assert(not String.starts_with(line, verb .. ": "), "a summary of a refusal in " .. shown)
    end
  elseif verb == "test" then
    local summary = last_line(out)
    local pattern = if code == 0 then "^test: %d+ tests? passed in " else "^test: %d+ of %d+ tests? failed, " end
    assert(summary:find(pattern) ~= nil, "expected the summary last on stdout: " .. shown)
  elseif code == 0 and verb == "help" then
    -- `help` is bare: its output is the text asked for, with no summary.
    assert(err == "", "expected no summary from " .. shown)
  elseif code == 0 then
    assert(String.starts_with(last_line(err), verb .. ": "),
      "expected the summary last on stderr: " .. shown)
  else
    assert(err ~= "", "expected stderr to say why from " .. shown)
    local spec = verb_list.find(verb)
    if spec == nil or spec.summarizes_failure ~= true then
      for line in err:gmatch("[^\n]+") do
        assert(not String.starts_with(line, verb .. ": "), "a summary of a failure in " .. shown)
      end
    end
  end
  return result
end

--- Whether `verb`'s cases can share this process's loaded modules and
--- coverage. Cases that need isolation start this program instead.
function verbs_fixture.in_process(verb: string): boolean
  return needs_a_process({ verb }) == nil
end

--- Whether `verb`'s cases start this program.
function verbs_fixture.started(verb: string): boolean
  return not verbs_fixture.in_process(verb)
end

return verbs_fixture
