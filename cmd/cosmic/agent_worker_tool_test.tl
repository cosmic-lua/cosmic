--- `cosmic agent worker` as the run tool drives it ([`cosmic.agent.worker`]): one process that checks and runs one
--- snippet after another, and responds to each on its own.
local AgentMcp = require("cosmic.agent.mcp")
local type Attachment = require("cosmic.agent.attachment")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Host = require("cosmic.agent.host")
local Image = require("cosmic.image")
local Json = require("cosmic.json")
local Store = require("cosmic.store")
local Sessions = require("cosmic.agent.sessions")
local Test = require("cosmic.test")
local Tools = require("cosmic.agent.tools")
local Worker = require("cosmic.agent.worker")
local sys = require("cosmic.sys")
local _ = require("internal.build.standalone")
local AgentWorkerFixture = require("internal.build.agent_worker_fixture")
--- What `cosmic agent worker` loads, which the store of this module's run must hold: the tests start that verb of
--- this program. cmd.cosmic.verb_list names every verb's module, so an edit to any of them reruns these tests.
local type _ = require("cmd.cosmic.agent")
local type _ = require("cmd.cosmic.verb_list")
--- What the MCP server script requires, as its standalone run loads it.
local type _ = require("cosmic.mcp.server")
--- What a snippet that fetches requires.
local type _ = require("cosmic.http")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "/bin/sh", letters = "r" }, { path = "/bin/sleep", letters = "r" }, { path = "/usr/bin/sleep", letters = "r" }, { path = "/usr/bin/setsid", letters = "r" } },
  -- CI's suites give a test 10 s. On a loaded macOS runner a worker test started with the suite ran past that
  -- (portable suite, run 45557741219). A test that hangs still ends at this bound.
  timeout = 30 }

--- Each step of a worker on standard error, with the ms since the module loaded: a failed test's report shows the end
--- of what it printed, so a test that timed out says where it stopped. On macOS a worker test now and then runs
--- past its bound (internal/ci/flaky-tests.md, 2026-11-25), and only these lines can say in which step.
local STEP_START = Clock.monotonic_ns()
local function step(what: string)
  local _, _ = Fs.stderr:write("step " .. tostring((Clock.monotonic_ns() - STEP_START) // 1000000) .. " ms: " ..
      what .. "\n")
end

local function worker_run(set: Worker.Set, code: string, opts: Worker.Options): (Worker.Answer) | (nil, Failure)
  step("run " .. tostring(set.next) .. " (workers started " .. tostring(set.started) .. "): " ..
      (code:match("^[^\n]*") or ""))
  local answer, why = Worker.run(set, code, opts)
  step("run " .. tostring(set.next - 1) .. (if answer ~= nil then " answered" else " failed: " .. tostring(why) end))
  if answer == nil then return nil, why end
  return answer
end

local function worker_close(set: Worker.Set)
  step("close")
  Worker.close(set)
  step("closed")
end

local function tools_run(name: string, input: {string: Json.Value}, context: Tools.Context): Tools.Result
  local code = input["code"]
  step(name .. ": " .. (if code is string then code:match("^[^\n]*") or "" else "" end))
  local result = Tools.run(name, input, context)
  step(name .. (if result.is_error then " refused or failed" else " answered" end))
  return result
end

local set_of_worker = AgentWorkerFixture.set

--- `answer` as JSON text, for an assertion's message.
local function shown(answer: Worker.Answer): string
  local text, _ = Json.encode(answer)
  return text or "?"
end

local function run(w: Worker.Set, code: string, seconds?: integer, cwd?: string): Worker.Answer
  local dir = cwd or assert(Fs.mkdtemp("agent-worker-"))
  return assert(worker_run(w, code, { cwd = dir, seconds = seconds or 60 }))
end

local function test_a_snippet_runs_and_answers_what_it_printed_and_returned()
  local w = set_of_worker()
  local answer = run(w, "print(\"hello\")\nreturn { n = 2 }\n")
  assert(answer["ok"] == true and answer["output"] == "hello\n", shown(answer))
  local value, _ = Json.to_object(answer["value"])
  assert(value ~= nil and value["n"] == 2, shown(answer))
  worker_close(w)
end

local function test_a_refused_snippet_does_not_run_and_the_next_does_in_the_same_worker()
  local w = set_of_worker()
  local refused = run(w, "local Fs = require(\"cosmic.fs\")\nprint(\"ran\")\nFs.reed(\"x\")\n")
  local lines, _ = Json.to_array(refused["refused"])
  assert(lines ~= nil, shown(refused))
  assert(refused["output"] == nil and tostring(lines[1]):find("nearest `read`", 1, true) ~= nil, shown(refused))
  local ran = run(w, "local Fs = require(\"cosmic.fs\")\nprint(Fs.basename(\"/a/b.tl\"))\n")
  assert(ran["ok"] == true and ran["output"] == "b.tl\n", shown(ran))
  assert(w.started == 1, "one worker answered both")
  worker_close(w)
end

--- A statement's `;` is the language's, as in `cosmic -e` and a file: it ends the statement, even before a `(`; one
--- between a table's items is refused.
local function test_a_statements_semicolons_end_it_and_a_tables_are_refused()
  local w = set_of_worker()
  local ran = run(w, "local a, b = 1, 2; print(a); print(b);\nlocal f = print; (f)(3)\n")
  assert(ran["ok"] == true and ran["output"] == "1\n2\n3\n", shown(ran))
  local refused = run(w, "local t = { a = 1; b = 2 }\nprint(t.a)\n")
  local lines = assert(Json.to_array(refused["refused"]))
  assert(tostring(lines[1]):find("(semicolon)", 1, true) ~= nil, shown(refused))
  -- A snippet runs once, so an unused name is no reason to refuse it.
  local unused = run(w, "local seen = 1\nprint(\"ran\")\n")
  assert(unused["ok"] == true and unused["output"] == "ran\n", shown(unused))
  worker_close(w)
end

--- A snippet the checker refuses runs where its rewrites of the errors make one it passes ([`lang.rewrite`]): a number
--- in `..` is written with `tostring`, a `boolean?` condition as `== true`. The answer tells what changed, at the
--- snippet's own places, a prelude before it or not. Where a rewrite leaves it refused, it is refused as it was.
local function test_a_refused_snippet_runs_with_the_checkers_rewrites_and_says_so()
  local w = set_of_worker()
  local ran = run(w, "local n = #Fs.basename(\"/a/b.tl\")\nprint(\"n=\" .. n)\n")
  assert(ran["ok"] == true and ran["output"] == "n=4\n", shown(ran))
  local fixed = assert(Json.to_array(ran["fixed"]))
  assert(#fixed == 1 and fixed[1] == "run.tl:2:15: concat_type: `n` -> `tostring(n)`", shown(ran))
  local tested = run(w, "local function maybe(b: boolean): boolean?\n  if b then return true end\n  return nil\nend\n" ..
      "if maybe(false) then print(1) elseif not maybe(true) then print(2) else print(3) end\n")
  assert(tested["ok"] == true and tested["output"] == "3\n", shown(tested))
  local both = assert(Json.to_array(tested["fixed"]))
  assert(#both == 2 and both[1] == "run.tl:5:4: condition_type: `maybe(false)` -> `maybe(false) == true`" and
      both[2] == "run.tl:5:42: condition_type: `maybe(true)` -> `(maybe(true) == true)`", shown(tested))
  local left = run(w, "local n = 1\nprint(\"n=\" .. n)\nlocal s: string = n\n")
  local lines = assert(Json.to_array(left["refused"]))
  local made = assert(Json.to_array(left["fixed"]))
  assert(#made == 1 and #lines == 1 and tostring(lines[1]):find("not_assignable", 1, true) ~= nil, shown(left))
  worker_close(w)
end

local function test_a_snippet_that_raises_is_answered_with_its_output_and_why()
  local w = set_of_worker()
  local answer = run(w, "print(\"before\")\nerror(\"boom\")\n")
  assert(answer["ok"] == false and answer["output"] == "before\n", shown(answer))
  assert(tostring(answer["error"]):find("boom", 1, true) ~= nil, shown(answer))
  worker_close(w)
end

--- What a snippet raises or returns is its own: a `__tostring` that raises, and an error of more bytes than a line of
--- the worker may hold, are answered, and the worker serves the next.
local function test_a_snippets_error_that_prints_badly_or_long_ends_no_worker()
  local w = set_of_worker()
  local bad = "local class Bad\n  f: function()\n  function __tostring(self): string\n    error(\"no\")\n  end\nend\n" ..
    "local b: Bad = { f = function() end }\n"
  for _, last in ipairs({ "error(b)\n", "return b\n" }) do
    local answer = run(w, bad .. last)
    local told = if last:sub(1, 5) == "error" then answer["error"] else answer["value"] end
    assert(told == "(a table whose __tostring raised an error)", shown(answer))
  end
  local long = run(w, "error((\"x\"):rep(2000000))\n")
  local why = tostring(long["error"])
  assert(long["ok"] == false and why:find("^run%.tl:1: xxx") ~= nil and #why < 20000, tostring(#why))
  assert(why:sub(-32) == "x... (cut: 2000010 bytes in all)", why:sub(-60))
  -- Characters JSON escapes take six bytes each.
  local escaped = run(w, "error((\"\\1\"):rep(2000000))\n")
  assert(escaped["ok"] == false, tostring(escaped["ok"]))
  -- So are the checker's lines, each of which may hold a name of any length.
  local refused = run(w, "-- two long names\nlocal x: integer = " .. ("y"):rep(600000) .. "\nlocal z: integer = " .. ("w"):rep(600000) .. "\n")
  local lines = assert(Json.to_array(refused["refused"]))
  assert(#lines >= 1 and #assert(Json.encode(refused)) < 100000, tostring(#lines))
  assert(run(w, "return 1\n")["value"] == 1 and w.started == 1, "one worker answered them all")
  worker_close(w)
end

local function test_a_snippet_past_its_timeout_ends_the_worker_and_the_next_starts_another()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local answer, why = worker_run(w, "print(\"so far\")\nwhile true do end\n", { cwd = dir, seconds = 1 })
  assert(answer == nil and tostring(why):find("ran past 1 second", 1, true) ~= nil, tostring(why))
  -- What it wrote before it was ended is told, and marked as cut off.
  assert(tostring(why):find("it wrote 7 bytes before it was ended:\nso far\n[output cut off here: the snippet was ended]",
    1, true) ~= nil, tostring(why))
  local after = run(w, "return 7\n")
  assert(after["value"] == 7 and w.started == 2, shown(after))
  worker_close(w)
end

--- The run tool shows the model what a snippet printed and returned, and a refusal as an error that ran nothing.
local function test_the_run_tool_shows_what_a_snippet_printed_returned_and_was_refused_for()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local context: Tools.Context = { cwd = dir, worker = w }
  local ran = tools_run("run", { code = "print(\"two\")\nreturn 2\n" }, context)
  assert(not ran.is_error and ran.text == "two\nReturned: 2", ran.text)
  -- A list of strings is lines: one to a line, not JSON; any other list stays JSON.
  local lines = tools_run("run", { code = "return { \"a b\", \"c\" }\n" }, context)
  assert(not lines.is_error and lines.text == "Returned:\na b\nc", lines.text)
  local mixed = tools_run("run", { code = "local mixed: {string | integer} = { \"a\", 1 }\nreturn mixed\n" }, context)
  assert(not mixed.is_error and mixed.text == "Returned: [\"a\",1]", mixed.text)
  local uncalled = tools_run("run", { code = "return function(_argv: {string}): integer print(1) return 0 end\n" }, context)
  assert(not uncalled.is_error and uncalled.text:find("Returned: \"returned a function without calling it", 1, true) == 1,
    uncalled.text)
  local refused = tools_run("run", { code = "local n: string = 1\nreturn n\n" }, context)
  assert(refused.is_error and refused.text:find("did not run", 1, true) ~= nil and
      refused.text:find("run.tl:1:", 1, true) ~= nil, refused.text)
  local rewritten = tools_run("run", { code = "local n = 2\nprint(\"n=\" .. n)\n" }, context)
  assert(not rewritten.is_error and rewritten.text == "[The snippet ran once, with these rewrites, which keep " ..
      "what it meant; what it did is done, so do not run it again:\nrun.tl:2:15: concat_type: `n` -> `tostring(n)`]\nn=2\n", rewritten.text)
  local ternary = tools_run("run", { code = "local a = true\nlocal s = a and \"x\" or \"y\"\nprint(s)\n" }, context)
  assert(not ternary.is_error and ternary.text:find("and_ternary", 1, true) ~= nil and
      ternary.text:find("if a then \"x\" else \"y\" end", 1, true) ~= nil and ternary.text:sub(-2) == "x\n", ternary.text)
  local answered = tools_run("run", { code = "print(1)\nHost.reply(\"one line\")\n" }, context)
  assert(not answered.is_error and answered.answer == "one line" and answered.text == "1\n", answered.text)
  local templated = tools_run("run", { code = "local n = 3\nHost.reply(\"{{.n}} files\", { n = n })\n" }, context)
  assert(not templated.is_error and templated.answer == "3 files", templated.text)
  local wrapped = tools_run("run", { code = "Host.reply(Template.text(\"{{.n}} files\", { n = 3 }))\n" }, context)
  assert(not wrapped.is_error and wrapped.answer == "3 files", wrapped.text)
  local typo = tools_run("run", { code = "Host.reply(\"{{.m}} files\", { n = 3 })\n" }, context)
  assert(typo.is_error and typo.answer == nil and typo.text:find("field_unknown", 1, true) ~= nil, typo.text)
  -- A literal with a slot and no data is refused before the snippet runs.
  local alone = tools_run("run", { code = "print(1)\nHost.reply(\"{{.n}} files\")\n" }, context)
  assert(alone.is_error and alone.answer == nil and alone.text:find("1\n", 1, true) == nil, alone.text)
  local nonliteral = tools_run("run", { code = "local t = \"{{.n}} files\"\nHost.reply(t, { n = 3 })\n" }, context)
  assert(nonliteral.is_error and nonliteral.answer == nil, nonliteral.text)
  -- Text that is no literal and has no slot is replied as it is.
  local plain = tools_run("run", { code = "local t = \"3 files\"\nHost.reply(t)\n" }, context)
  assert(not plain.is_error and plain.answer == "3 files", plain.text)
  local blank = tools_run("run", { code = "Host.reply(\"  \")\n" }, { cwd = dir, worker = w })
  assert(blank.is_error and blank.answer == nil and blank.text:find("blank", 1, true) ~= nil, blank.text)
  local raised_after = tools_run("run", { code = "Host.reply(\"no\")\nerror(\"boom\")\n" },
    { cwd = dir, worker = w })
  assert(raised_after.is_error and raised_after.answer == nil, raised_after.text)
  local partly = tools_run("run", { code = "local n = 2\nprint(\"n=\" .. n)\nlocal s: string = n\n" }, context)
  assert(partly.is_error and partly.text:find("It made these rewrites", 1, true) ~= nil and
      partly.text:find("run.tl:2:15: concat_type", 1, true) ~= nil and partly.text:find("not_assignable", 1, true) ~= nil,
    partly.text)
  local raised = tools_run("run", { code = "error(\"boom\")\n" }, context)
  assert(raised.is_error and raised.text:find("Error: run.tl:1: boom", 1, true) ~= nil, raised.text)
  local long = tools_run("run", { code = "for i = 1, 4000 do print(\"line \" .. tostring(i)) end\n" }, context)
  -- Past 4KB, its start and its end, and between them a line of how much was cut.
  assert(not long.is_error and long.text:find("Output cut", 1, true) ~= nil and long.text:find("line 4000\n", 1, true) ~= nil and
      long.text:find("\nline 1\n", 1, true) ~= nil and long.text:find("line 2000\n", 1, true) == nil and
      long.text:find(" cut ...]\n", 1, true) ~= nil and #long.text < 4300 and long.raw ~= nil, long.text:sub(1, 200))
  -- Past 64KB, the count is of all that was cut, not of what the worker sent.
  local huge = tools_run("run", { code = "for i = 1, 40000 do print(\"line \" .. tostring(i)) end\n" }, context)
  local cut_bytes = tonumber(huge.text:match("%[%.%.%. (%d+) bytes cut %.%.%.%]")) or 0
  assert(not huge.is_error and cut_bytes > 400000 and huge.text:find("line 40000\n", 1, true) ~= nil, huge.text:sub(1, 300))
  local wide = tools_run("run", { code = "for i = 1, 4000 do print(\"line \" .. tostring(i)) end\n", output_bytes = 60000 },
    context)
  assert(not wide.is_error and wide.text:find("line 2000\n", 1, true) ~= nil and #wide.text > 8400, wide.text:sub(1, 200))
  local narrow = tools_run("run", { code = "print(1)\n", output_bytes = 10 }, context)
  assert(narrow.is_error and narrow.text:find("output_bytes is 10: give 1024 to 65536", 1, true) ~= nil, narrow.text)
  assert(#long.text < 5 * 1024, tostring(#long.text))
  local none = tools_run("run", { code = "local x = 1\nassert(x == 1)\n" }, context)
  assert(not none.is_error and none.text == "(no output)", none.text)
  worker_close(w)
end

--- A turn the user stops ends the snippet running, and the worker with it.
local function test_a_stopped_turn_ends_the_snippet_and_the_worker()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local asked = 0
  local answer, why = worker_run(w, "while true do end\n", { cwd = dir, seconds = 60, stopped = function(): boolean
    asked = asked + 1
    return asked > 2
  end })
  assert(answer == nil and tostring(why):find("stopped by the user", 1, true) ~= nil and w.handle == nil, tostring(why))
  worker_close(w)
end

--- What a snippet prints or returns reaches the model whatever its bytes or size, and the snippet reads no request.
local function test_an_answer_holds_any_bytes_and_a_large_value_and_the_snippet_reads_no_request()
  local w = set_of_worker()
  local bytes = run(w, "print(\"a\\xffb\")\nreturn \"\\xfe\"\n")
  assert(bytes["ok"] == true and bytes["output"] == "a\u{FFFD}b\n" and bytes["value"] == "\u{FFFD}", shown(bytes))
  local nulls = run(w, "local Json = require(\"cosmic.json\")\nreturn Json.array({ 1, Json.null, 2 })\n")
  local list, _ = Json.to_array(nulls["value"])
  assert(list ~= nil and #list == 3 and list[2] == Json.null, shown(nulls))
  local big = run(w, "return string.rep(\"x\", 200000)\n")
  assert(big["ok"] == true and tostring(big["value"]):find("more than an answer holds", 1, true) ~= nil, shown(big))
  local written = 0
  for i = 1, 20000 do
    written = written + #("line " .. tostring(i)) + 1
  end
  local much = run(w, "for i = 1, 20000 do print(\"line \" .. tostring(i)) end\n")
  local output = tostring(much["output"])
  assert(much["cut"] == true and #output <= 64 * 1024 + 64 and output:find("line 20000\n", 1, true) ~= nil and
      output:sub(1, 7) == "line 1\n" and output:find(" cut ...]\n", 1, true) ~= nil and
      much["bytes"] == written, #output)
  -- Past a read's chunk, only the start and the end are held.
  local more = run(w, "print(string.rep(\"y\", 3000000))\nprint(\"the end\")\n")
  local tail = tostring(more["output"])
  assert(more["cut"] == true and #tail <= 64 * 1024 + 64 and tail:sub(-8) == "the end\n" and tail:sub(1, 1) == "y" and
      more["bytes"] == 3000000 + 1 + 8 and tail:find("[... 2934473 bytes cut ...]", 1, true) ~= nil, tail:sub(16380, 16420))
  -- 64KB is whole; a byte more is cut.
  local whole = run(w, "print(string.rep(\"z\", 65535))\n")
  assert(whole["cut"] == nil and #tostring(whole["output"]) == 65536, shown(whole))
  local past = run(w, "print(string.rep(\"z\", 65536))\n")
  assert(past["cut"] == true and tostring(past["output"]):find("[... 1 byte cut ...]", 1, true) ~= nil, #tostring(past["output"]))
  -- The count is of the bytes written, whatever they are, and the start ends at a character's end.
  local bad = run(w, "print(string.rep(\"\\xff\", 69999))\n")
  assert(bad["cut"] == true and tostring(bad["output"]):find("[... 4464 bytes cut ...]", 1, true) ~= nil, #tostring(bad["output"]))
  local split = run(w, "print(string.rep(\"a\", 16383) .. \"\u{e9}\" .. string.rep(\"b\", 70000))\n")
  local split_out = tostring(split["output"])
  assert(split_out:sub(16383, 16384) == "a\n" and split_out:find("\u{FFFD}", 1, true) == nil, split_out:sub(16380, 16420))
  local read_input = "local Fs = require(\"cosmic.fs\")\nlocal got, _ = Fs.stdin:read(100)\nreturn got == false\n"
  local read = run(w, read_input, 10)
  assert(read["ok"] == true and read["value"] == true, shown(read))
  assert(w.started == 1, "one worker answered all")
  worker_close(w)
end

--- A stop check that holds the thread past the snippet's time does not cost it an answer that came meanwhile.
local function test_an_answer_that_came_as_a_stop_check_held_the_thread_is_taken()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  -- The worker is started, in `dir`, so the time of the next snippet is its own.
  assert(assert(worker_run(w, "return 1\n", { cwd = dir, seconds = 60 }))["value"] == 1)
  local held = false
  -- The snippet goes on once the first check holds the thread, which it does until the snippet's time is out and its
  -- last statement ran, however slow the host.
  local answer, why = worker_run(w, "local Fs, Clock = require(\"cosmic.fs\"), require(\"cosmic.clock\")\n" ..
      "while not assert(Fs.status(\"held\")).exists do assert(Clock.sleep(Clock.ms(20))) end\n" ..
      "assert(Fs.write(\"ran\", \"\"))\nreturn 7\n",
    { cwd = dir, seconds = 1, stopped = function(): boolean
      if not held then
        held = true
        assert(Fs.write(dir .. "/held", ""))
        local from = Clock.monotonic_ns()
        while Clock.monotonic_ns() < from + Clock.ms(1500) or
            (not assert(Fs.status(dir .. "/ran")).exists and Clock.monotonic_ns() < from + Clock.seconds(20)) do
          local _, _ = sys.nanosleep(Clock.ms(50))
        end
        -- And a while for the answer itself.
        local _, _ = sys.nanosleep(Clock.seconds(1))
      end
      return false
    end })
  assert(answer ~= nil and answer["value"] == 7, tostring(why))
  worker_close(w)
end

--- A snippet whose call was still served at its time ran past it, though it answers at once when the call ends.
local function test_a_snippet_whose_call_ends_past_its_time_ran_past_it()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  assert(assert(worker_run(w, "return 1\n", { cwd = dir, seconds = 60 }))["value"] == 1)
  local serving, asking, held = false, false, false
  local answer, why = worker_run(w, "local _, _ = pcall(require(\"cosmic.agent.host\").history, \"SELECT 1\")\nreturn 7\n",
    { cwd = dir, seconds = 1, serve = function(_: string, _: Json.Value, budget: Worker.Budget): (Json.Value) | (nil, Failure)
      serving = true
      while true do
        asking = true
        local over = budget.over()
        asking = false
        if over or not Clock.sleep(Clock.ms(1)) then break end
      end
      return nil, Failure.new("stopped at the time limit")
    end, stopped = function(): boolean
      -- One check, not the call's own, holds the thread past the snippet's time, so the call ends in the last look for
      -- an answer.
      if serving and not asking and not held then
        held = true
        local _, _ = sys.nanosleep(Clock.ms(1200))
      end
      return false
    end })
  assert(answer == nil and tostring(why):find("ran past 1 second", 1, true) ~= nil, tostring(why))
  worker_close(w)
end

--- A command that is still running when the snippet's time ends gives the model what it wrote and the way to run it longer,
--- and the worker goes on.
local function test_a_command_past_the_snippets_time_tells_what_it_wrote()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local context: Tools.Context = { cwd = dir, worker = w, commands = true }
  assert(not tools_run("run", { code = "print(1)" }, context).is_error)
  local slow = tools_run("run", { code = "print(\"first\")\nprint(Host.bash(\"echo building; sleep 20\").output)", timeout = 3 }, context)
  assert(slow.is_error and slow.text:find("first\n", 1, true) ~= nil and slow.text:find("It wrote 9 bytes:\nbuilding\n", 1, true) ~= nil,
    slow.text)
  assert(slow.text:find("larger `timeout` (seconds; 0 is no limit)", 1, true) ~= nil, slow.text)
  assert(w.started == 1, "the worker was ended")
  -- With no limit, and under one, a command that ends in time is answered as before.
  for _, timeout in ipairs({ 0, 20 }) do
    local done = tools_run("run", { code = "print(Host.bash(\"echo done; exit 3\").code)", timeout = timeout }, context)
    assert(not done.is_error and done.text == "3\n", done.text)
  end
  worker_close(w)
end

--- While a person is asked, the time of a command does not run out: the worker asks the agent again how long it has.
local function test_a_command_goes_on_when_its_time_was_moved()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local asked = 0
  local answer, why = worker_run(w, "return Host.bash(\"sleep 0.5; echo done\").output", { cwd = dir, seconds = 20, commands = true,
    serve = function(name: string, _: Json.Value, _: Worker.Budget): (Json.Value) | (nil, Failure)
      assert(name == "program_left")
      asked = asked + 1
      return if asked == 1 then Clock.ms(100) else Clock.seconds(5) end
    end })
  assert(answer ~= nil and answer["value"] == "done\n" and asked == 2, tostring(why))
  worker_close(w)
end

--- A snippet that prints without end runs to its timeout, the worker read as it writes.
local function test_a_snippet_that_prints_without_end_runs_to_its_timeout()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local answer, why = worker_run(w, "while true do print(string.rep(\"z\", 4096)) end\n", { cwd = dir, seconds = 2 })
  assert(answer == nil and tostring(why):find("ran past 2 seconds", 1, true) ~= nil, tostring(why))
  -- Only the end of what it wrote is told, and how much came before.
  local said = tostring(why)
  assert(said:find(" bytes before ...]\n", 1, true) ~= nil and said:find("the last 4096 bytes here", 1, true) ~= nil and
      said:sub(-44) == "[output cut off here: the snippet was ended]" and #said < 4096 + 400, said:sub(1, 300))
  worker_close(w)
end

--- What a program an earlier snippet started writes after that snippet ended is not the next snippet's output,
--- nor is a snippet's end mark another's.
local function test_a_late_write_and_a_snippets_own_mark_are_not_the_next_snippets_output()
  -- macOS has no setsid program, so the shell could leave nothing behind that outlives its group.
  if not assert(Fs.status("/usr/bin/setsid")).exists then
    Test.skip("this host has no /usr/bin/setsid to leave a program in a session of its own")
    return
  end
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  -- The shell leaves a program behind in a session of its own, which outlives the shell's group and writes once the
  -- snippet ended.
  -- The left one runs in the background of the shell, not as a leader of its group, so setsid makes its session at
  -- once with no fork of its own and no -f, which busybox's setsid (Alpine's) has not. Child.run ends what is left of
  -- its group when the shell exits, so the shell waits, up to 5 s, for the left one, past setsid, to say it is up.
  local late = "local Child = require(\"cosmic.child\")\n" ..
    "local _ = assert(Child.run({ \"/bin/sh\", \"-c\", " ..
    "\"/usr/bin/setsid /bin/sh -c 'echo > up; until [ -e go ]; do sleep 0.05; done; echo late; echo late > wrote' & " ..
    "i=0; until [ -e up ] || [ $i -ge 100 ]; do sleep 0.05; i=$((i + 1)); done\" },\n" ..
    "  { stdout = \"inherit\", stderr = \"inherit\", timeout_ns = 10 * 1000000000 }))\n" ..
    "print(\"now\")\n"
  local first = run(w, late, nil, dir)
  assert(first["ok"] == true and first["output"] == "now\n", shown(first))
  -- The left program writes once the snippet ended, when told to.
  assert(Fs.write(dir .. "/go", ""))
  local deadline = Clock.monotonic_ns() + Clock.seconds(5)
  local wrote, _ = Fs.read(dir .. "/wrote")
  -- The shell makes the file before it writes the line, so an empty file is one not yet written.
  while wrote ~= "late\n" and Clock.monotonic_ns() < deadline do
    local _, _ = Clock.sleep(Clock.ms(5))
    local again, _ = Fs.read(dir .. "/wrote")
    wrote = again
  end
  -- Past the file, the echo to the pipe came first.
  local listed, _ = Fs.list(dir)
  assert(wrote == "late\n", "the late program wrote: " .. tostring(wrote) .. " in " ..
      (if listed ~= nil then table.concat(listed, ",") else "?" end))
  local after = run(w, "print(\"next\")\n", nil, dir)
  assert(after["ok"] == true and after["output"] == "next\n", shown(after))
  -- A snippet that prints another request's end mark ends no output but its own.
  local spoof = "local Worker = require(\"cosmic.agent.worker\")\n" ..
    "print(\"a\" .. Worker.mark(\"end\", 99) .. Worker.mark(\"start\", 5) .. \"b\")\n"
  local own = run(w, spoof, nil, dir)
  assert(own["ok"] == true and tostring(own["output"]):sub(1, 1) == "a" and tostring(own["output"]):sub(-2) == "b\n",
    shown(own))
  local last = run(w, "print(\"last\")\n", nil, dir)
  assert(last["ok"] == true and last["output"] == "last\n", shown(last))
  worker_close(w)
end

--- Calls a snippet makes from tasks of its own are out at once, and the agent serves each in a task of its own: each
--- of the first four calls is held until all four are being served, which only calls served at once can be, and
--- each gets its own reply. Held calls wait for the others, never for a time, so a slow core only slows the test.
local function test_calls_from_a_snippets_tasks_are_served_at_once()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local served = 0
  local held = 0
  local most_held = 0
  local serve: Worker.Serve = function(name: string, args: Json.Value, _: Worker.Budget): (Json.Value) | (nil, Failure)
    served = served + 1
    local n = math.tointeger(args)
    if n ~= nil and n <= 4 then
      held = held + 1
      if held > most_held then most_held = held end
      -- Calls served one at a time would leave this one alone here until its deadline.
      local deadline = Clock.monotonic_ns() + Clock.seconds(20)
      while most_held < 4 and Clock.monotonic_ns() < deadline do
        -- A cancelled task's sleep returns at once: stop, rather than spin to the deadline.
        local slept, _ = Clock.sleep(Clock.ms(1))
        if not slept then break end
      end
      held = held - 1
    elseif n == 6 or n == 7 then
      -- Still being served when its task is cancelled, or closed as another raises.
      local _, _ = Clock.sleep(Clock.ms(500))
    end
    if name == "fail" then return nil, Failure.new("refused " .. tostring(args)) end
    return "napped " .. tostring(args)
  end
  local code = [[
local Host = require("cosmic.agent.host")
local Poll = require("cosmic.poll")
local got: mut {integer: string} = {}
Poll.run(function()
  for i = 1, 4 do
    local _ = Poll.spawn(function()
      local value, why = Host.call(if i == 3 then "fail" else "nap" end, i)
      got[i] = if value ~= nil then tostring(value) else tostring(why) end
    end)
  end
end)
print(got[1], got[2], got[3], got[4])
local after, _ = Host.call("nap", 5)
print(tostring(after))
]]
  local answer = assert(worker_run(w, code, { cwd = dir, seconds = 30, serve = serve }))
  assert(answer["ok"] == true and answer["output"] == "napped 1\tnapped 2\thost: fail: refused 3\tnapped 4\n" ..
      "napped 5\n", shown(answer))
  assert(served == 5, tostring(served))
  assert(most_held == 4, "the four calls were served at once: at most " .. tostring(most_held) .. " together")
  -- A call a cancelled task left, one a task closed as another raised and one too long to send leave
  -- the next run and the next snippet as they were.
  local left = [[
local Clock = require("cosmic.clock")
local Host = require("cosmic.agent.host")
local Poll = require("cosmic.poll")
Poll.run(function()
  local task = Poll.spawn(function() local _, _ = Host.call("nap", 6) end)
  local _, _ = task:join(Clock.ms(100))
  task:cancel()
end)
local ok, _ = pcall(Poll.run, function()
  local _ = Poll.spawn(function() local _, _ = Host.call("nap", 7) end)
  local _ = Poll.spawn(function() error("boom") end)
end)
print(ok)
Poll.run(function()
  local _ = Poll.spawn(function() print(Host.call("nap", ("x"):rep(600000)) == nil) end)
end)
Poll.run(function()
  for i = 9, 10 do
    local _ = Poll.spawn(function() print(tostring(Host.call("nap", i)!)) end)
  end
end)
]]
  local cut = assert(worker_run(w, left, { cwd = dir, seconds = 30, serve = serve }))
  assert(cut["ok"] == true and cut["output"] == "false\ntrue\nnapped 9\nnapped 10\n", shown(cut))
  local after = assert(worker_run(w, "local Host = require(\"cosmic.agent.host\")\nlocal v, _ = Host.call(\"nap\", 8)\n" ..
      "print(tostring(v))\n", { cwd = dir, seconds = 30, serve = serve }))
  assert(after["ok"] == true and after["output"] == "napped 8\n" and w.started == 1, shown(after))
  worker_close(w)
end

--- A response line out of step, one that is no JSON, and a worker that ends are each told, and the worker ended.
local function test_a_worker_that_answers_wrong_or_ends_is_ended_and_told()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local cases: {{string}} = {
    { "read line; echo '{\"id\":99}'; sleep 5", "a different request" },
    { "read line; echo 'not json'; sleep 5", "not a JSON object" },
    { "read line; echo '{\"id\":99,\"call\":\"history\"}'; sleep 5", "a different request" },
    { "read line; echo '{\"id\":1,\"call\":\"history\"}'; read reply; exit 0", "it ended" },
    { "read line; exit 0", "it ended" },
  }
  for _, case in ipairs(cases) do
    local w = Worker.new({ "/bin/sh", "-c", assert(case[1]) })
    local answer, why = worker_run(w, "return 1\n", { cwd = dir, seconds = 10 })
    assert(answer == nil and tostring(why):find(assert(case[2]), 1, true) ~= nil and w.handle == nil, tostring(why))
  end
end

--- A snippet runs the agent's own bash in its sandbox, and reads what it did as values: a command's output and how it
--- ended.
local function test_a_snippet_runs_the_agents_own_bash()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local context: Tools.Context = { cwd = dir, worker = w, commands = true }
  local ran = tools_run("run", { code = [[
local Host = require("cosmic.agent.host")
local r = Host.bash("printf 'a\\nb'; exit 3")
print(r.output, r.ok, r.code, r.timed_out, r.cut)
local slow = Host.bash("sleep 5", { timeout = 1 })
print(slow.ok, slow.timed_out)
local killed = Host.bash("kill -9 $$")
print(killed.code == nil, killed.signal)
local _, long = pcall(Host.bash, "true", { timeout = 10000000000 })
print(tostring(long))
]] }, context)
  assert(not ran.is_error and ran.text:find("a\nb\tfalse\t3\tfalse\tfalse\nfalse\ttrue\ntrue\t9\n", 1, true) ~= nil,
    ran.text)
  assert(ran.text:find("timeout is 10000000000: give 1 to", 1, true) ~= nil, ran.text)
  -- The calls the run tool's description shows check as written.
  local described = tools_run("run", { code = "local Host = require(\"cosmic.agent.host\")\nprint(Host.modules())\n" ..
      "print(Host.docs(\"cosmic.fs\"))\nlocal Fs = require(\"cosmic.fs\")\n" ..
      "assert(Fs.write(\"described.txt\", \"x\"))\nprint(assert(Fs.read(\"described.txt\")), #assert(Fs.list(\".\")))\n" ..
      "print(if #Host.modules() > 0 then \"a\" else \"b\" end)\n" }, context)
  assert(not described.is_error, described.text)
  -- So does the description's example, the end of the description, on a directory of three files.
  local run_tool: Tools.Tool? = nil
  for _, t in ipairs(Tools.all()) do
    if t.name == "run" then run_tool = t end
  end
  local example = assert(assert(run_tool).description:match("For example:\n(.*)$"))
  assert(Fs.write(dir .. "/one.tl", "x\n"))
  assert(Fs.write(dir .. "/notes.txt", "x\n"))
  local shown_example = tools_run("run", { code = example }, context)
  assert(not shown_example.is_error and shown_example.text:find("^tl 1\ntxt 2\n") ~= nil, shown_example.text)
  -- Host, Fs and Json need no require; a snippet's own local of the name is its own, and the lines stay its own.
  local bare = tools_run("run", { code = "print(#Shell.find(\".\")!, Json.quote(\"x\"), Fs.basename(\"/a/b\"))" }, context)
  assert(not bare.is_error and bare.text:find("^3\t\"x\"\tb\n") ~= nil, bare.text)
  local own = tools_run("run", { code = "local Host = 7\nprint(Host + 1)" }, context)
  assert(not own.is_error and own.text:find("^8\n") ~= nil, own.text)
  -- A snippet that requires one of the prelude's modules itself still has the others.
  local mixed = tools_run("run", { code = "local Json = require(\"cosmic.json\")\nprint(Json.encode({ Fs.read(\"one.tl\")! })!)" },
    context)
  assert(not mixed.is_error and mixed.text:find('^%["x') ~= nil, mixed.text)
  for _, code in ipairs({ "local Json: integer = 3\nprint(Fs.read(\"one.tl\")!, Json + 1)",
      -- A `local` in a comment or a string binds nothing.
      "-- local Json = 1\nprint(Json.quote(\"q\"))", "print(\"local Json = 1\", Json.quote(\"q\"))" }) do
    local r = tools_run("run", { code = code }, context)
    assert(not r.is_error, code .. ": " .. r.text)
  end
  -- A refusal of its own is told as it is, with the other prelude names bound.
  local own_error = tools_run("run", { code = "local Json = require(\"cosmic.json\")\nlocal n: integer = Fs.read(\"one.tl\")!" },
    context)
  assert(own_error.is_error and own_error.text:find("not_assignable", 1, true) ~= nil and
      own_error.text:find("not declared", 1, true) == nil, own_error.text)
  local wrong = tools_run("run", { code = "print(Shell.find(\".\")!)\nlocal n: integer = \"x\"\nprint(n)" }, context)
  assert(wrong.is_error and wrong.text:find(":2:", 1, true) ~= nil, wrong.text)
  -- A name in a string or a comment, a binding of the name, and a first line that begins with `(` all run.
  for code, said in pairs({ ["print(\"Host\") -- Fs.read is slow"] = "^Host\n",
      ["local function Host(): integer return 2 end\nprint(Host())"] = "^2\n",
      ["for _, Fs in ipairs({ 3 }) do print(Fs) end"] = "^3\n", ["(print)(Fs.read(\"one.tl\")!)"] = "^x\n\n" }) do
    local r = tools_run("run", { code = code }, context)
    assert(not r.is_error and r.text:find(said) ~= nil, code .. ": " .. r.text)
  end
  local commented = tools_run("run", { code = "-- a note\n(print)(Fs.read(\"one.tl\")!)" }, context)
  assert(not commented.is_error and commented.text:find("^x\n") ~= nil, commented.text)
  -- A hint that names a snippet's own line-1 local is the snippet's refusal, not the bare one's.
  local typo = tools_run("run", { code = "local count = #Shell.lines(\"one.tl\")!\nprint(cuont)" }, context)
  assert(typo.is_error and typo.text:find("cuont", 1, true) ~= nil and typo.text:find("`Host`", 1, true) == nil, typo.text)
  -- Beside a type error on its line, a `;` is no refusal.
  local both = tools_run("run", { code = "local n: integer = \"x\"; print(n)" }, context)
  assert(both.is_error and both.text:find("(semicolon)", 1, true) == nil and
      both.text:find("(not_assignable)", 1, true) ~= nil, both.text)
  -- A refusal on line 1 tells the snippet's own column, not one the prelude moved.
  local first = tools_run("run", { code = "local n: integer = Fs.read(\"one.tl\")!" }, context)
  assert(first.is_error and first.text:find("run.tl:1:20:", 1, true) ~= nil, first.text)
  -- A timeout past the most a snippet may take is refused before it runs.
  local huge = tools_run("run", { code = "print(1)", timeout = 10000000000 }, context)
  assert(huge.is_error and huge.text:find("give 1 to 2147483 seconds", 1, true) ~= nil, huge.text)
  -- A timeout or output_bytes that is no integer is refused, not taken as none.
  local worded = tools_run("run", { code = "print(1)", timeout = "ten" }, context)
  assert(worded.is_error and worded.text:find("timeout must be an integer", 1, true) ~= nil, worded.text)
  local half = tools_run("run", { code = "print(1)", output_bytes = 2048.5 }, context)
  assert(half.is_error and half.text:find("output_bytes must be an integer", 1, true) ~= nil, half.text)
  worker_close(w)
end

--- A snippet reads sessions.db through the agent (Host.history), whose query the agent runs read-only, row by row: a write, a
--- copy (VACUUM INTO) and an attach are refused.
local function test_a_snippet_queries_the_sessions_through_the_agent()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local db = assert(Sessions.open(dir .. "/sessions.db"))
  local id = assert(Sessions.start(db, "/", "m", 0))
  local _ = assert(Sessions.output(db, id, { tool = "bash", input = "{}", text = "a\xffb", is_error = false }))
  local found = assert(Sessions.output(db, id, { tool = "bash", input = "{}", text = "a needle in the haystack",
    is_error = false }))
  local context: Tools.Context = { cwd = dir, worker = w, db = db, session = id }
  local code = [[
local Host = require("cosmic.agent.host")
local rows = Host.history("SELECT tool, text, 1.5 AS r, NULL AS z, ?1 AS here FROM outputs ORDER BY number")
local row = assert(rows[1])
print(row["tool"], row["text"], row["r"], row["z"] == require("cosmic.json").null, row["here"])
local refused, why = pcall(Host.history, "DELETE FROM outputs")
print(not refused, tostring(why))
for _, statement in ipairs({ "VACUUM INTO 'COPY'", "ATTACH 'KEPT' AS b" }) do
  local copied, copy_why = pcall(Host.history, statement)
  print("refused", not copied, tostring(copy_why))
end
local hit = assert(Host.history("SELECT outputs.id, snippet(outputs_fts, 0, '>>', '<<', '...', 64) AS s " ..
  "FROM outputs_fts JOIN outputs ON number = outputs_fts.rowid WHERE outputs_fts MATCH '\"haystack\"'")[1])
print("found", hit["id"], hit["s"])
local again = Host.history("SELECT count(*) AS n FROM outputs")
return assert(again[1])["n"]
]]
  local copy = dir .. "/copy.db"
  local named = code:gsub("COPY", function(): string return copy end):gsub("KEPT", function(): string
    return dir .. "/sessions.db"
  end)
  local ran = tools_run("run", { code = named }, context)
  assert(not ran.is_error, ran.text)
  assert(ran.text:find("bash\ta\u{FFFD}b\t1.5\ttrue\t" .. tostring(id) .. "\n", 1, true) ~= nil, ran.text)
  assert(ran.text:find("true\thost: history: not authorized", 1, true) ~= nil and ran.text:find("refuses a write", 1, true) ~= nil,
    ran.text)
  assert(ran.text:find("Returned: 2", 1, true) ~= nil, ran.text)
  assert(ran.text:find("found\t" .. found .. "\ta needle in the >>haystack<<", 1, true) ~= nil, ran.text)
  local _, refusals = ran.text:gsub("refused\ttrue\t[^\n]*refuses an ATTACH", "")
  assert(refusals == 2 and not assert(Fs.status(copy)).exists, ran.text)
  local big = tools_run("run", { code = "local Host = require(\"cosmic.agent.host\")\n" ..
      "local _, why = pcall(Host.history, \"SELECT printf('%.1000c', 'x') AS x FROM generate_series(1, 1000)\")\n" ..
      "return tostring(why)\n" }, context)
  assert(big.text:find("narrow the query", 1, true) ~= nil and big.text:find("after 5", 1, true) ~= nil, big.text)
  local other = tools_run("run", { code = "local Host = require(\"cosmic.agent.host\")\n" ..
      "local _, why = Host.call(\"shell\", { command = \"id\" })\nreturn tostring(why)\n" }, context)
  assert(other.text:find("serves no call", 1, true) ~= nil and other.text:find("history, mcp.call", 1, true) ~= nil, other.text)
  -- Host.store and Host.load are gone, and so are the calls they made.
  local gone = tools_run("run", { code = "local Host = require(\"cosmic.agent.host\")\n" ..
      "local _, why = Host.call(\"store.get\", { key = \"k\" })\nreturn tostring(why)\n" }, context)
  assert(gone.text:find("serves no call \\\"store.get\\\"", 1, true) ~= nil and gone.text:find("store.put", 1, true) == nil, gone.text)
  -- Sessions kept in memory have no file to open again read-only, so history is refused, not run on another database.
  local kept = assert(Sessions.open(":memory:"))
  local memory = tools_run("run", { code = "local Host = require(\"cosmic.agent.host\")\n" ..
      "local _, why = pcall(Host.history, \"SELECT 1 AS n\")\nreturn tostring(why)\n" },
    { cwd = dir, worker = w, db = kept, session = id })
  local _, _ = kept:close()
  assert(memory.text:find("the sessions database has no file to read", 1, true) ~= nil, memory.text)
  assert(w.started == 1, "one worker answered all")
  worker_close(w)
  local _, _ = db:close()
end

--- A snippet reads one kept output whole by the id its note names (Host.output), one past what a reply holds too,
--- and an id with no output raises.
local function test_a_snippet_reads_a_kept_output_by_its_id()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local db = assert(Sessions.open(dir .. "/sessions.db"))
  local id = assert(Sessions.start(db, "/", "m", 0))
  local kept = assert(Sessions.output(db, id, { tool = "run", input = "{}", text = "first\nsecond\n", is_error = false }))
  -- Past what one reply holds as JSON, where each control character takes six bytes.
  local big = assert(Sessions.output(db, id, { tool = "bash", input = "{}", text = string.rep("x\1", 300000),
    is_error = false }))
  local context: Tools.Context = { cwd = dir, worker = w, db = db, session = id }
  local code = "local Host = require(\"cosmic.agent.host\")\n" ..
    "print(#Host.output(\"" .. kept .. "\"))\n" ..
    "print(Host.output(\"" .. big .. "\") == string.rep(\"x\\1\", 300000))\n" ..
    "local _, why = pcall(Host.output, \"it's\")\nprint(tostring(why))\n"
  local ran = tools_run("run", { code = code }, context)
  assert(not ran.is_error, ran.text)
  assert(ran.text:find("13\ntrue\n", 1, true) == 1, ran.text)
  assert(ran.text:find("host: output: no output it's in sessions.db", 1, true) ~= nil, ran.text)
  worker_close(w)
  local _, _ = db:close()
end

--- The rows a query yields are held to JSON and to the reply's limit: no infinity, one column of a name, and control
--- characters counted as their escapes.
local function test_a_snippets_query_answer_is_held_to_json_and_its_limit()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local db = assert(Sessions.open(dir .. "/sessions.db"))
  local id = assert(Sessions.start(db, "/", "m", 0))
  local context: Tools.Context = { cwd = dir, worker = w, db = db, session = id }
  local function returned(query: string): string
    local r = tools_run("run", { code = "local Host = require(\"cosmic.agent.host\")\n" ..
        "local ok, rows = pcall(Host.history, " .. Json.quote(query) .. ")\n" ..
        "if not ok then return tostring(rows) end\nreturn rows\n" }, context)
    return r.text
  end
  local inf = returned("SELECT 1e999 AS x")
  assert(inf:find("JSON holds no number", 1, true) ~= nil, inf)
  local twice = returned("SELECT 1 AS a, 2 AS a")
  assert(twice == "Returned: [{\"a\":2}]", twice)
  -- Control characters take six bytes of JSON each, which the limit counts.
  local escaped = returned("SELECT replace(printf('%.100000c', 'x'), 'x', char(1)) AS c")
  assert(escaped:find("narrow the query", 1, true) ~= nil, escaped:sub(1, 300))
  assert(w.started == 1, "one worker answered all")
  worker_close(w)
  local _, _ = db:close()
end

--- A query past the snippet's time is stopped between its rows, and the worker ended.
local function test_a_snippets_query_is_stopped_at_its_time()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local db = assert(Sessions.open(dir .. "/sessions.db"))
  local id = assert(Sessions.start(db, "/", "m", 0))
  local context: Tools.Context = { cwd = dir, worker = w, db = db, session = id }
  -- A query that runs past the snippet's time is stopped between its rows, and the worker ended.
  local slow = tools_run("run", { code = "local Host = require(\"cosmic.agent.host\")\n" ..
      "local _, _ = pcall(Host.history, \"SELECT NULL AS n FROM generate_series(1, 1000000000000) WHERE value % 200000 = 0\")\n",
    timeout = 2 }, context)
  assert(slow.is_error and slow.text:find("ran past 2 seconds", 1, true) ~= nil, slow.text)
  worker_close(w)
  local _, _ = db:close()
end

--- One query step that never ends by itself is stopped at the snippet's time too, and the agent is not held; a
--- worker with no agent to serve it refuses the call.
local function test_a_snippets_endless_query_step_is_stopped_at_its_time()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local db = assert(Sessions.open(dir .. "/sessions.db"))
  local id = assert(Sessions.start(db, "/", "m", 0))
  local context: Tools.Context = { cwd = dir, worker = w, db = db, session = id }
  -- One step that never ends by itself is stopped at the snippet's time too: the agent is not held.
  local began = Clock.monotonic_ns()
  local endless = tools_run("run", { code = "local Host = require(\"cosmic.agent.host\")\n" ..
      "local _, why = pcall(Host.history, \"WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT count(*) FROM c\")\n" ..
      "return tostring(why)\n", timeout = 2 }, context)
  assert(endless.is_error or endless.text:find("time limit", 1, true) ~= nil, endless.text)
  assert(Clock.monotonic_ns() - began < Clock.seconds(20), "the query was stopped near the snippet's time")
  local served, _ = worker_run(w, "local Host = require(\"cosmic.agent.host\")\nlocal _, why = pcall(Host.history, \"SELECT 1\")\n" ..
      "return tostring(why)\n", { cwd = dir, seconds = 30 })
  assert(served ~= nil and tostring(served["value"]):find("serves no call to this worker", 1, true) ~= nil, if served ~= nil then shown(served) else "nil" end)
  worker_close(w)
  local _, _ = db:close()
end

local function test_a_snippet_calls_an_mcp_servers_tools_as_typed_functions()
  local dir = assert(Fs.mkdtemp("agent-worker-mcp-module-"))
  local script = dir .. "/server.tl"
  assert(Fs.write(script, [=[
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local Server = require("cosmic.mcp.server")
return function(_: {string}): integer
  local server = Server.new{
    info = { name = "adder", version = "1" },
    tools = { {
      tool = { name = "twice", description = "Twice n, as a café counts.", inputSchema = Mcp.object_schema({ n = { type = "integer" } }, { "n" }) },
      call = function(args: {string: Json.Value}, _: Server.Call): (Mcp.ToolResult) | (nil, Failure)
        local n = assert(math.tointeger(args["n"]))
        if n < 0 then return Mcp.result({ "n is negative" }, { failed = true }) end
        return Mcp.result({ tostring(n * 2) })
      end,
    }, {
      tool = {
        name = "sum-up", description = "The sum of values.",
        inputSchema = Mcp.object_schema({ values = { type = "array", items = { type = "integer" } } }),
        outputSchema = Mcp.object_schema({ sum = { type = "integer" }, note = { type = { "string", "null" } } },
          { "sum" }),
      },
      call = function(args: {string: Json.Value}, _: Server.Call): (Mcp.ToolResult) | (nil, Failure)
        local sum = 0
        for _, v in ipairs(Json.array_of(args["values"]) or {}) do sum = sum + assert(math.tointeger(v)) end
        return Mcp.structured({ sum = sum, note = Json.null })
      end,
    }, {
      tool = { name = "sum.up", description = "Files issues about each sum that is wrong. " .. string.rep("And more. ", 20),
        inputSchema = Mcp.object_schema({}) },
      call = function(_: {string: Json.Value}, _: Server.Call): (Mcp.ToolResult) | (nil, Failure)
        return Mcp.result({ "filed" })
      end,
    } },
  }
  assert(server:serve_stdio())
  return 0
end
]=]))
  local started = Test.cosmic({ "--standalone", script }, { env = Test.environment(), timeout_ns = -1 })
  local config = assert(Json.encode({ servers = { adder = { command = Json.array(started.argv), sandbox = "off" } } }))
  assert(Fs.write(dir .. "/mcp.json", config))
  local set = AgentMcp.new(assert(AgentMcp.load(dir .. "/mcp.json")), dir)
  local w = set_of_worker()
  local context: Tools.Context = { cwd = dir, worker = w, mcp = set }
  local code = [[
local adder = require("mcp.adder")
print(adder.twice({ n = 21 }).text)
local _, why = pcall(adder.twice, { n = -1 })
print(tostring(why))
local summed = adder.sum_up({ values = { 1, 2, 3 } })
print(summed.sum, summed.note == nil)
print(adder.sum_up().sum)
print(adder.sum_up({ values = {} }).sum)
]]
  local ran = tools_run("run", { code = code }, context)
  assert(not ran.is_error, ran.text)
  assert(ran.text:find("42\nmcp: adder.twice: n is negative\n6\ttrue\n0\n0\n", 1, true) ~= nil, ran.text)
  -- A wrong argument is the checker's to refuse, in the same worker, the module kept.
  local wrong = tools_run("run", { code = "local adder = require(\"mcp.adder\")\nadder.twice({ n = \"x\" })\n" }, context)
  assert(wrong.is_error and wrong.text:find("run.tl:2:", 1, true) ~= nil, wrong.text)
  local missing = tools_run("run", { code = "local adder = require(\"mcp.adder\")\nadder.twice({})\n" }, context)
  assert(missing.is_error and missing.text:find("run.tl:2:", 1, true) ~= nil, missing.text)
  local declared = tools_run("run", { code = "return require(\"cosmic.agent.host\").declaration(\"adder\")" }, context)
  assert(declared.text:find("record TwiceInput", 1, true) ~= nil and declared.text:find("sum_up: function(arguments?: " ..
      "SumUpInput): SumUpOutput", 1, true) ~= nil, declared.text)
  -- A search finds a tool by a word of its name or its description, best first, and describe shows its Teal alone.
  local search = [[
local Host = require("cosmic.agent.host")
for _, query in ipairs({ "twice", "sum", "issue", "CAFÉ", "zebra" }) do
  local searched = Host.search(query)
  local names: mut {string} = {}
  for i, f in ipairs(searched.found) do names[i] = f.server .. "." .. f.name .. "=" .. f.tool end
  print(query, table.concat(names, ","), #searched.skipped)
end
local one = Host.search("sum", { limit = 1 }).found
local long = assert(Host.search("issue", { limit = 1 }).found[1])
print(#one, #long.about <= 160, long.about:sub(-3), long.teal:find("sum_up_2", 1, true) ~= nil, assert(one[1]).teal:find("function", 1, true) ~= nil)
local _, empty = pcall(Host.search, "!!")
print(empty)
for _, limit in ipairs({ 0, -1 }) do
  local _, why = pcall(Host.search, "sum", { limit = limit })
  print(why)
end
local _, none = pcall(Host.search, "sum", { server = "nope" })
print(none)
local dup = Host.describe("adder", "sum.up")
local by_name = Host.describe("adder", "sum_up_2")
print(dup == by_name, dup:find("sum_up_2: function", 1, true) ~= nil, dup:find("twice", 1, true) == nil)
local missing = Host.describe("adder", "nope")
print(missing)
]]
  local searched = tools_run("run", { code = search }, context)
  assert(not searched.is_error, searched.text)
  local text = searched.text
  for _, part in ipairs({
      "twice\tadder.twice=twice\t0\n",
      "issue\tadder.sum_up_2=sum.up\t0\n",
      "CAFÉ\tadder.twice=twice\t0\n",
      "zebra\t\t0\n",
      "1\ttrue\t...\ttrue\ttrue\n",
      "host: search: the query has no word to look for",
      "host: search: limit is 0, below 1",
      "host: search: limit is -1, below 1",
      "host: search: no server listed its tools: nope:",
      "true\ttrue\ttrue\n",
      "host: describe: the server \"adder\" lists no tool \"nope\"",
  }) do
    assert(text:find(part, 1, true) ~= nil, "missing " .. part .. " in:\n" .. text)
  end
  -- Both tools named sum are found, and the one of no such word is not.
  assert(text:find("sum\tadder.sum_up=sum-up,adder.sum_up_2=sum.up\t0\n", 1, true) ~= nil or
      text:find("sum\tadder.sum_up_2=sum.up,adder.sum_up=sum-up\t0\n", 1, true) ~= nil, text)
  -- Tasks of a snippet call one server at once, each given its own result.
  local at_once = [[
local adder = require("mcp.adder")
local Poll = require("cosmic.poll")
local got: mut {integer: string} = {}
Poll.run(function()
  for i = 1, 3 do
    local _ = Poll.spawn(function() got[i] = adder.twice({ n = i }).text end)
  end
end)
print(got[1], got[2], got[3])
]]
  local parallel = tools_run("run", { code = at_once }, context)
  assert(not parallel.is_error and parallel.text:find("2\t4\t6\n", 1, true) ~= nil, parallel.text)
  local unknown = tools_run("run", { code = "local nope = require(\"mcp.nope\")\nprint(nope)\n" }, context)
  assert(unknown.is_error and unknown.text:find("require(\"mcp.nope\"): host: mcp.tools: no MCP server \"nope\"", 1,
    true) ~= nil, unknown.text)
  AgentMcp.close(set)
  worker_close(w)
end

--- Outside a worker no agent replies to a call.
local function test_a_call_outside_a_worker_raises()
  Test.raises(function() Host.history("SELECT 1") end, "no agent answers here")
end

--- Images that a snippet shows come with its result, a large one made smaller, whatever became of the snippet; one that the
--- model cannot be shown, a fifth, and what is no image raise.
local function test_a_snippet_shows_images()
  local dir = assert(Fs.mkdtemp("agent-worker-show-"))
  local w = set_of_worker()
  -- Noise, which no PNG makes small: 1.9 MB.
  local wide, state = 800, 1
  local bytes: mut {string} = {}
  for i = 1, wide * wide * 4 do
    state = ((state * 1103515245) + 12345) & 0x7fffffff
    bytes[i] = if i % 4 == 0 then "\255" else string.char((state >> 16) & 0xff) end
  end
  local noise = assert(Image.encode({ width = wide, height = wide, rgba = table.concat(bytes) }))
  local dot = assert(Image.encode({ width = 1, height = 1, rgba = "\255\0\0\255" }))
  assert(#noise > 1000000)
  assert(Fs.write(dir .. "/noise.png", noise))
  assert(Fs.write(dir .. "/dot.png", dot))
  local context: Tools.Context = { cwd = dir, worker = w }
  local result = tools_run("run", { code = "Host.show(Fs.read(\"dot.png\")!)\nHost.show(Fs.read(\"noise.png\")!)\nprint(\"two\")\nerror(\"late\")\n" }, context)
  local images = result.images or {}
  assert(result.is_error and #images == 2 and images[1]!.data == dot, result.text)
  local small = assert(Image.info(images[2]!.data))
  assert(small.format == "jpeg" and #images[2]!.data <= 380 * 1024, tostring(#images[2]!.data))
  local replied = tools_run("run", { code = "local reply: Host.Result = { text = \"\", content = { { type = \"text\", text = \"x\" }, " ..
      "{ type = \"image\", data = require(\"cosmic.codec\").base64(Fs.read(\"dot.png\")!) } } }\nHost.show(reply)\n" },
    { cwd = dir, worker = w })
  assert(not replied.is_error and #(replied.images or {}) == 1, replied.text)
  local function refused(code: string, says: string, unseen?: string)
    local got = tools_run("run", { code = code }, { cwd = dir, worker = w, unseen = function(_: {Attachment.Item}): string?
      return unseen
    end })
    assert(got.is_error and got.text:find(says, 1, true) ~= nil and got.text:find("run.tl:1: ", 1, true) ~= nil, got.text)
  end
  refused("for _ = 1, 5 do Host.show(Fs.read(\"dot.png\")!) end\n", "at most 4 images")
  refused("Host.show(\"words\")\n", "host: show: ")
  -- One that is cut short would have the API refuse the session from then on.
  refused("Host.show(Fs.read(\"noise.png\")!:sub(1, 5000))\n", "host: show: ")
  refused("Host.show({ text = \"x\", content = {} })\n", "holds no image")
  refused("Host.show(Fs.read(\"dot.png\")!)\n", "takes no images", "the model x/y takes no images")
  worker_close(w)
end

--- An MCP server of the agent, over stdio: a snippet names it, lists its tools and calls one, through the agent.
local function test_a_snippet_calls_an_mcp_server_through_the_agent()
  local dir = assert(Fs.mkdtemp("agent-worker-mcp-"))
  local script = dir .. "/server.tl"
  assert(Fs.write(script, [=[
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local Server = require("cosmic.mcp.server")
return function(_: {string}): integer
  local server = Server.new{
    info = { name = "adder", version = "1" },
    tools = { {
      tool = { name = "twice", description = "twice n", inputSchema = Mcp.object_schema({ n = { type = "integer" } }, { "n" }) },
      call = function(args: {string: Json.Value}, _: Server.Call): (Mcp.ToolResult) | (nil, Failure)
        local n = math.tointeger(args["n"])
        if n == nil then return nil, Failure.new("n must be an integer") end
        return Mcp.result({ tostring(n * 2) })
      end,
    } },
  }
  assert(server:serve_stdio())
  return 0
end
]=]))
  local started = Test.cosmic({ "--standalone", script }, { env = Test.environment(), timeout_ns = -1 })
  local config = assert(Json.encode({ servers = { adder = { command = Json.array(started.argv), sandbox = "off",
    description = "adds" } } }))
  assert(Fs.write(dir .. "/mcp.json", config))
  local servers = assert(AgentMcp.load(dir .. "/mcp.json"))
  local set = AgentMcp.new(servers, dir)
  local w = set_of_worker()
  local context: Tools.Context = { cwd = dir, worker = w, mcp = set }
  local code = [[
local Host = require("cosmic.agent.host")
local tool = assert(Host.tools("adder")[1])
print(tool["name"], tool["description"])
print(Host.tool("adder", "twice", { n = 21 }).text)
local ok, failed = pcall(Host.tool, "adder", "twice", { n = "x" })
print(ok, tostring(failed))
local _, missing = pcall(Host.tool, "nope", "twice", {})
print(tostring(missing))
]]
  local ran = tools_run("run", { code = code }, context)
  assert(not ran.is_error, ran.text)
  assert(ran.text:find("twice\ttwice n\n42\nfalse\t", 1, true) ~= nil, ran.text)
  assert(ran.text:find("/n: \"x\" is not integer", 1, true) ~= nil, ran.text)
  assert(ran.text:find("no MCP server \"nope\" (the servers: adder)", 1, true) ~= nil, ran.text)
  assert(set.handles["adder"] ~= nil, "the server runs until the session ends")
  -- A server a comment or a string alone names is not asked for its tools.
  local named = tools_run("run", { code = "-- not require(\"mcp.nope\")\nreturn 'require(\"mcp.nope\")'\n" }, context)
  assert(not named.is_error, named.text)
  local required = tools_run("run", { code = "local N = require(\"mcp.nope\")\nreturn N\n" }, context)
  assert(required.is_error and required.text:find("no MCP server \"nope\"", 1, true) ~= nil, required.text)
  AgentMcp.close(set)
  assert(set.handles["adder"] == nil)
  local none = tools_run("run", { code = "local Host = require(\"cosmic.agent.host\")\n" ..
      "local _, why = pcall(Host.tools, \"adder\")\nreturn tostring(why)\n" },
    { cwd = dir, worker = w })
  assert(none.text:find("host: mcp.tools: no MCP server is configured", 1, true) ~= nil, none.text)
  worker_close(w)
end

--- A snippet's request that gets no response fails, naming the host, as one of no http or https URL does.
--- The port is one nothing listens at, so the request fails whether or not the host has a network: a macOS runner's tests
--- may reach the internet, where a Linux one's have no network at all.
local function test_a_failed_fetch_raises_in_the_snippet()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local context: Tools.Context = { cwd = dir, worker = w }
  local ran = tools_run("run", { code = "local Http = require(\"cosmic.http\")\nlocal _, none = Http.fetch(\"http://127.0.0.1:1/\", { timeout_ns = 5000000000 })\n" ..
      "print(tostring(none))\n" ..
      "local _, why = Http.fetch(\"file:///etc/passwd\")\nprint(tostring(why))\n" }, context)
  assert(not ran.is_error and ran.text:find("^http: cannot connect: 127.0.0.1:1: ") ~= nil, ran.text)
  assert(ran.text:find("neither http nor https", 1, true) ~= nil, ran.text)
  worker_close(w)
end

--- A snippet keeps a SQLite file with cosmic.sqlite and hashes with cosmic.hash, in its own directory, with no program run.
local function test_a_snippet_uses_sqlite_and_hash()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local context: Tools.Context = { cwd = dir, worker = w }
  local ran = tools_run("run", { code = "local Sqlite = require(\"cosmic.sqlite\")\nlocal Hash = require(\"cosmic.hash\")\n" ..
      "local db = Sqlite.open(\"notes.db\", { writable = true })!\n" ..
      "db:exec(\"create table t (k text, v integer, n); insert into t values ('a', 1, null)\")!\n" ..
      "local _ = db:run(\"insert into t values (?1, ?2, ?3)\", { \"b\", 2, true })!\n" ..
      "for _, r in ipairs(db:rows(\"select k, v, n from t order by k\")!) do\n" ..
      "  print(r:text(1), r:integer(2), r:kind(3) == \"null\")\nend\n" ..
      "Host.write(\"x.txt\", \"abc\")\nprint(Hash.hex_file(\"sha256\", \"x.txt\")!)\n" ..
      "local _, why = db:rows(\"select nope from t\")\nprint(tostring(why))\n" }, context)
  assert(not ran.is_error and ran.text:find("^a\t1\ttrue\nb\t2\tfalse\n", 1) ~= nil, ran.text)
  assert(ran.text:find("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", 1, true) ~= nil, ran.text)
  assert(ran.text:find("nope", 1, true) ~= nil, ran.text)
  worker_close(w)
end

--- JSON of a known shape is read into records, as the run guide shows: a declared record is checked in a snippet
--- as in a file, and a key the record does not name is dropped.
local function test_a_snippet_reads_json_into_records()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local context: Tools.Context = { cwd = dir, worker = w }
  local ran = tools_run("run", { code = "local Shape = require(\"cosmic.shape\")\n" ..
      "local record Item name: string count: integer end\n" ..
      "local record Page items: {Item} next?: integer end\n" ..
      "local body = '{\"items\": [{\"name\": \"x\", \"count\": 2, \"id\": 7}], \"next\": 2}'\n" ..
      "local page = assert(Shape.decode_into(body, Shape.record_of(\"Page\").spec))\n" ..
      "for _, item in ipairs(page.items) do print(item.name .. tostring(item.count)) end\n" ..
      "if page.next ~= nil then print(\"next \" .. tostring(page.next)) end\n" ..
      "local last = assert(Shape.decode_into('{\"items\": []}', Shape.record_of(\"Page\").spec))\n" ..
      "print(#last.items, last.next == nil)\n" }, context)
  assert(not ran.is_error and ran.text:find("^x2\nnext 2\n0\ttrue\n") ~= nil, ran.text)
  worker_close(w)
end

--- A rewrite after a call the check completes ([`Shape.record_of`]) is made at its place in the snippet, on the call's
--- line and on a later one, and told there: with the Host a prelude binds before the first line, and without.
local function test_a_rewrite_after_a_completed_call_is_made_at_its_place()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local context: Tools.Context = { cwd = dir, worker = w }
  local code = "local record Item name: string end local n = 2\n" ..
    "local item = Shape.decode_into('{\"name\": \"x\"}', Shape.record_of(\"Item\").spec)! print(\"n=\" .. n)\n" ..
    "local s = n > 1 and \"many\" or \"one\"\nprint(item.name, s)\n"
  local told = "run.tl:2:94: concat_type: `n` -> `tostring(n)`\nrun.tl:3:11: and_ternary: " ..
    "`n > 1 and \"many\" or \"one\"` -> `if n > 1 then \"many\" else \"one\" end`]\n"
  for _, last in ipairs({ "", "Host.write(\"a.txt\", \"a\")\n" }) do
    local ran = tools_run("run", { code = code .. last }, context)
    assert(not ran.is_error and ran.text:find(told .. "n=2\nx\tmany\n", 1, true) ~= nil, ran.text)
  end
  worker_close(w)
end

--- A snippet edits a file with Host.edit, the edits written as a list of records with no type named, and a miss says
--- which edit and how to fix it.
local function test_a_snippet_edits_a_file_and_a_miss_says_which_edit()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  assert(Fs.write(dir .. "/a.md", "one teh\ntwo\n"))
  local context: Tools.Context = { cwd = dir, worker = w }
  local ran = tools_run("run", { code = "print(Host.edit(\"a.md\", { { old = \"teh\", new = \"the\" } }))\n" ..
      "print(Fs.read(\"a.md\")!)\n" }, context)
  assert(not ran.is_error and ran.text:find("^1\none the\ntwo\n") ~= nil, ran.text)
  -- What it changed comes back for a person to see: the edit's replacements, and a write's lines.
  local changes = assert(ran.changes)
  local first = assert(changes[1])
  local made = assert(first.edits)
  assert(#changes == 1 and first.path == "a.md" and #made == 1 and assert(made[1]).old == "teh", ran.text)
  local wrote = tools_run("run", { code = "Host.write(\"b.md\", { \"x\", \"y\" })\nHost.write(\"c.md\", \"z\")\n" },
    context)
  local both = assert(wrote.changes)
  assert(#both == 2 and assert(both[1]).lines == 2 and assert(both[2]).lines == 1 and assert(both[2]).path == "c.md",
    wrote.text)
  local missed = tools_run("run", { code = "Host.edit(\"a.md\", { { old = \"zzz\", new = \"y\" } })\n" }, context)
  assert(missed.is_error and missed.text:find("Could not find edits[1] in a.md", 1, true) ~= nil, missed.text)
  assert(missed.changes == nil, missed.text)
  -- A snippet that changes a file and then raises still shows the change.
  local raised = tools_run("run", { code = "Host.write(\"d.md\", \"q\")\nerror(\"after\")\n" }, context)
  assert(raised.is_error and #assert(raised.changes) == 1, raised.text)
  -- An edit of a long text carries the lines it changes, with one of context, not the first 4KB of each side.
  local long = string.rep("same line\n", 1000)
  assert(Fs.write(dir .. "/e.md", long .. "old tail\n"))
  local far = tools_run("run", { code = "local text = Fs.read(\"e.md\")!\n" ..
      "Host.edit(\"e.md\", { { old = text, new = text:gsub(\"old tail\", \"new tail\") } })\n" }, context)
  local shown_edit = assert(assert(assert(far.changes)[1]).edits)
  local first_edit = assert(shown_edit[1])
  assert(first_edit.old == "same line\nold tail\n" and first_edit.new == "same line\nnew tail\n", far.text)
  -- Past the answer's budget a change is only counted.
  local many = tools_run("run", { code = "for i = 1, 40 do Host.write(\"m\" .. tostring(i) .. \".md\", " ..
      "string.rep(\"x\", 10)) end\nfor i = 1, 20 do Host.write(\"n.md\", \"y\") " ..
      "Host.edit(\"n.md\", { { old = \"y\", new = string.rep(\"z\", 4000) .. tostring(i) } }) end\n" }, context)
  local listed = assert(many.changes)
  local last = assert(listed[#listed])
  assert(last.more ~= nil and last.more > 0 and #listed < 80, many.text)
  worker_close(w)
end

--- What `answer` returned, as JSON text: "null" for nothing.
local function value_text(answer: Worker.Answer): string
  local value = answer["value"]
  return Json.encode(if value == nil then Json.null else value end)!
end

--- A snippet requires a module of the working directory's tree, which the checker checks with it and which runs at
--- its first `require`; an edit of the module on disk is read by the next snippet.
local function test_a_snippet_requires_a_module_of_the_working_directory_and_sees_its_edits()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  assert(Fs.mkdirs(dir .. "/lib"))
  assert(Fs.write(dir .. "/util.tl", "local record U\nend\nfunction U.twice(n: integer): integer return n * 2 end\nreturn U\n"))
  assert(Fs.write(dir .. "/lib/init.tl", "local util = require(\"util\")\nlocal record L\nend\n" ..
      "function L.four(n: integer): integer return util.twice(util.twice(n)) end\nreturn L\n"))
  local first = run(w, "local L = require(\"lib\")\nreturn { n = L.four(1) }\n", nil, dir)
  assert(first["ok"] == true and value_text(first) == "{\"n\":4}", shown(first))
  -- An error in the module is told under its own file, and the snippet does not run.
  assert(Fs.write(dir .. "/util.tl", "local record U\nend\nfunction U.twice(n: integer): integer return \"x\" end\nreturn U\n"))
  local broken = run(w, "local L = require(\"lib\")\nreturn { n = L.four(1) }\n", nil, dir)
  local lines = Json.to_array(broken["refused"])!
  assert(tostring(lines[1]):find("^util%.tl:3:") ~= nil, shown(broken))
  assert(Fs.write(dir .. "/util.tl", "local record U\nend\nfunction U.twice(n: integer): integer return n * 3 end\nreturn U\n"))
  local edited = run(w, "local L = require(\"lib\")\nreturn { n = L.four(1) }\n", nil, dir)
  assert(edited["ok"] == true and value_text(edited) == "{\"n\":9}", shown(edited))
  -- The module is held to what a run of the tree holds it to: here, a failure's reason is a string.
  assert(Fs.write(dir .. "/util.tl", "local record U\nend\nfunction U.twice(n: integer): integer?, integer\n" ..
      "  if n < 0 then return nil, 1 end\n  return n * 2, 0\nend\nreturn U\n"))
  local held = run(w, "local U = require(\"util\")\nreturn { n = U.twice(1) }\n", nil, dir)
  local said = Json.to_array(held["refused"])!
  assert(tostring(said[1]):find("^util%.tl:3:1: U%.twice: a failure's reason is exactly a string") ~= nil, shown(held))
  worker_close(w)
end

--- A module of the working directory's tree whose name the binary carries too (a tree module of the checkout the tool
--- was built from) stays the binary's, which a snippet may not require: the refusal says the file is there and why it
--- is not read, and names Host.check, which reads it.
local function test_a_refusal_of_a_tree_module_the_binary_carries_says_why()
  local w = set_of_worker()
  local dir = Fs.mkdtemp("agent-worker-")!
  assert(Fs.mkdirs(dir .. "/lang"))
  assert(Fs.write(dir .. "/lang/chunk_requires.tl", "local record N\nend\nfunction N.mine(): integer return 7 end\nreturn N\n"))
  local refused = run(w, "local N = require(\"lang.chunk_requires\")\nreturn { n = N.mine() }\n", nil, dir)
  local said = tostring(Json.to_array(refused["refused"])![1])
  assert(said:find("lang/chunk_requires.tl is in the tree, but this binary carries a module of that name", 1, true) ~= nil,
    shown(refused))
  assert(said:find("Host.check(\"lang/chunk_requires.tl\")", 1, true) ~= nil, shown(refused))
  -- Host.check reads the tree's file, and a file that requires it.
  local checked = run(w, "Host.check(\"lang/chunk_requires.tl\")\nreturn { passed = true }\n", nil, dir)
  assert(checked["ok"] == true, shown(checked))
  assert(Fs.write(dir .. "/top.tl", "local N = require(\"lang.chunk_requires\")\nlocal s: string = N.mine()\nreturn s\n"))
  local caller = run(w, "Host.check(\"top.tl\")\n", nil, dir)
  assert(caller["ok"] ~= true and tostring(caller["error"]):find("top.tl:2:", 1, true) ~= nil, shown(caller))
  worker_close(w)
end

--- A snippet runs the standard library this binary carries, beside a tree that holds another copy of it (cosmic's own
--- checkout): a refusal of a snippet that requires a `cosmic.*` module whose file in the tree differs says so, and
--- names Host.check, which checks a file against the tree's copy.
local function test_a_refusal_says_the_snippet_reads_the_binarys_copy_of_an_edited_stdlib_module()
  local w = set_of_worker()
  local dir = Fs.mkdtemp("agent-worker-")!
  assert(Fs.mkdirs(dir .. "/cosmic"))
  assert(Fs.write(dir .. "/cosmic/clock.tl", "local record C\nend\nfunction C.mine(): integer return 7 end\nreturn C\n"))
  local refused = run(w, "local C = require(\"cosmic.clock\")\nreturn { n = C.mine() }\n", nil, dir)
  local lines = Json.to_array(refused["refused"])!
  local told: mut {string} = {}
  for i, line in ipairs(lines) do
    told[i] = tostring(line)
  end
  local said = table.concat(told, "\n")
  assert(said:find("this binary's copy of cosmic.clock, not cosmic/clock.tl", 1, true) ~= nil, shown(refused))
  assert(said:find("Host.check", 1, true) ~= nil, shown(refused))
  -- The binary's own text in the tree: a refusal says nothing of it.
  assert(Fs.write(dir .. "/cosmic/clock.tl", assert(Store.source("cosmic.clock"))))
  local plain = run(w, "local C = require(\"cosmic.clock\")\nlocal s: string = 1\nreturn { c = C ~= nil, s = s }\n", nil, dir)
  local plain_lines = Json.to_array(plain["refused"])!
  for _, line in ipairs(plain_lines) do
    assert(not tostring(line):find("binary's copy", 1, true), shown(plain))
  end
  assert(#plain_lines > 0, shown(plain))
  worker_close(w)
end

--- Host.check raises with the checker's lines on a file the snippet names, and passes quietly, with no code of it run: it
--- reads the working directory's tree, as a snippet's require does.
local function test_a_snippet_checks_a_file_it_wrote_without_running_it()
  local w = set_of_worker()
  local dir = Fs.mkdtemp("agent-worker-")!
  assert(Fs.write(dir .. "/util.tl", "local record U\nend\nfunction U.twice(n: integer): integer return n * 2 end\nreturn U\n"))
  assert(Fs.write(dir .. "/top.tl", "local util = require(\"util\")\nprint(\"ran\")\nreturn util.twice(1)\n"))
  local good = run(w, "Host.check(\"top.tl\")\nreturn { passed = true }\n", nil, dir)
  assert(good["ok"] == true and value_text(good) == "{\"passed\":true}" and good["output"] == "", shown(good))
  assert(Fs.write(dir .. "/top.tl", "local util = require(\"util\")\nlocal s: string = util.twice(1)\nreturn s\n"))
  local bad = run(w, "Host.check(\"top.tl\")\nprint(\"after\")\n", nil, dir)
  assert(bad["ok"] ~= true and tostring(bad["error"]):find("top.tl:2:", 1, true) ~= nil and bad["output"] == "", shown(bad))
  -- A module it requires is checked too, read anew: a snippet that loaded it first still sees the edit after.
  local loaded = run(w, "local U = require(\"util\")\nreturn { n = U.twice(2) }\n", nil, dir)
  assert(loaded["ok"] == true and value_text(loaded) == "{\"n\":4}", shown(loaded))
  assert(Fs.write(dir .. "/util.tl", "local record U\nend\nfunction U.twice(n: integer): integer return \"x\" end\nreturn U\n"))
  assert(Fs.write(dir .. "/top.tl", "local util = require(\"util\")\nreturn util.twice(1)\n"))
  local deep = run(w, "Host.check(\"top.tl\")\n", nil, dir)
  assert(deep["ok"] ~= true and tostring(deep["error"]):find("util.tl:3:", 1, true) ~= nil, shown(deep))
  local after = run(w, "local U = require(\"util\")\nreturn { n = U.twice(2) }\n", nil, dir)
  assert(after["refused"] ~= nil, shown(after))
  -- A file whose grammar is refused is told of the modules it does not require in the same answer, each once, and of no
  -- name that is no module.
  assert(Fs.write(dir .. "/top.tl", "type Row = {n: integer}\nlocal a = Fs.read(\"a\")\nlocal b = Fs.read(\"b\")\n" ..
      "local c = Shell.find(\".\")\nreturn { a, b, c, Zork }\n"))
  local both = tostring(run(w, "Host.check(\"top.tl\")\n", nil, dir)["error"])
  assert(both:find("(bare_declaration)", 1, true) ~= nil, both)
  assert(both:find("If you meant these, add at the top: `local Fs = require(\"cosmic.fs\")`, " ..
      "`local Shell = require(\"cosmic.shell\")`", 1, true) ~= nil, both)
  assert(both:find("zork", 1, true) == nil, both)
  -- Where the grammar passes, each name not declared has a line of its own, and nothing is added.
  assert(Fs.write(dir .. "/top.tl", "return Fs.read(\"a\")\n"))
  local scoped = tostring(run(w, "Host.check(\"top.tl\")\n", nil, dir)["error"])
  assert(scoped:find("(unknown_variable)", 1, true) ~= nil and scoped:find("If you meant these", 1, true) == nil, scoped)
  -- Nor where the grammar refused is that of a module it requires.
  assert(Fs.write(dir .. "/util.tl", "type Row = {n: integer}\nreturn {}\n"))
  assert(Fs.write(dir .. "/top.tl", "local util = require(\"util\")\nreturn { util, Fs.read(\"a\") }\n"))
  local near = tostring(run(w, "Host.check(\"top.tl\")\n", nil, dir)["error"])
  assert(near:find("util.tl:1:", 1, true) ~= nil and near:find("If you meant these", 1, true) == nil, near)
  local gone = run(w, "Host.check(\"none.tl\")\n", nil, dir)
  assert(gone["ok"] ~= true, shown(gone))
  worker_close(w)
end

--- Host.check lays out a Teal file that passes, as `cosmic check .` wants it, and leaves one it refuses as it was
--- written, a file it cannot write too; and it holds a file to the contracts that a check of its tree does.
local function test_a_snippet_check_lays_a_file_out_and_holds_it_to_its_trees_contracts()
  local w = set_of_worker()
  local dir = Fs.mkdtemp("agent-worker-")!
  local top = dir .. "/top.tl"
  local loose = "local xs = {1, 2}\nfor _, x in ipairs(xs) do print(x) end\n"
  local laid = "local xs = { 1, 2 }\nfor _, x in ipairs(xs) do\n  print(x)\nend\n"
  Fs.write(top, loose)!
  local good = run(w, "Host.check(\"top.tl\")\nreturn { passed = true }\n", nil, dir)
  assert(good["ok"] == true, shown(good))
  assert(Fs.read(top)! == laid, Fs.read(top)!)
  Fs.write(top, loose .. "local s: string = 1\nprint(s)\n")!
  local bad = run(w, "Host.check(\"top.tl\")\n", nil, dir)
  assert(bad["ok"] ~= true, shown(bad))
  assert(Fs.read(top)! == loose .. "local s: string = 1\nprint(s)\n", Fs.read(top)!)
  Fs.remove(top)!
  Fs.write(dir .. "/target.tl", loose)!
  Fs.symlink("target.tl", top)!
  local linked = run(w, "Host.check(\"top.tl\")\nreturn { passed = true }\n", nil, dir)
  assert(linked["ok"] == true, shown(linked))
  assert(Fs.read(dir .. "/target.tl")! == loose, Fs.read(dir .. "/target.tl")!)
  Fs.write(dir .. "/half.tl", "local function half(n: integer): integer?, string?\n  if n % 2 ~= 0 then return nil, \"odd\" end\n" ..
      "  return n // 2, nil\nend\n\nprint(half(4))\n")!
  local held = run(w, "Host.check(\"half.tl\")\n", nil, dir)
  assert(held["ok"] ~= true and tostring(held["error"]):find("(reason_not_string)", 1, true) ~= nil, shown(held))
  worker_close(w)
end

--- A snippet that mends a module and requires it is refused for the module as it was: the refusal says so, and what to do.
local function test_a_snippet_that_mends_a_module_and_requires_it_is_told_to_mend_it_first()
  local w = set_of_worker()
  local dir = Fs.mkdtemp("agent-worker-")!
  local bad = "local record Lib\n  n: integer\nend\n\nLib.n = \"one\"\n\nreturn Lib\n"
  Fs.write(dir .. "/lib.tl", bad)!
  local mend = "Host.edit(\"lib.tl\", { { old = \"\\\"one\\\"\", new = \"1\" } })\n"
  local use = "local Lib = require(\"lib\")\nreturn { n = Lib.n }\n"
  local both = shown(run(w, mend .. use, nil, dir))
  assert(both:find("lib.tl is checked as it was before this snippet", 1, true) ~= nil and
      Fs.read(dir .. "/lib.tl")! == bad, both)
  local alone = shown(run(w, use, nil, dir))
  assert(alone:find("(not_assignable)", 1, true) ~= nil and alone:find("before this snippet", 1, true) == nil, alone)
  local mended = run(w, mend .. "return { done = true }\n", nil, dir)
  assert(mended["ok"] == true, shown(mended))
  local used = run(w, use, nil, dir)
  assert(used["ok"] == true, shown(used))
  worker_close(w)
end

--- A --modules tree the worker cannot read says so in a refusal, with its reason, rather than only that it holds no
--- module of the name; the --grant that reopens it is named for a tree outside the working directory only, which the
--- sandbox always grants.
local function test_a_tree_the_worker_cannot_read_says_so()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local outside = assert(Fs.mkdtemp("agent-worker-outside-"))
  for _, shut in ipairs({ dir .. "/shut", outside .. "/shut" }) do
    assert(Fs.mkdirs(shut))
    assert(Fs.chmod(shut, 0))
  end
  if Fs.list(dir .. "/shut") ~= nil then
    worker_close(w)
    Test.skip("this user reads a directory of mode 0 (root)")
  end
  local answer: Worker.Answer? = nil
  local ran, why = pcall(function()
    answer = assert(worker_run(w, "local M = require(\"util_test\")\nreturn { m = M ~= nil }\n",
      { cwd = dir, seconds = 60, modules = { "shut", outside .. "/shut" } }))
  end)
  for _, shut in ipairs({ dir .. "/shut", outside .. "/shut" }) do
    assert(Fs.chmod(shut, 448))
  end
  assert(ran, tostring(why))
  local got = assert(answer, "the run answered")
  local said = tostring(Json.to_array(got["refused"])![1])
  assert(said:find("; shut cannot be read here (", 1, true) ~= nil, shown(got))
  assert(said:find("--grant shut:r", 1, true) == nil, shown(got))
  assert(said:find("; " .. outside .. "/shut cannot be read here (", 1, true) ~= nil and
      said:find("grant it with --grant " .. outside .. "/shut:r", 1, true) ~= nil, shown(got))
  worker_close(w)
end

--- A module that `modules` names is there without a require, also after it changes on disk, and a snippet's own local of
--- the name wins.
local function test_a_snippet_has_a_named_module_without_a_require()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  assert(Fs.mkdirs(dir .. "/lib"))
  local function holds(body: string)
    assert(Fs.write(dir .. "/lib/window.tl", "local record W\nend\nfunction W.count(): integer return " .. body .. " end\nreturn W\n"))
  end
  local function under(code: string, modules?: {string}): Worker.Answer
    return assert(worker_run(w, code, { cwd = dir, seconds = 60, modules = modules or { "cosmic", ".", "Window=lib.window" } }))
  end
  holds("1")
  -- The first snippet does not use the module: a later one still finds it.
  assert(value_text(under("return { n = #Shell.find(\".\")! }")) == "{\"n\":1}")
  local one = under("return { n = Window.count(), s = Json.quote(\"x\") ~= \"\" }")
  assert(one["ok"] == true and value_text(one) == "{\"n\":1,\"s\":true}", shown(one))
  holds("22")
  local changed = under("return { n = Window.count() }")
  assert(changed["ok"] == true and value_text(changed) == "{\"n\":22}", shown(changed))
  for _, code in ipairs({ "local Window = require(\"lib.window\")\nreturn { n = Window.count() }",
      "local Window = { count = function(): integer return 22 end }\nreturn { n = Window.count() }" }) do
    local own = under(code)
    assert(own["ok"] == true and value_text(own) == "{\"n\":22}", shown(own))
  end
  -- A refusal has the place of the snippet's own text.
  local wrong = Json.to_array(under("local n: string = Window.count()\nreturn n")["refused"])!
  assert(tostring(wrong[1]):find("run.tl:1:19:", 1, true) ~= nil, tostring(wrong[1]))
  -- Without the name, and with a fault in the module, the snippet is refused, but one that does not use it runs.
  assert(under("return { n = Window.count() }", { "cosmic", "." })["refused"] ~= nil)
  holds("\"x\"")
  local broken = under("return { n = Window.count() }")
  assert(shown(broken):find("lib/window.tl:3", 1, true) ~= nil, shown(broken))
  local apart = under("return { s = \"Window.count\" }")
  assert(apart["ok"] == true, shown(apart))
  local repair = under("Host.write(\"lib/window.tl\", \"-- Window.count\\nlocal record W\\nend\\nfunction W.count(): integer " ..
      "return 3 end\\nreturn W\\n\")")
  assert(repair["ok"] == true, shown(repair))
  assert(value_text(under("return { n = Window.count() }")) == "{\"n\":3}")
  worker_close(w)
end

--- `modules` holds a snippet to the code it names: with none, it requires no `cosmic.*` module and no module of the
--- tree, and `load` raises; Host stays.
local function test_a_snippet_loads_no_code_its_modules_do_not_name()
  local w = set_of_worker()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  assert(Fs.write(dir .. "/util.tl", "local record U\nend\nfunction U.one(): integer return 1 end\nreturn U\n"))
  local function under(modules: {string}, code: string): Worker.Answer
    return assert(worker_run(w, code, { cwd = dir, seconds = 60, modules = modules }))
  end
  local fs = under({}, "local Json = require(\"cosmic.json\")\nreturn { ok = Json.quote(\"x\") }\n")
  local refused = Json.to_array(fs["refused"])!
  assert(tostring(refused[1]):find("require(\"cosmic.json\"): a snippet here loads code only from Host, Fs, Shell", 1,
    true) ~= nil, shown(fs))
  -- Fs and Shell read files under any modules, with a require or without.
  local reads = under({}, "local Shell = require(\"cosmic.shell\")\nreturn { n = #Shell.lines(\"util.tl\")!, " ..
      "same = Fs.read(\"util.tl\")! ~= \"\" }\n")
  assert(reads["ok"] == true and value_text(reads) == "{\"n\":4,\"same\":true}", shown(reads))
  local tree = under({ "cosmic" }, "local U = require(\"util\")\nreturn { n = U.one() }\n")
  assert(tree["refused"] ~= nil, shown(tree))
  local loads = under({}, "local f = load(\"return 1\")\nreturn { f = f ~= nil }\n")
  assert(loads["ok"] == false and tostring(loads["error"]):find("load: this chunk loads no code", 1, true) ~= nil, shown(loads))
  local host = under({}, "return { here = Fs.read(\"util.tl\")! ~= \"\" }\n")
  assert(host["ok"] == true and value_text(host) == "{\"here\":true}", shown(host))
  local both = under({ "." }, "local U = require(\"util\")\nreturn { n = U.one() }\n")
  assert(both["ok"] == true and value_text(both) == "{\"n\":1}", shown(both))
  local missing = under({ "." }, "local M = require(\"util_test\")\nreturn { m = M ~= nil }\n")
  local gone = Json.to_array(missing["refused"])!
  assert(tostring(gone[1]):find("require(\"util_test\"): no module of that name: neither util_test.tl nor " ..
      "util_test/init.tl is in the working directory", 1, true) ~= nil, shown(missing))
  assert(tostring(gone[1]):find("cannot be read", 1, true) == nil, shown(missing))
  worker_close(w)
end
