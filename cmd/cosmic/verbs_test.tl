--- Command lines that dispatch refuses or runs in this process
--- ([`cmd.cosmic.invoke`]), starting nothing and reading nothing of this
--- program beyond their module's closure: a mistyped verb, a worker's
--- mode, which is main's and not dispatch's, and `-e`'s chunk; and every
--- verb [`cmd.cosmic.cli`] names classified in the tables
--- cmd/cosmic/verbs_tool_test.tl holds each one to ([`cmd.cosmic.verb_cases`]).

local Cli = require("cmd.cosmic.cli")
local Fs = require("cosmic.fs")
local invoke = require("cmd.cosmic.invoke")
local verb_cases = require("cmd.cosmic.verb_cases")
local Test = require("cosmic.test")

-- The worker starts with every module it loads, one grant each, and a start takes 512 at most. The
-- directory of build/ stands for its files, which keeps the count under that as the tree grows.
Test.policy{ grants = { { path = "build", letters = "r" } } }

local passthrough = verb_cases.passthrough
local surplus = verb_cases.surplus
--- Only which verbs have cases is read here, so the bundle `refresh`
--- reads is named as the tree holds it, unresolved.
local cases = verb_cases.cases("vendor/cacert/certdata.txt")

--- Runs `cosmic <args>` in `dir`, in this process, as
--- cmd/cosmic/verbs_tool_test.tl's `cosmic` runs every command line that
--- needs no process of its own.
local function cosmic(dir: string, args: {string}): invoke.Result
  return invoke.run(args, { cwd = dir })
end

local function test_a_mistyped_verb_is_named(tmp: string)
  local result = cosmic(tmp, { "tset" })
  local err = result.stderr
  assert(result.code == 2, err)
  -- The whole of stderr: one line, prefixed once.
  assert(err == "cosmic: no such verb or file: tset; did you mean test?; see `cosmic help`\n", err)
  -- A word near no verb is refused without a guess. `eval` and `version` are words too, the names of
  -- `-e` and `--version`, so they are guessed as any verb is.
  local far = cosmic(tmp, { "frobnicate" })
  assert(far.stderr == "cosmic: no such verb or file: frobnicate; see `cosmic help`\n", far.stderr)
  local eval = cosmic(tmp, { "evla" })
  assert(eval.stderr == "cosmic: no such verb or file: evla; did you mean eval?; see `cosmic help`\n", eval.stderr)
  -- A verb spelled as an option is the guess for a mistyped option.
  local version = cosmic(tmp, { "--versoin" })
  assert(version.code == 2 and version.stderr:find(
    "cosmic: no such option: --versoin; did you mean --version?\n", 1, true) == 1, version.stderr)
end

--- A test's worker is cosmic's main's to start (cmd/cosmic/main.tl),
--- ahead of cmd.cosmic.dispatch, so a worker loads none of it: run
--- in-process ([`cmd.cosmic.invoke`]), which is dispatch alone, `test
--- --worker` is `test` refusing an option it does not know. So is the
--- probe of the sandbox, `test --sandbox-probe`.
local function test_dispatch_starts_no_worker(tmp: string)
  for _, mode in ipairs({ "--worker", "--worker-no-tool", "--worker-held", "--sandbox-probe" }) do
    local result = invoke.run({ "test", mode, tmp, "a_test", "test_a", tmp .. "/tmp",
      tmp .. "/children" }, { cwd = tmp })
    local err = result.stderr
    assert(result.code == 2, err)
    assert(err:find("no such option: " .. mode, 1, true), err)
  end
end

local function test_e_runs_a_teal_chunk(tmp: string)
  local said = cosmic(tmp, { "-e", "print(...)", "a", "b c" })
  assert(said.code == 0, said.stderr)
  assert(said.stdout == "a\tb c\n", said.stdout)
  assert(cosmic(tmp, { "-e", "return 3" }).code == 3)
  local named = cosmic(tmp, { "-e", "print(arg[0], arg[1], #arg)", "a", "b c" })
  assert(named.code == 0 and named.stdout == "-e\ta\t2\n", named.stderr .. named.stdout)
  local raised = cosmic(tmp, { "-e", 'error("boom")' })
  assert(raised.code == 1 and raised.stdout == "", raised.stdout)
  assert(raised.stderr:find("-e:1: boom", 1, true) ~= nil, raised.stderr)
  local broken = cosmic(tmp, { "-e", "x =" })
  assert(broken.code == 4, broken.stderr)
  local bare = cosmic(tmp, { "-e" })
  assert(bare.code == 2, bare.stderr)
  assert(bare.stderr:find("usage: cosmic -e", 1, true) ~= nil, bare.stderr)
  assert(cosmic(tmp, { "-e", "return nil" }).code == 0)
  assert(cosmic(tmp, { "-e", "return 3.0" }).code == 3)
  assert(cosmic(tmp, { "-e", "return 255" }).code == 255)
  for chunk, shown in pairs({ ["256"] = "256", ["-1"] = "-1", ["1.5"] = "1.5", ["true"] = "true", -- checked: cast_refused
      ["'text'"] = '"text"' } as {string:string}) do
    local refused = cosmic(tmp, { "-e", "return " .. chunk })
    assert(refused.code == 2, chunk .. ": " .. tostring(refused.code))
    assert(refused.stderr:find("-e returned " .. shown, 1, true) ~= nil, refused.stderr)
    assert(refused.stderr:find("not an exit status 0-255", 1, true) ~= nil, refused.stderr)
  end
  local listed = cosmic(tmp, { "-e", "return { 1 }" })
  assert(listed.code == 0 and listed.stdout == "[1]\n", listed.stdout)
  assert(not assert(Fs.status(tmp .. "/o")).exists, "-e wrote under o/")
end

--- `cosmic -` is `-e` with the chunk standard input holds; `cosmic run -` too.
local function test_a_dash_runs_standard_input(tmp: string)
  local said = invoke.run({ "-", "a", "b" }, { cwd = tmp, stdin = "print(...)" })
  assert(said.code == 0, said.stderr)
  assert(said.stdout == "a\tb\n", said.stdout)
  local run = invoke.run({ "run", "-" }, { cwd = tmp, stdin = "return 3" })
  assert(run.code == 3, run.stderr)
  local raised = invoke.run({ "-" }, { cwd = tmp, stdin = 'error("boom")' })
  assert(raised.code == 1 and raised.stderr:find("stdin:1: boom", 1, true) ~= nil, raised.stderr)
end

local function test_every_verb_is_classified()
  local listed: mut {string:boolean} = {}
  for _, verb in ipairs(Cli.order) do
    listed[verb] = true
    if passthrough[verb] == nil then
      assert(surplus[verb] ~= nil, verb .. ": say what one argument too many is")
      assert(cases[verb] ~= nil, verb .. ": give a passing and a failing command line")
    end
  end
  for verb in pairs(passthrough) do
    assert(listed[verb] == true, verb .. " is not a verb")
  end
  for verb in pairs(surplus) do
    assert(listed[verb] == true, verb .. " is not a verb")
  end
  for verb in pairs(cases) do
    assert(listed[verb] == true, verb .. " is not a verb")
  end
end
