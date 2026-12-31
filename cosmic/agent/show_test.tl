--- How the agent's events are shown: at a terminal, and as lines of JSON.

local Agent = require("cosmic.agent")
local Json = require("cosmic.json")
local Show = require("cosmic.agent.show")
local Time = require("cosmic.time")
local Test = require("cosmic.test")

Test.policy{}

--- What [`Show.text`] writes for `events`: the lines to its out, and to its err.
local function shown(events: {Agent.Event}): {string}, {string}
  local outs: mut {string} = {}
  local errs: mut {string} = {}
  local text = Show.text(function(line: string) outs[#outs + 1] = line end,
    function(line: string) errs[#errs + 1] = line end)
  for _, e in ipairs(events) do
    text(e)
  end
  return outs, errs
end

local EVENTS <const>: {Agent.Event} = {
  { kind = "text", text = "hi" },
  { kind = "tool", id = "t1", name = "read", input = { path = "a.tl", offset = 3 } },
  { kind = "result", id = "t1", name = "read", result = { text = "fine", is_error = false } },
  { kind = "result", id = "t1", name = "edit", result = { text = "no match\nfor this", is_error = true } },
  { kind = "message", message = { role = "user", content = "go" }, at = 0 },
}

local function test_text_shows_words_and_each_call()
  local outs, errs = shown(EVENTS)
  assert(#outs == 1 and outs[1] == "hi", outs[1])
  assert(#errs == 5, tostring(#errs))
  assert(errs[1] == "read a.tl, from line 3", errs[1])
  -- A failure shows in a fence named error; read's result, which is not run's or bash's, shows nothing.
  assert(table.concat(errs, "|", 2) == "```error|no match|for this|```", table.concat(errs, "|"))
  assert(Show.input({ command = "ls", path = "x" }) == "ls")
  assert(Show.input({ n = 1 }) == '{"n":1}', Show.input({ n = 1 }))
  assert(Show.brief(string.rep("x", 100)) == string.rep("x", 77) .. "...")
end

--- What the model or a program says cannot move the cursor, start an escape sequence or turn text around.
local function test_text_holds_no_control_or_bidi_character()
  local hostile = "a\27[2J\xC2\x9B2J\xE2\x80\xAE\xD8\x9Cb\tc"
  local outs, errs = shown({ { kind = "text", text = hostile },
    { kind = "result", id = "t1", name = "run", result = { text = hostile, is_error = false } } })
  assert(outs[1] == "a[2J2Jb\tc", outs[1])
  assert(errs[2] == "a[2J2Jb\tc", table.concat(errs, "|"))
  -- No character is left hidden in the bytes around one taken out.
  local nested, _ = shown({ { kind = "text", text = "\xE2\x80\xE2\x81\xA6\xAE \xC2\xC2\x9B\x9B" } })
  assert(utf8.len(nested[1]!) ~= nil and nested[1]!:find("\xE2\x80\xAE", 1, true) == nil and
      nested[1]!:find("\xC2\x9B", 1, true) == nil, nested[1])
end

local function test_json_writes_a_line_an_event_but_text()
  local lines: mut {string} = {}
  local json = Show.json(function(line: string) lines[#lines + 1] = line end)
  for _, e in ipairs(EVENTS) do
    json(e)
  end
  assert(#lines == 4, tostring(#lines))
  assert(lines[1] == '{"input":{"offset":3,"path":"a.tl"},"name":"read","type":"tool"}', lines[1])
  assert(lines[2] == '{"is_error":false,"name":"read","type":"result"}', lines[2])
  assert(lines[3] == '{"is_error":true,"name":"edit","type":"result"}', lines[3])
  assert(lines[4] == '{"at":"1970-01-01T00:00:00.000Z","message":{"content":"go","role":"user"},"type":"message"}', lines[4])
end

local function test_a_delta_is_a_json_line_and_not_shown_at_a_terminal()
  local lines: mut {string} = {}
  Show.json(function(line: string) lines[#lines + 1] = line end)({ kind = "delta", text = "hé \"x\"", index = 0 })
  assert(#lines == 1 and lines[1] == '{"index":0,"text":"hé \\"x\\"","type":"delta"}', lines[1])
  local outs, errs = shown({ { kind = "delta", text = "hi", index = 0 } })
  assert(#outs == 0 and #errs == 0)
end

local function test_a_json_request_says_whether_it_asked_for_a_summary()
  local lines: mut {string} = {}
  local json = Show.json(function(line: string) lines[#lines + 1] = line end)
  for _, summary in ipairs({ true, false }) do
    json({ kind = "request", request = { started = 0, ms = 1, model = "m", effort = "low", max_tokens = 9, betas = "",
      system = "", status = 200, headers = "{}", shape = "{}", summary = summary } })
  end
  assert(lines[1] == '{"request":{"model":"m","ms":1,"status":200,"summary":true},"type":"request"}', lines[1])
  assert(lines[2] == '{"request":{"model":"m","ms":1,"status":200},"type":"request"}', lines[2])
end

local function test_text_sends_words_on_the_way_to_err()
  local outs, errs = shown({ { kind = "text", text = "looking", calls = true }, { kind = "text", text = "done" } })
  assert(#outs == 1 and outs[1] == "done", outs[1])
  assert(#errs == 1 and errs[1] == "looking", errs[1])
end

--- What a snippet changed shows after what it printed: an edit as a diff, a write as its line count.
local function test_a_run_shows_the_files_its_snippet_changed()
  local _, errs = shown({ { kind = "result", id = "t1", name = "run", result = { text = "done", is_error = false,
    changes = { { path = "a.md", edits = { { old = "teh", new = "the" } } }, { path = "b.md", lines = 2 } } } } })
  local whole = table.concat(errs, "\n")
  assert(whole == "```output\ndone\n```\nedit a.md\n```diff\n@@\n-teh\n+the\n```\nwrite b.md (2 lines)", whole)
  -- A snippet that raised shows its error, then what it changed, and a count of the changes the answer had no room for.
  local _, failed = shown({ { kind = "result", id = "t1", name = "run", result = { text = "boom", is_error = true,
    changes = { { path = "c.md", lines = 1 }, { path = "", more = 3 } } } } })
  local told = table.concat(failed, "\n")
  assert(told == "```error\nboom\n```\nwrite c.md (1 line)\n... 3 more changes not shown", told)
end

local function test_call_shows_code_commands_and_edits()
  local function joined(name: string, input: {string: Json.Value}): string
    return table.concat(Show.call(name, input), "|")
  end
  assert(joined("run", { code = "local a = 1\nprint(a)\n" }) == "```teal|local a = 1|print(a)|```")
  -- A layout shows run's code as it lays it out, and one that returns nil shows it as written.
  local function upper(code: string): string? return code:upper() end
  local function none(_: string): string? return nil end
  assert(table.concat(Show.call("run", { code = "print(a)" }, upper), "|") == "```teal|PRINT(A)|```")
  assert(table.concat(Show.call("run", { code = "print(a)" }, none), "|") == "```teal|print(a)|```")
  assert(joined("run", { code = "print(a)", title = " Print\n```a " }) == "Print '''a|```teal|print(a)|```")
  assert(joined("run", { code = "print(a)", title = "~~~~ a" }) == "~ a|```teal|print(a)|```")
  assert(joined("run", { code = "print(a)", title = " " }) == "```teal|print(a)|```")
  assert(joined("bash", { command = "git status\ngit diff" }) == "```console|$ git status|git diff|```")
  assert(joined("write", { path = "a.md", content = "a\nb\n" }) == "write a.md (2 lines)")
  local edit = joined("edit", { path = "R.md", edits = {
    { oldText = "a\nb\nc", newText = "a\nB\nc" }, { oldText = "x", newText = "y\nz" } } })
  assert(edit == "edit R.md|```diff|@@| a|-b|+B| c|@@|-x|+y|+z|```", edit)
  -- The shapes the edit tool takes: a JSON string of the list, one object, and the fields at the top.
  local shapes: {{string: Json.Value}} = { { path = "R.md", edits = '[{"oldText":"a","newText":"b"}]' },
    { path = "R.md", edits = { oldText = "a", newText = "b" } }, { path = "R.md", oldText = "a", newText = "b" } }
  for _, shape in ipairs(shapes) do
    local one = joined("edit", shape)
    assert(one == "edit R.md|```diff|@@|-a|+b|```", one)
  end
  -- An offset with no integer shows no line, and raises nothing.
  assert(joined("read", { path = "a", offset = 1e300 }) == "read a")
  local long: mut {string} = {}
  for i = 1, 20 do
    long[#long + 1] = "print(" .. tostring(i) .. ")"
  end
  local cut = Show.call("run", { code = table.concat(long, "\n") })
  assert(#cut == 15 and cut[14] == "... 8 more lines" and cut[15] == "```", cut[14])
  -- A failure's first line is cut as the others are.
  local _, errs = shown({ { kind = "result", id = "t1", name = "run", result = { text = string.rep("x", 5000), is_error = true } } })
  local first = assert(errs[2])
  assert(#errs == 3 and #first == 120, tostring(#first))
  -- What run or bash said shows below the call, its first lines in a fence named output.
  local said: mut {string} = {}
  for i = 1, 9 do
    said[#said + 1] = tostring(i)
  end
  local _, outs = shown({ { kind = "result", id = "t1", name = "run", result = { text = table.concat(said, "\n"), is_error = false } } })
  assert(table.concat(outs, "|") == "```output|1|2|3|4|5|6|... 3 more lines|```", table.concat(outs, "|"))
end

local function test_a_fence_outlasts_the_backticks_it_holds()
  local _, errs = shown({ { kind = "result", id = "t1", name = "bash", result = { text = "```\nhi\n````", is_error = false } } })
  local joined = table.concat(errs, "|")
  assert(joined == "`````output|```|hi|````|`````", joined)
  -- What a program says reaches the terminal with no control bytes but tab.
  local _, plain = shown({ { kind = "result", id = "t1", name = "run",
    result = { text = "\27[31mred\27[0m\r\nover\27]52;c;aGk=\7\tend", is_error = false } } })
  joined = table.concat(plain, "|")
  assert(joined == "```output|[31mred[0m|over]52;c;aGk=\tend|```", joined)
  -- The model's words, and a path a call names, lose them too; an output of no lines shows no fence.
  local outs, errs2 = shown({ { kind = "text", text = "a\27[2Jb\nc" },
    { kind = "tool", id = "t1", name = "read", input = { path = "x\27[2J" } },
    { kind = "result", id = "t1", name = "run", result = { text = "", is_error = false } } })
  assert(#outs == 1 and outs[1] == "a[2Jb\nc", outs[1])
  assert(#errs2 == 1 and errs2[1] == "read x[2J", table.concat(errs2, "|"))
end

local function test_diff_keeps_one_line_of_context()
  local d = table.concat(Show.diff("1\n2\n3\n4\n5", "1\n2\nthree\n4\n5"), "|")
  assert(d == " 2|-3|+three| 4", d)
  assert(table.concat(Show.diff("", "new"), "|") == "+new")
  assert(table.concat(Show.diff("old\n", ""), "|") == "-old")
end

local function test_diff_ignores_one_final_newline()
  assert(#Show.diff("a", "a\n") == 0 and #Show.diff("x\ny", "x\ny\n") == 0)
end

local function test_diff_tells_far_changes_apart()
  local far = table.concat(Show.diff("1\n2\n3\n4\n5\n6\n7\n8\n", "1\nb\n3\n4\n5\n6\n7\nh\n"), "|")
  assert(far == " 1|-2|+b| 3|@@| 7|-8|+h", far)
end

--- [`Show.transcript`] over what [`Show.records`] makes of each message.
local function transcript(out: function(text: string), options?: Show.TranscriptOptions): function(message: Json.Value, at?: integer)
  local session, write = Show.records(), Show.transcript(out, options)
  return function(message: Json.Value, at?: integer)
    for _, one in ipairs(session.read(message, at)) do
      write(one)
    end
  end
end

--- What the messages of a session become: who, when, the model that asked for a call, and all of a long output.
local function test_records_of_a_session()
  local session = Show.records()
  local came: mut {Show.Record} = {}
  local long = ("x\n"):rep(100) .. "y"
  local function add(message: Json.Value, model?: string)
    for _, one in ipairs(session.read(message, 0, model)) do
      table.insert(came, one)
    end
  end
  add({ role = "user", content = "hi\n" })
  add({ role = "assistant", content = { { type = "text", text = "> a" },
    { type = "tool_use", id = "a", name = "run", input = { code = "print(1)", title = "Count" } } } }, "m")
  add({ role = "user", content = { { type = "tool_result", tool_use_id = "a", content = long, is_error = true } } })
  local user, agent, call = assert(came[1]), assert(came[2]), assert(came[3])
  assert(#came == 3 and user.kind == "user" and user.text == "hi" and user.at == 0 and user.model == nil)
  assert(agent.kind == "agent" and agent.text == "> a" and agent.model == "m")
  assert(call.kind == "call" and call.tool == "run" and call.title == "Count" and call.code == "print(1)" and call.failed == true and
      call.text == long and call.model == "m")
end

--- An object that [`Show.message`] gave, as a file of the session has it, is read as the message is.
local function test_an_event_is_read_as_its_message()
  local session = Show.records()
  local came = session.event(Show.message({ role = "user", content = "hi" }, 5000000000, "m"))
  assert(#came == 1 and came[1]!.kind == "user" and came[1]!.text == "hi" and came[1]!.at == 5000000000)
  came = session.event(Show.message({ role = "assistant", content = { { type = "clear" } } }, 6000000000))
  assert(#came == 1 and came[1]!.kind == "clear" and came[1]!.at == 6000000000)
  assert(#session.event({ type = "delta", text = "hi" }) == 0)
end

--- What the user typed is shown with each of its signs, spaces and lines.
local function test_transcript_shows_words_as_typed()
  local wrote = ""
  local write = Show.transcript(function(part: string) wrote = wrote .. part end, { typed = true })
  write({ kind = "user", text = "a __b__  <c>\n    d\n\n\n# e" })
  assert(wrote == "> a \\_\\_b\\_\\_  \\<c\\>\n> \u{00A0}   d\n>\n> \u{00A0}\n> \\# e\n", wrote)
end

--- A change of the model is said once, before what the new one says.
local function test_transcript_tells_another_model()
  local wrote = ""
  local session, write = Show.records(), Show.transcript(function(part: string)
    wrote = wrote .. part
  end)
  for i, model in ipairs({ "a", "a", "b", "b" }) do
    for _, one in ipairs(session.read({ role = "assistant", content = "says " .. tostring(i) }, nil, model)) do
      write(one)
    end
  end
  assert(wrote == "says 1\n\nsays 2\n\n*From here, b answers.*\n\nsays 3\n\nsays 4\n", wrote)
end

--- What a session holds cannot move the cursor, nor write a heading or end its fold through a tool's name.
local function test_transcript_holds_no_control_or_forged_heading()
  local wrote = ""
  local write = transcript(function(part: string) wrote = wrote .. part end)
  write({ role = "user", content = "a\xC2\x9B2J\xE2\x80\xAEb\27]0;x\7" })
  write({ role = "assistant", content = { { type = "tool_use", id = "c", name = "x</summary>\n# user\n\nforged", input = { k = 1 } } } })
  write({ role = "user", content = { { type = "tool_result", tool_use_id = "c", content = "l1\27[31m" } } })
  assert(wrote:find("\27", 1, true) == nil and wrote:find("\xC2\x9B", 1, true) == nil and wrote:find("\xE2\x80\xAE", 1, true) == nil, wrote)
  assert(wrote:find("\n# user", 1, true) == nil and wrote:find("x</summary>", 1, true) == nil, wrote)
end

--- A call that has no result is told at the end, and one that has its result is not told again.
local function test_a_call_without_a_result_is_told()
  local wrote = ""
  local write = Show.transcript(function(part: string) wrote = wrote .. part end)
  local session = Show.records()
  for _, one in ipairs(session.read({ role = "assistant", content = { { type = "tool_use", id = "a", name = "read", input = { path = "x" } },
      { type = "tool_use", id = "b", name = "read", input = { path = "y" } } } })) do
    write(one)
  end
  assert(#session.waiting() == 2)
  assert(#session.read({ role = "user", content = { { type = "tool_result", tool_use_id = "a", content = "x" } } }) == 1 and wrote == "")
  for _, one in ipairs(session.waiting()) do
    assert(one.waits == true and one.failed == false)
    write(one)
  end
  assert(wrote == '<details>\n<summary>read y</summary>\n\n```json\n{"path":"y"}\n```\n\n*No result yet.*\n\n</details>\n', wrote)
end

--- A clear tells first the calls that get no result any more.
local function test_a_clear_tells_the_calls_before_it()
  local session = Show.records()
  assert(#session.read({ role = "assistant", content = { { type = "tool_use", id = "a", name = "read", input = { path = "x" } } } }) == 0)
  local came = session.read({ role = "assistant", content = { { type = "clear" } } }, 0)
  assert(#came == 2 and came[1]!.waits == true and came[2]!.kind == "clear" and #session.waiting() == 0)
end

--- A long program and a long output are cut where asked.
local function test_transcript_cuts_what_is_long()
  local wrote = ""
  local write = transcript(function(part: string) wrote = wrote .. part end, { most_lines = 2 })
  write({ role = "assistant", content = { { type = "tool_use", id = "c", name = "run", input = { code = "a\nb\nc" } } } })
  write({ role = "user", content = { { type = "tool_result", tool_use_id = "c", content = "l1\nl2\nl3\nl4" } } })
  assert(wrote:find("a\nb\n... (1 more)\n", 1, true) ~= nil and wrote:find("l1\nl2\n... (2 more)\n", 1, true) ~= nil, wrote)
end

--- A transcript has the user's words as a quote, the agent's plain, and each call with its result folded, written as it comes.
local function test_transcript_folds_what_the_agent_did()
  local wrote: mut {string} = {}
  local write = transcript(function(text: string) table.insert(wrote, text) end)
  write({ role = "user", content = "count\n\n```\nall" })
  assert(table.concat(wrote) == "> count\n>\n> ```\n> all\n", table.concat(wrote))
  write({ role = "assistant", content = { { type = "text", text = "I look.\n ```sh\nls\n```\n```\nopen" },
    { type = "tool_use", id = "a", name = "run", input = { code = "print(1)", title = "Count  <b> &\nfiles" } } } })
  write({ role = "user", content = { { type = "tool_result", tool_use_id = "a", content = "</details>\n```" } } })
  write({ role = "assistant", content = { { type = "thinking", thinking = "a\n</details>" },
    { type = "tool_use", id = "b", name = "read", input = { path = "x" } } } })
  write({ role = "user", content = { { type = "tool_result", tool_use_id = "b", content = "bad", is_error = true } } })
  write({ role = "assistant", content = { { type = "text", text = "- ```\n  x\n  ```\n\n~~~\n```\n~~~\n\nOne." } } })
  local text = table.concat(wrote)
  assert(text == "> count\n>\n> ```\n> all\n\nI look.\n ```sh\nls\n```\n```\nopen\n```\n\n<details>\n<summary>Count &lt;b&gt; &amp; files</summary>\n\n" ..
      "```teal\nprint(1)\n```\n\n````output\n</details>\n```\n````\n\n</details>\n\n<details>\n<summary>Thought</summary>\n\n> a\n> </details>\n\n</details>\n\n" ..
      "<details>\n<summary>read x</summary>\n\n```json\n{\"path\":\"x\"}\n```\n\n```error\nbad\n```\n\n</details>\n\n" ..
      "- ```\n  x\n  ```\n\n~~~\n```\n~~~\n\nOne.\n", text)
end

--- A divider stands at the start, at a new day of the zone and after an hour, and not where nothing is written.
local function test_transcript_divides_the_days_and_the_pauses()
  local wrote = ""
  local write = transcript(function(part: string) wrote = wrote .. part end, { zone = assert(Time.zone("America/Los_Angeles")) })
  local function at(text: string): integer return assert(Time.parse_rfc3339(text)) end
  write({ role = "user", content = "old" })
  write({ role = "user", content = "a" }, at("2026-12-25T23:58:00.5-08:00"))
  write({ role = "assistant", content = "b" }, at("2026-12-25T23:59:59-08:00"))
  write({ role = "user", content = "c" }, at("2026-12-26T00:00:01-08:00"))
  write({ role = "assistant", content = Json.array() }, at("2026-12-26T00:59:00-08:00"))
  write({ role = "user", content = "d" }, at("2026-12-26T01:00:01-08:00"))
  assert(wrote == "> old\n\n---\n\n*2026-12-25T23:58:00-08:00*\n\n> a\n\nb\n\n---\n\n*2026-12-26T00:00:01-08:00*\n\n> c\n\n" ..
      "---\n\n*2026-12-26T01:00:01-08:00*\n\n> d\n", wrote)
  wrote = ""
  transcript(function(part: string) wrote = wrote .. part end)({ role = "user", content = "a" }, 0)
  assert(wrote == "*1970-01-01T00:00:00+00:00*\n\n> a\n", wrote)
end

--- One level of quote is the user's: the agent's own quotes get one more, and its code none.
local function test_transcript_keeps_the_agents_quotes_apart()
  for text, want in pairs({
      ["> a\nb\n> > c"] = "> > a\nb\n> > > c",
      ["  >a"] = "> >a",
      ["> ```\n> x"] = "> > ```\n> > x",
      ["```\n> a\n```\n> b"] = "```\n> a\n```\n> > b",
      ["- ```\n  > a\n  ```\n > b"] = "- ```\n  > a\n  ```\n> > b",
      ["1. x\n\n   > a\n> b"] = "1. x\n\n   > a\n> > b",
      ["x\n\n    > a"] = "x\n\n    > a",
      ["1. x\n  ```sh\n> a\n  ```\n\ny"] = "1. x\n  ```sh\n> a\n  ```\n\ny",
      ["10. x\n  ```sh\n# h"] = "10. x\n  ```sh\n# h\n```",
      ["* * *\n\n  > a"] = "* * *\n\n> > a",
      ["-\n  ```"] = "-\n  ```",
      ["-\ta\n  ```"] = "-\ta\n  ```\n```",
      ["a\n2. b\n   > c"] = "a\n2. b\n> > c",
      ["a\n-\n  > c"] = "a\n-\n> > c",
      ["a\n2. b\n   ```\n   c"] = "a\n2. b\n   ```\n   c\n```",
      ["a\n1. b\n   > c"] = "a\n1. b\n   > c",
      ["> a\n2. b\n   ```"] = "> > a\n2. b\n   ```",
      ["_ _ _\n2. b\n   ```"] = "_ _ _\n2. b\n   ```",
      ["    a\n-\n   ```"] = "    a\n-\n   ```",
      ["===\n2. b\n   > c"] = "===\n2. b\n> > c",
      ["-\n\n  > c"] = "-\n\n> > c",
      ["# a\n2. b\n   > c"] = "# a\n2. b\n   > c",
      ["- a\n2. b\n   > c"] = "- a\n2. b\n   > c",
      ["**a** b\n> c"] = "**a** b\n> > c",
  }) do
    local wrote = ""
    local write = transcript(function(part: string) wrote = wrote .. part end)
    write({ role = "assistant", content = { { type = "text", text = "x\n\n" .. text } } })
    assert(wrote == "x\n\n" .. want .. "\n", wrote)
  end
  -- The user's first line may be code; and the budget's notes, which the harness adds, are not the user's words.
  local wrote = ""
  local write = transcript(function(part: string) wrote = wrote .. part end)
  write({ role = "user", content = { { type = "text", text = "\n    a\n    b\n" }, { type = "text", text = "This turn's budget: 5 requests. The turn ends when the first of these is spent, so plan to finish within it." } } })
  assert(wrote == ">     a\n>     b\n", wrote)
end
