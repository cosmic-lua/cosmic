--- [`summarize.tl`] over transcripts built here: what each line of
--- its report counts, and what it skips.
local Json = require("cosmic.json")
local Summarize = require("eval.summarize")

local arena <const> = "/work/arena"
local repo <const> = "/src/cosmic"

local function call(id: string, name: string, input: {string: Json.Value}): string
  return (assert(Json.encode({ type = "assistant", message = { content = {
    { type = "text", text = "thinking" },
    { type = "tool_use", id = id, name = name, input = input },
  } } })))
end

local function answer(id: string, content: Json.Value, is_error?: boolean): string
  return (assert(Json.encode({ type = "user", message = { content = {
    { type = "tool_result", tool_use_id = id, content = content,
      is_error = is_error == true },
  } } })))
end

local function lines(list: {string}): string
  return table.concat(list, "\n") .. "\n"
end

local function test_the_first_lines_count_the_run()
  local text = lines({
    call("1", "Bash", { command = "cosmic docs Fs.nope" }),
    answer("1", "docs: FAIL\nNo exact symbol match", true),
    call("2", "Bash", { command = "cosmic test" }),
    answer("2", { { type = "text", text = "build: ok" }, { type = "text", text = "test: PASS" } }),
    call("3", "Bash", { command = "cosmic test" }),
    answer("3", "test: PASS"),
    (assert(Json.encode({ type = "result", num_turns = 7, duration_ms = 90000,
      total_cost_usd = 0.125 }))),
  })
  assert(Summarize.report(text, repo) == lines({
    "turns=7 tools=3 minutes=1.5 cost=$0.12",
    "failed_calls=1 docs_misses=2 first_green_test_call=2 journal_writes=0",
  }))
end

--- A docs miss as the tool summarizes it counts, as an older tool's
--- `docs: FAIL` does.
local function test_a_docs_miss_summary_counts()
  local text = lines({
    call("1", "Bash", { command = "cosmic docs Fs.nope" }),
    answer("1", "docs: nothing named or documented as 'Fs.nope', 9 ms", true),
  })
  local report = Summarize.report(text, repo)
  assert(report:find("docs_misses=1 ", 1, true), report)
end

--- A tool_use line whose `input` is written as `raw` JSON text.
local function raw_call(id: string, name: string, raw: string): string
  return '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"' .. id ..
    '","name":"' .. name .. '","input":' .. raw .. '}]}}'
end

local function test_an_input_that_is_no_object_is_reported_not_read_as_nothing()
  local text = lines({
    raw_call("1", "Read", '"/src/cosmic/secret.tl"'),
    raw_call("2", "Bash", '["cat","/src/cosmic/x"]'),
    raw_call("3", "Read", "null"),
    raw_call("4", "Read", '{"file_path":"/mnt/skills/y"}'),
  })
  local report = Summarize.report(text, repo)
  assert(report:find("tools=4", 1, true), report)
  for _, want in ipairs({
      'input-not-an-object: call 1 (Read) input is not an object: "/src/cosmic/secret.tl"',
      'input-not-an-object: call 2 (Bash) input is not an object: ["cat","/src/cosmic/x"]',
      "input-not-an-object: call 3 (Read) input is not an object: null",
  }) do
    assert(report:find(want, 1, true), want .. "\n" .. report)
  end
  assert(not report:find("call 4 (Read) input is not", 1, true), report)
  assert(report:find("CONTAMINATION: a tool call named /mnt/skills", 1, true), "an object input is still read: " .. report)
end

local function test_a_run_without_a_result_says_it_may_have_timed_out()
  local text = lines({ call("1", "Bash", { command = "true" }), "not json", "3", "" })
  assert(Summarize.report(text, repo) == lines({
    "turns=null tools=1 minutes=null cost=null (no result event: timed out?)",
    "failed_calls=0 docs_misses=0 first_green_test_call=null journal_writes=0",
  }))
end

local function test_a_journal_write_is_a_write_an_edit_or_a_shell_redirection()
  local text = lines({
    call("1", "Write", { file_path = arena .. "/project/JOURNAL.md", content = "x" }),
    call("2", "Edit", { file_path = "JOURNAL.md" }),
    call("3", "Bash", { command = "echo x >> JOURNAL.md" }),
    call("4", "Bash", { command = "echo x | tee -a notes/JOURNAL.md" }),
    call("5", "Bash", { command = "cat JOURNAL.md" }),
    call("6", "Read", { file_path = "JOURNAL.md" }),
  })
  local report = Summarize.report(text, repo)
  assert(report:find("journal_writes=4", 1, true), report)
end

local function test_only_a_cosmic_test_run_is_green()
  local function green(command: string, output: string): string?
    local report = Summarize.report(
      call("1", "Bash", { command = command }) .. "\n" .. answer("1", output) .. "\n", repo)
    return report:match("first_green_test_call=(%w+)")
  end
  local pass <const> = "build: ok\ntest: PASS (3 ran)"
  assert(green("cosmic test", pass) == "1")
  assert(green("cd p && timeout 30 bin/cosmic test 2>&1 | tail -5", pass) == "1")
  -- Documentation that prints the line is no run.
  assert(green("cosmic docs doc.guides.project", "see\ntest: PASS (n ran)") == "null")
  assert(green("cosmic help test", pass) == "null")
  assert(green("cosmic testing", pass) == "null")
  assert(green("cosmic  test", pass) == "1")
  -- Nor is a result that mentions it in a line of its own prose.
  assert(green("cosmic test", "the last test: PASS was earlier\ntest: FAIL") == "null")
  assert(green("cosmic test", "test: FAIL") == "null")
  assert(green("(cd p && cosmic test)", pass) == "1")
  assert(green("out=$(cosmic test)", pass) == "1")
  assert(green("sh -c 'cd p && cosmic test'", pass) == "1")
  assert(green("cosmic test | grep -v x | tail -3", pass) == "1")
  -- A command that prints the line itself, or a call that failed, is no run.
  assert(green("cosmic test && echo PASS", pass) == "1")
  assert(green("cosmic test; cat <<EOF\ntest: PASS\nEOF", "test: PASS") == "null")
  assert(green("cosmic test; python3 -c 'print(\"test: PASS\")'", "test: PASS") == "null")
  assert(green("cosmic test; echo 'test: PASS'", "test: PASS") == "null")
  assert(green("cosmic test || echo test: PASS", "test: PASS") == "null")
  assert(green("cosmic test; printf 'test: PASS\\n'", "test: PASS") == "null")
  -- The summary as the tool says it; the PASS line above is an older tool's.
  local passed <const> = "build: ok\ntest: 3 tests passed in 1 module; 3 ran, 0 stood, 9 ms"
  assert(green("cosmic test", passed) == "1")
  assert(green("cosmic test", "test: 1 of 3 tests failed, 0 infrastructure errors, 9 ms") == "null")
  assert(green("cosmic test; echo 'test: 3 tests passed in 1 module'", passed) == "null")
  local failed = Summarize.report(call("1", "Bash", { command = "cosmic test" }) .. "\n" ..
      answer("1", pass, true) .. "\n", repo)
  assert(failed:find("first_green_test_call=null", 1, true), failed)
end

local function test_a_call_that_names_what_is_off_limits_is_contamination()
  local function marks(name: string, input: {string: Json.Value}): string
    local found: mut {string} = {}
    for mark in Summarize.report(call("1", name, input) .. "\n", repo):gmatch("CONTAMINATION: a tool call named ([^\n]+)") do
      found[#found + 1] = mark
    end
    return table.concat(found, " ")
  end
  assert(marks("Read", { file_path = repo .. "/README.md" }) == repo)
  assert(marks("Bash", { command = "cd " .. repo }) == repo)
  -- A directory beside the checkout is not the checkout, and one named after it still is.
  assert(marks("Bash", { command = "cd " .. repo .. "-evals/x" }) == "")
  assert(marks("Bash", { command = "cp " .. repo .. "-evals/x " .. repo .. "/y" }) == repo)
  assert(marks("Bash", { command = "ls ~/.claude/skills" }) == ".claude")
  assert(marks("Bash", { command = "cat ../../CLAUDE.md /srv/AGENTS.md" }) == "AGENTS.md CLAUDE.md")
  assert(marks("Glob", { pattern = "/mnt/skills/**" }) == "/mnt/skills")
  assert(marks("Grep", { pattern = "x", path = "/etc/claude-code" }) == "/etc/claude-code")
  -- What a call writes counts as what it reads does: it is a lead, and a person checks it.
  assert(marks("Write", { file_path = "x", content = "see ~/.claude/plugins" }) == ".claude")
  assert(marks("Bash", { command = "cat " .. arena .. "/project/x /tmp/y ../z" }) == "")
end

local function test_a_lone_surrogate_does_not_lose_the_line()
  -- Claude Code cuts a tool's output in the middle of an emoji.
  local text = lines({
    call("1", "Bash", { command = "cosmic test" }),
    '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"1",' ..
      '"content":"test: PASS \\ud83d","is_error":false}]}}',
  })
  local report = Summarize.report(text, repo)
  assert(report:find("failed_calls=0 docs_misses=0 first_green_test_call=1", 1, true), report)
end

local function test_a_line_python_reads_is_read()
  local deep = string.rep("[", 70) .. string.rep("]", 70)
  local text = table.concat({
    '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"1","name":"Bash",' ..
      '"input":{"command":"ls /deep","x":' .. deep .. '}}]}}',
    call("2", "Bash", { command = "ls /mnt/skills" }),
  }, "\r") .. "\r"
  local report = Summarize.report(text, repo)
  assert(report:find("tools=2", 1, true), report)
  assert(report:find("CONTAMINATION: a tool call named /mnt/skills", 1, true), report)
end

local function test_is_error_counts_as_python_would()
  local text = lines({
    call("1", "Bash", { command = "a" }), answer("1", "x", false),
    call("2", "Bash", { command = "b" }),
    '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"2","content":"x","is_error":0}]}}',
    call("3", "Bash", { command = "c" }),
    '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"3","content":"x","is_error":"yes"}]}}',
  })
  local report = Summarize.report(text, repo)
  assert(report:find("failed_calls=1 ", 1, true), report)
end

local function test_a_result_without_turns_says_null()
  local report = Summarize.report('{"type":"result"}\n', repo)
  assert(report:find("^turns=null tools=0 minutes=0.0 cost=%$0.00\n"), report)
end
