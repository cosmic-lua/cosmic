--- Host.uses, Host.unused, Host.rename and Host.test, which run this program's own verbs (`cosmic uses`, `cosmic fix`, `cosmic test`) for a snippet, with
--- commands or without ([`cosmic.agent.worker`]'s [`Worker.program`]). They build a tree, so they start the tool itself,
--- which these tests read and run (o/bin), and the tests that run start workers of their own (`nest`).
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Test = require("cosmic.test")
local Tools = require("cosmic.agent.tools")
local Worker = require("cosmic.agent.worker")
local AgentWorkerFixture = require("internal.build.agent_worker_fixture")

Test.policy{ profiles = { "cosmic", "proc" }, grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "PATH", "TMPDIR" }, timeout = 60 }

local set_of_worker = AgentWorkerFixture.set

local function tools_run(name: string, input: {string: Json.Value}, context: Tools.Context): Tools.Result
  return Tools.run(name, input, context)
end

local function test_a_snippet_finds_a_symbols_uses_and_runs_the_tests_without_commands()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  assert(Fs.write(dir .. "/money.tl", "local record Money\n  cents: integer\nend\n\n" ..
      "--- `12.34`.\nfunction Money.format(m: Money): string\n  return string.format(\"%d.%02d\", m.cents // 100, " ..
      "m.cents % 100)\nend\n\nreturn Money\n"))
  assert(Fs.write(dir .. "/money_test.tl", "local M = require(\"money\")\n\nlocal function test_format()\n" ..
      "  -- format the cents\n  assert(M.format({ cents = 1234 }) == \"12.34\")\nend\n"))
  local context: Tools.Context = { cwd = dir, worker = w }
  local ran = tools_run("run", { code = [[
for _, h in ipairs(Host.uses("Money.format")) do print(h.path .. ":" .. tostring(h.line) .. ": " .. h.text) end
print(#Host.uses("nothing_has_this"))
local r = Host.test()
print(r.ok, r.output:find("1 test passed", 1, true) ~= nil)
print("unused: " .. table.concat(Host.unused(), " "))
local renamed = Host.rename("Money.format", "render")
print("renamed:", renamed.ok, #Host.uses("Money.render"))
local _, run_why = Host.call("cosmic", { verb = "run", args = Json.array() })
local _, flag_why = Host.call("cosmic", { verb = "test", args = Json.array({ "--profile", "x" }) })
local _, out_why = Host.call("cosmic", { verb = "uses", args = Json.array({ "../x" }) })
local _, fix_why = Host.call("cosmic", { verb = "fix", args = Json.array({ "." }) })
local _, late_why = Host.call("cosmic", { verb = "uses", args = Json.array({ "x", "--json" }) })
local _, test_json_why = Host.call("cosmic", { verb = "test", args = Json.array({ "--json" }) })
local _, rename_json_why = Host.call("cosmic", { verb = "fix", args = Json.array({ "--rename", "--json" }) })
local _, build_why = Host.call("cosmic", { verb = "build", args = Json.array({ "x" }) })
print(run_why, flag_why, out_why, fix_why, late_why, test_json_why, rename_json_why, build_why)
local _, flag_symbol_why = pcall(Host.uses, "--unused")
print(flag_symbol_why)
local _, empty_why = pcall(Host.uses, "")
print(empty_why)
]] }, context)
  -- The alias M is a use, and the comment's word is none.
  assert(not ran.is_error and ran.text:find("^money_test.tl:5:   assert%(M.format") ~= nil, ran.text)
  assert(ran.text:find("format the cents", 1, true) == nil, ran.text)
  assert(ran.text:find("\n0\ntrue\ttrue\n", 1, true) ~= nil, ran.text)
  -- A use in a test leaves an export unused.
  assert(ran.text:find("\nunused: Money.format\n", 1, true) ~= nil, ran.text)
  -- A rename reaches the use through the alias M, and the tree builds after.
  assert(ran.text:find("\nrenamed:\ttrue\t1\n", 1, true) ~= nil, ran.text)
  local test_text = assert(Fs.read(dir .. "/money_test.tl"))
  assert(test_text:find("M.render({ cents = 1234 })", 1, true) ~= nil, test_text)
  -- Only cosmic's own verbs run, and their words are no flags nor paths out of the tree.
  assert(ran.text:find("no verb a snippet may run", 1, true) ~= nil, ran.text)
  assert(ran.text:find("--profile is not a name or path in the tree", 1, true) ~= nil, ran.text)
  assert(ran.text:find("../x is not a name or path in the tree", 1, true) ~= nil, ran.text)
  -- uses takes its flags before its words alone.
  assert(ran.text:find("cosmic uses: --json is not a name or path in the tree", 1, true) ~= nil, ran.text)
  assert(ran.text:find("cosmic test: --json is not a name or path in the tree", 1, true) ~= nil, ran.text)
  assert(ran.text:find("cosmic fix: --json is not a name or path in the tree", 1, true) ~= nil, ran.text)
  -- build takes no words at all: it builds the tree.
  assert(ran.text:find("cosmic build takes no arguments here", 1, true) ~= nil, ran.text)
  assert(ran.text:find("--unused is not a symbol or file", 1, true) ~= nil, ran.text)
  -- A failure of `uses` other than finding nothing raises, with what it said.
  assert(ran.text:find("host: uses: [^\n]*uses: which symbol%?") ~= nil, ran.text)
  -- fix runs only as a rename.
  assert(ran.text:find("cosmic fix runs here only as fix --rename", 1, true) ~= nil, ran.text)
  Worker.close(w)
end

--- Host.docs of a module is its short page, so that every module a snippet may require fits one tool result. So does the
--- guide `lua`.
local function test_every_modules_docs_fit_one_result(dir: string)
  local w = set_of_worker()
  local ran = tools_run("run", { code = [[
local over: mut {string} = {}
local count = 0
for name in Host.modules():gmatch("(cosmic[%w_.]*): ") do
  count = count + 1
  if #Host.docs(name) > 4096 then over[#over + 1] = name end
end
-- The guide the prompt names is its page alone.
local lua = Host.docs("lua")
if #lua > 4096 or not lua:find("^cosmic reads Lua") then over[#over + 1] = "lua" end
print(count > 20, "over: " .. table.concat(over, " "))
print(Host.docs("cosmic.shape"))
]] }, { cwd = dir, worker = w })
  Worker.close(w)
  assert(not ran.is_error and ran.text:find("^true\tover: \n") ~= nil, ran.text)
  assert(ran.text:find("Shape.into<T is Some>(value: any", 1, true) ~= nil and
      ran.text:find("shows one whole)", 1, true) ~= nil, ran.text)
end
