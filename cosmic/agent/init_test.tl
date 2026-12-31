--- The agent loop against a stand-in Messages API: the requests it
--- sends, why it stops, what it keeps of each request, and a turn left
--- unfinished taken up again.

local Agent = require("cosmic.agent")
local Models = require("cosmic.agent.models")
local agent_fixture = require("internal.build.agent_fixture")
local Attachment = require("cosmic.agent.attachment")
local Auth = require("cosmic.agent.auth")
local Clock = require("cosmic.clock")
local Compaction = require("cosmic.agent.compaction")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Sandbox = require("cosmic.sandbox")
local Sessions = require("cosmic.agent.sessions")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Tools = require("cosmic.agent.tools")
local Codec = require("cosmic.codec")
local sys = require("cosmic.sys")

Test.policy{ env = { "TMPDIR" }, grants = { { path = "/bin/sh", letters = "r" } } }

local keyed = agent_fixture.keyed
local scratch = agent_fixture.scratch
-- How often a turn is started again.
local RESTARTS <const> = 5

local function api(replies: {Json.Value}): Api, Agent.Send
  local a = agent_fixture.api(replies)
  return a, a.send
end
local said_whole = agent_fixture.said_whole
local sent = agent_fixture.sent
local said = agent_fixture.said
local header = agent_fixture.header
local text_reply = agent_fixture.text_reply
local say_call = agent_fixture.say_call
local function kept(replies: {Json.Value}, messages?: {Json.Value}, model?: string): Agent.Session, Api,
                    Sqlite.Handle
  local k = agent_fixture.kept(replies, messages, model)
  return k.session, k.api, k.db
end
local type Api = agent_fixture.Api

local function test_the_loop_runs_tools_until_the_turn_ends()
  local dir = scratch()
  local a, send = api({
    { content = {
      { type = "thinking", thinking = "", signature = "sig" },
      { type = "text", text = "writing" },
      say_call("t1", "made"),
    }, stop_reason = "tool_use" },
    text_reply("done"),
  })
  local s = Agent.new({ model = Models.id("opus"), effort = "high", sign = keyed("k"), base_url = "https://api.test",
    system = "sys", cwd = dir, send = send })
  -- The default tools, and one of the test's own that answers with no worker.
  local tools: mut {Tools.Tool} = {}
  for _, t in ipairs(s.tools) do
    tools[#tools + 1] = t
  end
  tools[#tools + 1] = agent_fixture.SAY
  s.tools = tools
  local seen = agent_fixture.events()
  s.on = seen.on
  local ok, why = s:prompt("make out.txt")
  assert(ok, why)
  assert(#a.sent == 2 and seen.texts[1] == "writing" and seen.texts[2] == "done" and seen.tools[1] == "say")
  local first = sent(a, 1)
  assert(first["model"] == "claude-opus-5-6" and first["fallbacks"] == "default")
  -- The system prompt is a block with a cache mark of its own, and the working directory a block after it.
  local whole = assert(Json.encode(first))
  assert(whole:find('"system":[{"cache_control":{"type":"ephemeral"},"text":"sys","type":"text"},{"text":"<cwd>\\n' ..
      dir .. '\\n</cwd>","type":"text"}]', 1, true) ~= nil, whole)
  assert(whole:find('"content":"make out.txt"', 1, true) ~= nil, whole)
  -- The one tool offered by default is run, whose snippets run no program: no Host.bash.
  local offered, _ = Json.to_array(first["tools"])
  assert(offered ~= nil and #offered == 2 and not assert(Json.encode(offered)):find('Host.bash', 1, true))
  assert(assert(Json.encode(offered)):find('"name":"run"', 1, true) ~= nil)
  local h = header(a, 1)
  assert(h["x-api-key"] == "k" and h["anthropic-version"] == "2026-10-21", h["x-api-key"])
  assert(h["anthropic-beta"] == "server-side-fallback-2026-07-01,cache-diagnosis-2026-04-07,compact-2026-09-04", h["anthropic-beta"])
  -- The first names no reply for its cache diagnosis; the server is not to compact on its own.
  local whole_first = assert(Json.encode(first))
  assert(said_whole(a, 1):find('"diagnostics":{"previous_message_id":null}', 1, true) ~= nil, whole_first)
  assert(first["context_management"] == nil and first["compaction"] == nil)
  -- The second request carries the reply as it came, and the result.
  local text = said(a, 2)
  assert(text:find('"signature":"sig"', 1, true) ~= nil, text)
  assert(text:find('"tool_result"', 1, true) ~= nil and text:find('"tool_use_id":"t1"', 1, true) ~= nil and
      text:find('"content":"made"', 1, true) ~= nil, text)
  assert(#s.messages == 4)
  -- A chat goes on from where it was.
  local b, send2 = api({ text_reply("again") })
  s.send = send2
  assert(s:prompt("more"))
  local again, _ = Json.to_array(sent(b, 1)["messages"])
  assert(again ~= nil and #again == 5)
end

--- A tool result that holds an answer (a snippet's Host.reply) ends the turn with it as the model's reply: no
--- request asks the model for one, and the next turn reads it as the model's.
local function test_an_answer_from_a_tool_ends_the_turn()
  local a, send = api({ { content = { say_call("t1", "made") }, stop_reason = "tool_use" }, text_reply("again") })
  local s = Agent.new({ model = Models.id("haiku"), sign = keyed("k"), base_url = "https://api.test", system = "sys",
    cwd = scratch(), send = send })
  s.tools = { {
    name = "say", snippet = "Say a text", guidelines = {}, description = "Answers its text.",
    schema = { type = "object", properties = { text = { type = "string" } } },
    run = function(_: Tools.Object, _: Tools.Context): Tools.Result
      return { text = "(no output)", is_error = false, answer = "12 files" }
    end,
  } }
  local seen = agent_fixture.events()
  s.on = seen.on
  local ok, why = s:prompt("how many files?")
  assert(ok, why)
  assert(#a.sent == 1 and seen.texts[1] == "12 files", tostring(#a.sent))
  assert(#s.messages == 4, tostring(#s.messages))
  local last = assert(Json.encode(s.messages[4]))
  assert(last == '{"content":[{"text":"12 files","type":"text"}],"role":"assistant"}', last)
  assert(s:prompt("more"))
  assert(#a.sent == 2)
end

--- The images of a tool's result go to the model after its text, and stay with the session.
local function test_the_images_of_a_result_go_to_the_model()
  local a, send = api({ { content = { say_call("t1", "look") }, stop_reason = "tool_use" }, text_reply("a dot") })
  local s = Agent.new({ model = Models.id("haiku"), sign = keyed("k"), base_url = "https://api.test", system = "sys",
    cwd = scratch(), send = send })
  local full, blind: string?, string? = "", ""
  s.tools = { {
    name = "say", snippet = "Say a text", guidelines = {}, description = "Answers its text.",
    schema = { type = "object", properties = { text = { type = "string" } } },
    run = function(_: Tools.Object, context: Tools.Context): Tools.Result
      local unseen = assert(context.unseen)
      local dot: Attachment.Item = { kind = "image", media_type = "image/png", data = "dot" }
      full = unseen({ dot, { kind = "image", media_type = "image/png", data = string.rep("x", Attachment.SESSION_MAX) } })
      s.no_images = true
      blind = unseen({ dot })
      return { text = "seen", is_error = false, images = { dot } }
    end,
  } }
  assert(s:prompt("look"))
  local result = assert(Json.encode(s.messages[3]!))
  assert(result == '{"content":[{"content":[{"text":"seen","type":"text"},{"source":{"data":"ZG90","media_type":"image/png",' ..
      '"type":"base64"},"type":"image"}],"is_error":false,"tool_use_id":"t1","type":"tool_result"}],"role":"user"}', result)
  assert(#a.sent == 2 and full ~= nil and full!:find("a session keeps at most", 1, true) ~= nil, full)
  assert(blind ~= nil and blind!:find("takes no images", 1, true) ~= nil, blind)
end

--- The API takes text alone in a result that failed: the images that it showed stand after it.
local function test_the_images_of_a_failed_result_stand_beside_it()
  local a, send = api({ { content = { say_call("t1", "look") }, stop_reason = "tool_use" }, text_reply("a dot") })
  local s = Agent.new({ model = Models.id("haiku"), sign = keyed("k"), base_url = "https://api.test", system = "sys",
    cwd = scratch(), send = send })
  s.tools = { {
    name = "say", snippet = "Say a text", guidelines = {}, description = "Answers its text.",
    schema = { type = "object", properties = { text = { type = "string" } } },
    run = function(_: Tools.Object, _: Tools.Context): Tools.Result
      return { text = "late", is_error = true, images = { { kind = "image", media_type = "image/png", data = "dot" } } }
    end,
  } }
  assert(s:prompt("look"))
  local result = assert(Json.encode(s.messages[3]!))
  assert(result == '{"content":[{"content":"late","is_error":true,"tool_use_id":"t1","type":"tool_result"},' ..
      '{"source":{"data":"ZG90","media_type":"image/png","type":"base64"},"type":"image"}],"role":"user"}', result)
  assert(#a.sent == 2)
end

--- Each model has its own effort unless one is named: low for Haiku, medium for the rest.
local function test_the_effort_is_the_models_own_unless_named()
  assert(Agent.effort(Models.id("haiku")) == "low" and Agent.effort(Models.id("opus")) == Agent.EFFORT)
  local function made(model: string, effort?: string): string
    return Agent.new({ model = model, effort = effort, sign = keyed("k"), system = "sys", cwd = "/", where = "" }).effort
  end
  assert(made(Models.id("haiku")) == "low" and made(Models.id("sonnet")) == "medium")
  assert(made(Models.id("haiku"), "high") == "high")
end

--- The sandbox is a list of layers, held stacked: a tool is handed the policy of them all, where a write one layer
--- lets and another does not is refused, and layers that do not join block the call, naming why.
local function test_the_sandbox_layers_are_held_stacked()
  local dir = scratch()
  -- A tool that answers whether the policy it is handed lets out.txt be written.
  local probe: Tools.Tool = { name = "probe", snippet = "Probe", guidelines = {}, description = "Probes.",
    schema = agent_fixture.SAY.schema,
    run = function(_: Tools.Object, c: Tools.Context): Tools.Result
      local policy = assert(c.policy)
      local real, _ = Sandbox.permits(policy, dir .. "/out.txt", "write", dir)
      return { text = if real ~= nil then "writes" else "refused" end, is_error = false }
    end }
  local call = function(id: string): Json.Value
    return { content = { { type = "tool_use", id = id, name = "probe", input = { text = "" } } }, stop_reason = "tool_use" }
  end
  local _, send = api({ call("t1"), text_reply("done") })
  local writes: Sandbox.Policy = { grants = { { path = dir, letters = "rwc" } } }
  local reads: Sandbox.Policy = { grants = { { path = dir, letters = "r" } } }
  local s = Agent.new({ sign = keyed("k"), base_url = "https://api.test", system = "sys", cwd = dir, send = send,
    tools = { probe }, sandbox = { writes, reads } })
  assert(s:prompt("probe"))
  local refused = assert(Json.encode(Json.array(s.messages)))
  assert(refused:find('"content":"refused"', 1, true) ~= nil, refused)
  -- One layer alone lets it.
  local _, send2 = api({ call("t2"), text_reply("done") })
  s.send, s.sandbox = send2, { writes }
  assert(s:prompt("again"))
  local lets = assert(Json.encode(Json.array(s.messages)))
  assert(lets:find('"content":"writes"', 1, true) ~= nil, lets)
  -- Layers that do not join hold nothing: the call is blocked.
  local _, send3 = api({ call("t3"), text_reply("done") })
  local mapped: Sandbox.Policy = { grants = { { path = dir, from = "/elsewhere", letters = "r" } } }
  s.send, s.sandbox = send3, { writes, mapped }
  assert(s:prompt("once more"))
  local blocked = assert(Json.encode(Json.array(s.messages)))
  assert(blocked:find("Blocked: the sandbox's layers do not join", 1, true) ~= nil, blocked)
  -- No layer is no sandbox only as nil: an empty list blocks the call.
  local _, send4 = api({ call("t4"), text_reply("done") })
  s.send, s.sandbox = send4, {}
  assert(s:prompt("and again"))
  local empty = assert(Json.encode(Json.array(s.messages)))
  assert(empty:find("Blocked: the sandbox has no layer", 1, true) ~= nil, empty)
end

local function test_the_loop_says_why_it_stops()
  local function once(replies: {Json.Value}, sign?: Auth.Sign): boolean, string, Api
    local a, send = api(replies)
    local s = Agent.new({ model = Models.id("sonnet"), effort = "low", sign = sign or keyed("k"),
      base_url = "https://api.test", system = "", cwd = "/", send = send })
    local ok, why = s:prompt("hi")
    return ok == true, tostring(why), a
  end
  local ok, why = once({ text_reply("no", "refusal") })
  assert(not ok and why == "the model refused", why)
  ok, why = once({ text_reply("cut", "max_tokens") })
  assert(not ok and why:find("max_tokens") ~= nil, why)
  ok, why = once({ "overloaded" })
  assert(not ok and why == "HTTP 500: overloaded", why)
  ok, why = once({ { content = Json.array(), stop_reason = "end_turn" } })
  assert(ok, why)
  ok, why = once({})
  assert(not ok and why == "no more replies", why)
  local a: Api
  local token = assert(Auth.from(function(name: string): string?
    if name == "ANTHROPIC_AUTH_TOKEN" then return "tok" end
    return nil
  end, "https://api.test"))
  ok, why, a = once({ text_reply("hi") }, token)
  assert(ok, why)
  assert(header(a, 1)["authorization"] == "Bearer tok", header(a, 1)["authorization"])
  assert(header(a, 1)["anthropic-beta"] == "server-side-fallback-2026-07-01,cache-diagnosis-2026-04-07,compact-2026-09-04,oauth-2025-04-20")
  assert(sent(a, 1)["model"] == "claude-sonnet-5-6")
  local unsigned = Auth.from(function(_: string): string? return nil end, "https://api.test", nil)
  assert(unsigned == nil)
  local failing = function(): ({string: string}) | (nil, Failure)
    local _, refusal = Auth.from(function(_: string): string? return nil end, "https://api.test")
    return nil, assert(refusal)
  end
  ok, why = once({ text_reply("hi") }, failing)
  assert(not ok and why:find("no credential") ~= nil, why)
end

local function test_each_request_is_kept_with_its_usage_and_cost()
  local reply: Json.Value = { model = "claude-opus-5-6", id = "msg_1",
    diagnostics = { cache_miss_reason = { type = "system_changed", cache_missed_input_tokens = 10 } },
    content = { { type = "thinking", thinking = "hm", signature = "sig" }, { type = "text", text = "hi" } },
    stop_reason = "end_turn", usage = { input_tokens = 1000, output_tokens = 2000, cache_read_input_tokens = 100000,
      cache_creation_input_tokens = 3000, cache_creation = { ephemeral_5m_input_tokens = 2000,
        ephemeral_1h_input_tokens = 1000 } } }
  local s, a_kept, db = kept({ reply, "down" }, nil, "claude-opus-5-6")
  local seen: mut {Sessions.Request} = {}
  s.on = function(e: Agent.Event)
    if e.kind == "request" then seen[#seen + 1] = e.request end
  end
  assert(s:prompt("go"))
  assert(not s:prompt("again"))
  -- 1000 x $4 + 2000 x $20 + 100000 x $0.20 + 2000 x $5 + 1000 x $8, a million tokens each.
  local cost = (4000 + 40000 + 20000 + 10000 + 8000) / 1e6
  local first = assert(seen[1])
  assert(#seen == 2 and first.seq == 2 and math.abs(assert(first.cost) - cost) < 1e-12)
  local rows = assert(db:rows([[SELECT seq, served, stop_reason, context, cache_write_1h, status,
    (SELECT text FROM systems WHERE id = system), reply IS NOT NULL, error FROM requests ORDER BY id]]))
  local one, two = assert(rows[1]), assert(rows[2])
  assert(one:integer(1) == 2 and one:text(2) == "claude-opus-5-6" and one:text(3) == "end_turn")
  assert(one:integer(4) == 104000 and one:integer(5) == 1000 and one:integer(6) == 200 and one:text(7) == "")
  assert(one:integer(8) == 1 and one:null(9))
  assert(two:null(1) and two:integer(6) == 500 and two:text(9) == "HTTP 500: down")
  local headers = assert(db:rows("SELECT headers, request_id FROM requests WHERE status = 200"))
  assert(assert(headers[1]):text(1) == '{"anthropic-ratelimit-tokens-remaining":"9","request-id":"req_1","server":"x"}',
    assert(headers[1]):text(1))
  assert(assert(headers[1]):text(2) == "req_1")
  -- The next request names the reply for its cache diagnosis, and sends its
  -- thinking back as it came; why the cache missed is a column.
  local again = said(a_kept, 2)
  local diagnosed = sent(a_kept, 2)["diagnostics"]
  assert(diagnosed ~= nil)
  local named = assert(Json.encode(diagnosed))
  assert(named == '{"previous_message_id":"msg_1"}', named)
  assert(again:find('{"signature":"sig","thinking":"hm","type":"thinking"}', 1, true) ~= nil, again)
  local missed = assert(assert(db:rows("SELECT cache_miss, cache_missed FROM requests ORDER BY id"))[1])
  assert(missed:text(1) == "system_changed" and missed:integer(2) == 10)
  -- A reply the API will not diagnose against: the request goes again naming none.
  local s2, a2, db2 = kept({ "400 diagnostics.previous_message_id: not found", text_reply("ok") })
  s2.last_reply = "msg_gone"
  assert(s2:prompt("go"))
  assert(#a2.sent == 2 and said_whole(a2, 1):find('"previous_message_id":"msg_gone"', 1, true) ~= nil)
  assert(said_whole(a2, 2):find('"previous_message_id":null', 1, true) ~= nil, said_whole(a2, 2))
  local unnamed = assert(db2:rows("SELECT status, seq FROM requests ORDER BY id"))
  assert(#unnamed == 2 and unnamed[1]!:integer(1) == 400 and unnamed[1]!:null(2) and unnamed[2]!:integer(2) == 2)
  -- Thinking that came under other instructions or tools: the request goes again, and the API drops that thinking, in
  -- the next request too. A second refusal for it ends the turn.
  local bound = "400 messages.1.content.0: The block is bound to a different conversation"
  local s3, a3, db3 = kept({ bound, text_reply("ok"), text_reply("more") })
  assert(s3:prompt("go") == true and s3:prompt("on") == true and #a3.sent == 3)
  local drops = '"block_binding":{"prefix_mismatch_behavior":"drop_block"}'
  assert(said_whole(a3, 1):find("block_binding", 1, true) == nil and said_whole(a3, 2):find(drops, 1, true) ~= nil and
      said_whole(a3, 3):find(drops, 1, true) ~= nil, said_whole(a3, 2))
  -- The one refused is kept too, as it was sent, and each with what followed its system prompt.
  local tries = assert(db3:rows([[SELECT betas, status, error, reply, seq, (SELECT text FROM systems WHERE id = place),
    (SELECT body FROM shapes WHERE id = shape) FROM requests ORDER BY id]]))
  assert(#tries == 3 and s3.where ~= "")
  for i, try in ipairs(tries) do
    assert((try:text(1):find("thinking-binding-controls-2026-08-01", 1, true) ~= nil) == (i > 1), try:text(1))
    assert(try:integer(2) == (if i == 1 then 400 else 200 end) and try:null(3) == (i > 1) and try:null(5) == (i == 1))
    assert(try:text(6) == s3.where and (try:text(7):find(drops, 1, true) ~= nil) == (i > 1), try:text(7))
  end
  assert(tries[1]!:text(4):find("different conversation", 1, true) ~= nil and tries[1]!:text(3):find("HTTP 400", 1, true) ~= nil)
  -- The second one is not sent, as the key is gone by then: its row has nothing of the first.
  local s5, _, db5 = kept({ bound })
  local sign, signs = s5.sign, 0
  s5.sign = function(): ({string: string}) | (nil, Failure)
    signs = signs + 1
    if signs > 1 then return nil, Failure.new("the key is gone") end
    return sign()
  end
  assert(not s5:prompt("go"))
  local unanswered = assert(db5:rows("SELECT status, request_headers FROM requests ORDER BY id"))
  assert(#unanswered == 2 and unanswered[1]!:integer(1) == 400 and not unanswered[1]!:null(2) and
      unanswered[2]!:integer(1) == 0 and unanswered[2]!:null(2))
  local s4, a4 = kept({ bound, bound })
  local went, went_why = s4:prompt("go")
  assert(not went and #a4.sent == 2 and tostring(went_why):find("different conversation", 1, true) ~= nil, went_why)
  -- The headers sent, less the key; and how soon the reply began.
  local asked = assert(db:rows("SELECT request_headers, first_ms, build FROM requests WHERE status = 200"))
  local sent_headers = assert(asked[1]):text(1)
  assert(sent_headers:find("anthropic-version", 1, true) ~= nil and sent_headers:find("x-api-key", 1, true) == nil and
      sent_headers:find('"k"', 1, true) == nil, sent_headers)
  assert(not assert(asked[1]):null(2))
  -- The whole body sent is its shape, its system prompt and the messages before its reply.
  local shapes = assert(db:rows([[SELECT count(DISTINCT shape), count(*), (SELECT count(*) FROM shapes),
    (SELECT body FROM shapes) FROM requests]]))
  local shaped = assert(shapes[1])
  assert(shaped:integer(1) == 1 and shaped:integer(2) == 2 and shaped:integer(3) == 1, shaped:text(4))
  local body = assert(Json.decode_object(shaped:text(4)))
  assert(body["model"] == "claude-opus-5-6" and body["tools"] ~= nil and body["messages"] == nil and
      body["system"] == nil, shaped:text(4))
  assert(Agent.cost("claude-sonnet-5-6", { output_tokens = 1000000 }) == 10)
  assert(Agent.cost("claude-opus-5-6", { input_tokens = 1000000, output_tokens = 1000000 }) == 24)
  assert(Agent.cost("claude-opus-5-5", { cache_read_input_tokens = 1000000 }) == 0.2)
  -- Haiku's prices are five times as high for a request whose prompt, its cached tokens included, is over 100,000.
  local function haiku(want: string, usage: {string: Json.Value})
    local usd = string.format("%.7f", assert(Agent.cost("claude-haiku-5-5", usage)))
    assert(usd == want, usd .. ", not " .. want)
  end
  haiku("0.5100000", { input_tokens = 100000, output_tokens = 1000000 })
  haiku("2.5500005", { input_tokens = 100001, output_tokens = 1000000 })
  haiku("0.0056000", { cache_read_input_tokens = 60000, cache_creation_input_tokens = 40000 })
  haiku("0.0280005", { input_tokens = 1, cache_read_input_tokens = 60000, cache_creation_input_tokens = 40000 })
  haiku("0.0430010", { cache_read_input_tokens = 60000, cache_creation = { ephemeral_1h_input_tokens = 40001 } })
  -- A fallback's reply is priced by the model that served it.
  assert(Agent.cost("claude-opus-5", { input_tokens = 1000000, cache_read_input_tokens = 1000000 }) == 5.5)
  assert(Agent.cost("another", { output_tokens = 1 }) == nil)
  assert(assert(Agent.cost("claude-opus-5", { input_tokens = math.maxinteger })) > 1e12)
  -- After a fallback, each attempt at its own model's price.
  local fell: {string: Json.Value} = { input_tokens = 1000000, iterations = {
    { type = "message", model = "claude-opus-5-6", input_tokens = 1000000, output_tokens = 0 },
    { type = "fallback_message", model = "claude-sonnet-5-6", input_tokens = 1000000, output_tokens = 0 } } }
  assert(Agent.billed("claude-sonnet-5-6", fell) == 6, tostring(Agent.billed("claude-sonnet-5-6", fell)))
  assert(Agent.billed("claude-sonnet-5-6", { input_tokens = 1000000 }) == 2)
  local hour: {string: Json.Value} = { cache_creation = { ephemeral_1h_input_tokens = 1000000 }, iterations = {
    { type = "fallback_message", model = "claude-sonnet-5-6", cache_creation_input_tokens = 1000000 } } }
  assert(Agent.billed("claude-sonnet-5-6", hour) == 4, tostring(Agent.billed("claude-sonnet-5-6", hour)))
  assert(Agent.billed("claude-sonnet-5-6", { iterations = { { model = "another", output_tokens = 1 } } }) == nil)
  local systems = assert(db:rows("SELECT count(*) FROM systems"))
  -- The system prompt, and what followed it.
  assert(assert(systems[1]):integer(1) == 2)
end

--- A warm request sends the conversation as the last request did, asking
--- for no reply, unstreamed; it is kept as any request, and the next
--- names the turn's reply, not its own.
local function test_warm_sends_the_last_request_again_asking_for_nothing()
  local s, a, db = kept({ text_reply("hi") }, nil, "claude-sonnet-5-6")
  -- Nothing was sent yet: there is nothing to keep warm.
  assert(s:warm())
  assert(#a.sent == 0 and s.sent_ns == nil)
  assert(s:prompt("go"))
  local before = assert(s.sent_ns)
  local named = s.last_reply
  local bodies: mut {{string: Json.Value}} = {}
  local status, answer = 200, assert(Json.encode({ id = "msg_warm", model = "claude-sonnet-5-6", content = Json.array(),
    stop_reason = "max_tokens", usage = { input_tokens = 0, output_tokens = 0, cache_read_input_tokens = 1000000 } }))
  s.send = function(url: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
    assert(url == "https://api.test/v1/messages" and opts.method == "POST")
    local given = opts.body
    local body = assert(Json.decode_object(if given is string then given else "" end))
    bodies[#bodies + 1] = body
    return { status = status, headers = { ["request-id"] = "req_w" }, body = Stream.from_string(answer) }
  end
  local seen: mut {Sessions.Request} = {}
  s.on = function(e: Agent.Event)
    if e.kind == "request" then seen[#seen + 1] = e.request end
  end
  assert(s:warm())
  local w = assert(bodies[1])
  assert(w["max_tokens"] == 0 and w["stream"] == false and w["model"] == "claude-sonnet-5-6")
  -- The model's last reply is left out: the API takes no conversation that ends in it.
  local messages = assert(Json.to_array(w["messages"]))
  assert(#messages == 1 and #s.messages == 2)
  assert(assert(s.sent_ns) >= before and s.last_reply == named)
  local q = assert(seen[1])
  assert(q.max_tokens == 0 and q.stop_reason == "max_tokens" and q.cache_read == 1000000 and q.cost == 0.1)
  local rows = assert(db:rows("SELECT max_tokens, status, cost, (SELECT body FROM shapes WHERE id = shape) " ..
      "FROM requests ORDER BY id"))
  local row = assert(rows[2])
  assert(#rows == 2 and row:integer(1) == 0 and row:integer(2) == 200, row:text(4))
  assert(row:text(4):find('"max_tokens":0', 1, true) ~= nil and row:text(4):find('"stream":false', 1, true) ~= nil,
    row:text(4))
  -- The next request, after a resume too, names the turn's reply, not the warm one's.
  assert(Sessions.last_reply(db, assert(s.id)) == named)
  -- A refusal is said, and kept; no warm request follows it, as it would only repeat it.
  status, answer = 400, "stream cannot be true when max_tokens is 0"
  local ok, why = s:warm()
  assert(not ok and tostring(why) == "HTTP 400: stream cannot be true when max_tokens is 0", why)
  assert(#assert(db:rows("SELECT id FROM requests")) == 3 and s.sent_ns == nil)
  assert(s:warm())
  assert(#bodies == 2)
end

--- A reply of a request for a summary, as the Messages API writes it: a signed block, and what it used as an iteration.
local function summary_reply(id: string): Json.Value
  return { id = "sum_" .. id, model = "claude-haiku-5-5", stop_reason = "compaction",
    content = { { type = "compaction", content = "summary " .. id, signature = "signed " .. id } },
    usage = { input_tokens = 0, output_tokens = 0,
      iterations = { { type = "compaction", input_tokens = 1000, output_tokens = 2000, cache_read_input_tokens = 89000,
        cache_creation_input_tokens = 0 } } } }
end

--- A reply that calls `say`, or says a text where `id` is "", once `read` tokens were read.
local function reading_reply(id: string, read: integer): Json.Value
  return { id = "msg_" .. id, stop_reason = if id ~= "" then "tool_use" else "end_turn" end,
    content = { { type = "thinking", thinking = "", signature = "thought " .. id },
      if id ~= "" then say_call(id, "said " .. id) else { type = "text", text = "done" } end },
    usage = { input_tokens = 10, output_tokens = 10, cache_read_input_tokens = read } }
end

--- Haiku 5.5's conversation is summed up before its prices rise at 100k: by a request of its own, of all but the newest
--- step, whose signed block is sent back as it came, first, with that step as it was after it.
local function test_a_conversation_is_summed_up_by_a_request_of_its_own()
  local s, a, db = kept({ reading_reply("t1", 50000), reading_reply("t2", 90000), summary_reply("one"),
    reading_reply("t3", 5000), reading_reply("", 90000), summary_reply("two"), text_reply("more") }, nil, "claude-haiku-5-5")
  assert(s:prompt("go"))
  assert(#a.sent == 5)
  -- The request for a summary is the one that got the last call but one, and what to do: it is read from the cache.
  local before, asked = sent(a, 2), sent(a, 3)
  local ask = assert(Json.object_of(asked["compaction"]))
  assert(ask["type"] == "summarize" and ask["instructions"] == Compaction.ASK)
  for k, v in pairs(before) do
    if k ~= "diagnostics" and k ~= "max_tokens" then
      assert(assert(Json.encode(asked[k]!)) == assert(Json.encode(v)), k)
    end
  end
  assert(asked["max_tokens"] == 16000 and before["compaction"] == nil and header(a, 4)["anthropic-beta"]!:find(
    "compact-2026-09-04", 1, true) ~= nil)
  local after = assert(Json.array_of(sent(a, 4)["messages"]))
  local whole = said(a, 4)
  assert(#after == 3 and whole:find('[{"content":[{"content":"summary one","signature":"signed one",' ..
      '"type":"compaction"}],"role":"assistant"},{"content":[{"s', 1, true) == 1, whole)
  assert(whole:find('"signature":"thought t2"', 1, true) ~= nil and whole:find("said t1", 1, true) == nil, whole)
  -- It is no reply: the next names the one before it, and it is counted by its iteration.
  assert(assert(Json.object_of(sent(a, 4)["diagnostics"]))["previous_message_id"] == "msg_t2")
  local row = assert(assert(db:rows("SELECT input_tokens, output_tokens, cache_read, cost FROM requests WHERE summary = 1"))[1])
  assert(row:integer(1) == 1000 and row:integer(2) == 2000 and row:integer(3) == 89000)
  assert(math.abs(row:number(4) - (1000 * 0.1 + 2000 * 0.5 + 89000 * 0.01) / 1e6) < 1e-12)
  -- A later one covers the first, and the prompt after it is sent whole.
  assert(s:prompt("again"))
  local second, last = said(a, 6), said(a, 7)
  assert(second:find("signed one", 1, true) ~= nil and second:find('"again"', 1, true) == nil, second)
  assert(last == '[{"content":[{"content":"summary two","signature":"signed two","type":"compaction"}],' ..
      '"role":"assistant"},{"content":"again","role":"user"}]', last)
  assert(Sessions.last_reply(db, assert(s.id)) ~= "sum_two")
end

--- No summary came: the conversation goes on whole.
local function test_a_summary_the_api_declined_leaves_the_conversation_whole()
  local none: Json.Value = { content = Json.array({}), stop_reason = "refusal", usage = { input_tokens = 0, output_tokens = 0,
    iterations = Json.array({}) } }
  local s, a = kept({ reading_reply("t1", 50000), reading_reply("t2", 90000), none, text_reply("done") }, nil, "claude-haiku-5-5")
  assert(s:prompt("go"))
  assert(#a.sent == 4 and said(a, 4):find('"go"', 1, true) ~= nil and said(a, 4):find("compaction", 1, true) == nil)
end

--- One declined does not put off the next far past the limit: the next turn asks for one that covers half as much.
local function test_a_declined_summary_is_asked_for_again_the_next_turn()
  local none: Json.Value = { content = Json.array({}), stop_reason = "refusal" }
  local s, a = kept({ none, reading_reply("", 160000), none, reading_reply("", 170000), summary_reply("one"),
    text_reply("ok") }, agent_fixture.history(40, 10000), "claude-opus-5-6")
  for _, words in ipairs({ "one", "two", "three" }) do
    assert(s:prompt(words))
  end
  assert(#a.sent == 6)
  local sizes: mut {integer} = {}
  for _, i in ipairs({ 1, 3, 5 }) do
    assert(sent(a, i)["compaction"] ~= nil, tostring(i))
    sizes[#sizes + 1] = #said(a, i)
  end
  assert(sizes[2]! < (sizes[1]! * 2) // 3 and sizes[3]! < (sizes[2]! * 2) // 3, table.concat(sizes, " "))
end

--- A summary with no signature (OpenRouter's model wrote it, or the server of an older cosmic, at the head of a reply) goes
--- as the user's words, and one that failed not at all; none may be sent as a block with a signed one asked for.
local function test_a_summary_the_api_did_not_sign_goes_as_words()
  local function first_of(messages: string): string
    local s, a = kept({ text_reply("ok") }, assert(Json.decode_array(messages)))
    assert(s:prompt("next"))
    return said(a, 1)
  end
  local words = '{"content":' .. assert(Json.encode(Compaction.SUMMED_UP .. "SUM")) .. ',"role":"user"}'
  local own = first_of('[{"role":"user","content":"old"},{"role":"assistant","content":"kept"},' ..
      '{"role":"assistant","carried":1,"content":[{"type":"compaction","content":"SUM"}]}]')
  assert(own == "[" .. words .. ',{"content":"kept","role":"assistant"},{"content":"next","role":"user"}]', own)
  local head = first_of('[{"role":"user","content":"old"},{"role":"assistant","content":[{"type":"compaction",' ..
      '"content":"SUM"},{"type":"text","text":"hi"}]},{"role":"user","content":"then"},{"role":"assistant",' ..
      '"content":[{"type":"compaction","content":null},{"type":"text","text":"so"}]}]')
  assert(head == "[" .. words .. ',{"content":[{"text":"hi","type":"text"}],"role":"assistant"},{"content":"then",' ..
      '"role":"user"},{"content":[{"text":"so","type":"text"}],"role":"assistant"},{"content":"next","role":"user"}]', head)
end

--- After a clear a request sends only what came since, also from a session gone on with; what was said stays.
local function test_a_cleared_session_begins_anew()
  local s, a, db = kept({ text_reply("one"), text_reply("two") })
  assert(s:clear() == true and #s.messages == 0)
  assert(s:prompt("first"))
  assert(s:clear() == true and s:clear() == true)
  assert(#s.messages == 3 and not s:unfinished())
  assert(s:settle() == true and s:warm() == true and #s.messages == 3 and #a.sent == 1)
  assert(s:prompt("second"))
  assert(said(a, 2) == '[{"content":"second","role":"user"}]', said(a, 2))
  local id = assert(s.id)
  local held = assert(Sessions.load(db, id))
  assert(#held.messages == 5 and held.ended)
  assert(Sessions.keep_allowed(db, id, "pay", "") == true and s:clear() == true and #assert(Sessions.allowed(db, id)) == 0)
  local again, sent_again = kept({ text_reply("three") }, held.messages)
  assert(again:prompt("third"))
  assert(said(sent_again, 1):find("first", 1, true) == nil and said(sent_again, 1):find('"second"', 1, true) ~= nil and
      said(sent_again, 1):find("clear", 1, true) == nil, said(sent_again, 1))
end

--- A clear ends an unfinished turn, whose calls get no results after it.
local function test_a_clear_ends_an_unfinished_turn()
  local s, a = kept({ text_reply("ok") }, { { role = "user", content = "old" }, { role = "assistant", content = {
    { type = "tool_use", id = "c", name = "run", input = { code = "x" } } } } })
  assert(s:clear() == true)
  assert(s:settle() == true and not s:unfinished() and #s.messages == 3)
  assert(s:prompt("new"))
  assert(said(a, 1) == '[{"content":"new","role":"user"}]', said(a, 1))
end

--- The pictures from before a clear, which no request sends again, leave their room.
local function test_a_clear_leaves_room_for_pictures()
  local big = Codec.base64(("x"):rep(16 * 1024 * 1024))
  local old: {Json.Value} = { { role = "user", content = { { type = "image", source = { type = "base64", media_type = "image/png",
    data = big } } } } }
  local picture = assert(Attachment.new("\137PNG\r\n\26\n" .. ("y"):rep(3 * 1024 * 1024)))
  local s, a = kept({ text_reply("ok") }, old)
  assert(not s:prompt("look", { picture }))
  assert(s:clear() == true)
  assert(s:prompt("look", { picture }))
  assert(#a.sent == 1)
end

--- At the efforts that think longest, a summary may be as long as the API asks for at the least.
local function test_a_summary_at_the_highest_efforts_has_room_to_think()
  local Anthropic = require("cosmic.agent.anthropic")
  local function most(effort: string): Json.Value?
    return Anthropic.provider.summary({ model = "claude-opus-5-6", effort = effort, system = "", where = "",
      tools = Json.array({}), messages = { { role = "user", content = "hi" } }, max_tokens = 16000, stream = true })["max_tokens"]
  end
  assert(most("high") == 16000 and most("xhigh") == 64000 and most("max") == 64000)
end

--- A turn's budget: the first limit reached ends it for good, the tool
--- calls of its last reply given results of stopped, and the next prompt gets
--- a budget of its own.
local function test_a_turn_ends_where_its_budget_is_spent()
  local function calling(id: string, n: integer): Json.Value
    return { content = { say_call(id, "") }, stop_reason = "tool_use",
      usage = { input_tokens = n, output_tokens = n, cache_read_input_tokens = n, cache_creation_input_tokens = n } }
  end
  -- turns: the reply of the last request asks for a tool, which gets a result, not run.
  local s, a = kept({ calling("t1", 10), calling("t2", 10), text_reply("never") }, nil, "claude-sonnet-5-6")
  s.budget = { turns = 2 }
  local seen = agent_fixture.events()
  s.on = seen.on
  local ok, why = s:prompt("go")
  assert(not ok and tostring(why) == Agent.BUDGET_SPENT .. ": 2 requests, of 2", why)
  assert(#a.sent == 2 and #seen.tools == 1 and not s:unfinished() and s.spent)
  local answered = s.messages[#s.messages]
  assert(answered ~= nil)
  local last = assert(Json.encode(answered))
  assert(last:find("Stopped: " .. Agent.BUDGET_SPENT .. ": 2 requests, of 2.", 1, true) ~= nil, last)
  -- tokens: input, output and the cache write, 30 a request; the cache read is not counted.
  s, a = kept({ calling("t1", 10), calling("t2", 10), text_reply("never") })
  s.budget = { tokens = 50 }
  ok, why = s:prompt("go")
  assert(not ok and tostring(why) == Agent.BUDGET_SPENT .. ": 60 tokens, of 50" and #a.sent == 2, why)
  -- cost: at sonnet's prices, 1000000 output tokens are $10.
  s, a = kept({ { content = { say_call("t1", "") }, stop_reason = "tool_use",
    usage = { input_tokens = 0, output_tokens = 1000000 } }, text_reply("never") }, nil, "claude-sonnet-5-6")
  s.budget = { cost = 5 }
  ok, why = s:prompt("go")
  assert(not ok and tostring(why) == Agent.BUDGET_SPENT .. ": $10.0000, of $5.0000" and #a.sent == 1, why)
  -- time: none left sends no request at all.
  s, a = kept({ text_reply("never") })
  s.budget = { seconds = 0 }
  ok, why = s:prompt("go")
  assert(not ok and tostring(why):find(Agent.BUDGET_SPENT .. ": ", 1, true) == 1 and tostring(why):find("of 0 s", 1, true) ~= nil, why)
  assert(#a.sent == 0)
  -- time: less than none sends none either, and more than an integer holds is no limit.
  s, a = kept({ text_reply("never") })
  s.budget = { seconds = -1e300 }
  ok, why = s:prompt("go")
  assert(not ok and tostring(why):find(Agent.BUDGET_SPENT .. ": ", 1, true) == 1 and #a.sent == 0, why)
  s, a = kept({ text_reply("one") })
  s.budget = { seconds = 1e300 }
  ok, why = s:prompt("go")
  assert(ok and #a.sent == 1, why)
  -- time: a command that runs past it is ended, and the turn ends with why.
  s, a = kept({ { content = { say_call("t1", "", true) }, stop_reason = "tool_use" }, text_reply("never") })
  s.budget = { seconds = 1 }
  local began = Clock.monotonic_ns()
  ok, why = s:prompt("go")
  assert(not ok and tostring(why):find(Agent.BUDGET_SPENT .. ": ", 1, true) == 1 and #a.sent == 1, why)
  assert(Clock.monotonic_ns() - began < Clock.seconds(10))
  -- A turn that ends inside its budget is a turn like any other; each prompt has its own.
  s, a = kept({ text_reply("one"), text_reply("two") })
  s.budget = { turns = 1 }
  assert(s:prompt("go") == true and s:prompt("again") == true and #a.sent == 2 and not s.spent)
end

--- Words in a reply that also calls a tool are told as on the way (`calls`); the turn's last words are not.
local function test_words_on_the_way_are_told_apart()
  local s, _ = kept({ { content = { { type = "text", text = "looking" }, say_call("t1", "") },
    stop_reason = "tool_use" }, text_reply("done") })
  local told: mut {string} = {}
  s.on = function(e: Agent.Event)
    if e.kind == "text" then
      local line = e.text .. "=" .. tostring(e.calls == true)
      told[#told + 1] = line
    end
  end
  assert(s:prompt("go"))
  assert(table.concat(told, " ") == "looking=true done=false", table.concat(told, " "))
end

--- A call that the model's server ran itself is told as it comes, with its result, and the agent runs nothing.
local function test_a_call_the_server_ran_is_told_and_not_run()
  local s, a = kept({ { content = { { type = "text", text = "looking" },
    { type = "mcp_tool_use", id = "m1", name = "search", server_name = "team", input = { q = "x" } },
    { type = "mcp_tool_result", tool_use_id = "m1", is_error = false, content = { { type = "text", text = "found" } } },
    { type = "web_search_tool_result", tool_use_id = "w1", content = { { type = "web_search_result", url = "u" } } },
    { type = "text", text = "done" } }, stop_reason = "end_turn" } })
  local told: mut {string} = {}
  s.on = function(e: Agent.Event)
    if e.kind == "tool" then
      local input, _ = Json.encode(e.input)
      told[#told + 1] = "tool " .. e.name .. " " .. tostring(input) .. " " .. tostring(e.remote)
    elseif e.kind == "result" then
      told[#told + 1] = "result " .. e.name .. " " .. e.result.text .. " " .. tostring(e.result.is_error) .. " " ..
        tostring(e.remote)
    elseif e.kind == "text" then
      told[#told + 1] = "text " .. e.text
    end
  end
  assert(s:prompt("go"))
  local all = table.concat(told, "|")
  assert(all == 'tool search {"q":"x"} team|result search found false team|' ..
      'result ? [{"type":"web_search_result","url":"u"}] false server|text looking|text done', all)
  assert(#a.sent == 1, "one request: nothing ran, so nothing went back")
end

--- The model reads its budget beside the prompt, and a note to finish
--- once a limit is mostly spent; a prompt with no budget is its words alone.
local function test_the_model_reads_its_budget()
  local function calling(id: string): Json.Value
    return { content = { say_call(id, "") }, stop_reason = "tool_use" }
  end
  local s, a = kept({ calling("t1"), calling("t2"), text_reply("done") }, nil, "claude-sonnet-5-6")
  s.budget = { turns = 3, cost = 0.5 }
  assert(s:prompt("go"))
  local function text_of(n: integer): string
    local messages = assert(a.sent[n])["messages"]
    assert(messages ~= nil)
    return assert(Json.encode(messages))
  end
  local first = text_of(1)
  assert(first:find('"text":"go"', 1, true) ~= nil, first)
  assert(first:find("This turn's budget: 3 requests, $0.50.", 1, true) ~= nil, first)
  assert(text_of(2):find("Budget: spent", 1, true) == nil, text_of(2))
  assert(text_of(3):find("Budget: spent 2 of 3 requests, $0.00 of $0.50. The next reply may be the last", 1, true) ~=
      nil, text_of(3))
  s, a = kept({ text_reply("one") })
  assert(s:prompt("go"))
  assert(text_of(1):find('"content":"go"', 1, true) ~= nil and text_of(1):find("budget", 1, true) == nil, text_of(1))
end

local function test_a_turn_left_unfinished_is_resumed()
  local asked: Json.Value = { role = "assistant", content = { say_call("t1", "one"), say_call("t2", "two") } }
  local s, a, db = kept({ text_reply("finished") }, { { role = "user", content = "go" }, asked })
  -- The first call ended and was kept; the second never did.
  assert(Sessions.output(db, assert(s.id), { tool = "say", input = "{}", text = "one\n", is_error = false, call = "t1" }))
  assert(s:settle())
  local third = s.messages[3]
  assert(third ~= nil)
  local answers = assert(Json.encode(third))
  assert(answers:find('"content":"one\\n"', 1, true) ~= nil, answers)
  assert(answers:find("Interrupted", 1, true) ~= nil, answers)
  assert(s:unfinished())
  local seen = agent_fixture.events()
  s.on = seen.on
  assert(s:resume())
  assert(#a.sent == 1 and seen.texts[1] == "finished" and not s:unfinished())
  local ok, why = s:resume()
  assert(not ok and tostring(why) == "no unfinished turn", why)
  -- A turn is started again at most RESTARTS times.
  s, a, db = kept({ "down", "down", "down", "down", "down", "down" }, { { role = "user", content = "go" } })
  for _ = 1, RESTARTS do
    assert(not s:resume())
  end
  ok, why = s:resume()
  assert(not ok and tostring(why):find("5 times", 1, true) ~= nil and #a.sent == RESTARTS, why)
  local loaded = assert(Sessions.load(db, assert(s.id)))
  assert(loaded.restarts == RESTARTS and not loaded.ended)
  -- A turn the model ended, empty or refused, is not taken up again.
  s = kept({ { content = Json.array(), stop_reason = "end_turn" }, text_reply("no", "refusal") })
  assert(s:prompt("go") == true and not s:unfinished())
  assert(not s:prompt("again") and not s:unfinished())
  ok, why = s:prompt("  ")
  assert(not ok and tostring(why) == "the prompt is blank", why)
  s, a, db = kept({ "down", "down", "down", "down", "down", "down" }, { { role = "user", content = "go" } })
  for _ = 1, RESTARTS do
    assert(not s:resume())
  end
  -- A new prompt starts the count again.
  local _, fine = api({ text_reply("fine") })
  s.send = fine
  assert(s:prompt("again") == true and s.restarts == 0)
end

--- An Http.Response is a reply's body as it is: a streamed reply and a failed one, each read from a canned
--- connection by Http.open, come back as the agent reads a test's Stream.from_string.
local function test_an_http_response_is_read_as_a_replys_body()
  local events: {string} = {
    '{"type":"message_start","message":{"id":"msg_h","model":"m","usage":{"input_tokens":3}}}',
    '{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}',
    '{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"over http"}}',
    '{"type":"content_block_stop","index":0}',
    '{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2}}',
    '{"type":"message_stop"}',
  }
  local wire = ""
  for _, e in ipairs(events) do
    wire = wire .. "data: " .. e .. "\n\n"
  end
  local streamed = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: " .. tostring(#wire) ..
    "\r\n\r\n" .. wire
  local refused = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 46\r\n\r\n" ..
    '{"error":{"type":"authentication_error","x":1}}'
  local script = streamed
  local function send(url: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
    local res = Http.open(url, { method = opts.method, headers = opts.headers, body = opts.body,
      timeout_ns = opts.timeout_ns, script = { script } })!
    return { status = res.status, headers = res.headers, body = res }
  end
  local s = Agent.new({ sign = keyed("k"), base_url = "http://api.test", system = "sys", cwd = scratch(), send = send })
  local ok, why = s:prompt("hi")
  local last = assert(Json.encode(s.messages[#s.messages]!))
  assert(ok and last:find("over http", 1, true) ~= nil, tostring(why) .. " " .. last)
  script = refused
  local again, failed = s:prompt("again")
  assert(not again and tostring(failed):find("HTTP 401: {\"error\":{\"type\":\"authentication_error\"", 1, true) ~= nil, failed)
end

--- A reply whose connection is reset once the first words, two letters, came.
local class Reset is Stream.Reader
  source: Stream.Reader
  mut said: string
  skip?: function(Reset, n: integer): (true) | (nil, Failure)

  function read(self, _?: integer): (string | false) | (nil, Failure)
    if self.said:find('"text":"[a-z][a-z]".-\n\n') ~= nil then
      return nil, Failure.of_errno(sys.ECONNRESET, "gone")
    end
    local chunk, why = self.source:read()
    if chunk == nil then return nil, why end
    if chunk ~= false then self.said = self.said .. chunk end
    return chunk
  end

  function close(self): (true) | (nil, Failure) return self.source:close() end
end

--- A model whose connection is reset, after its first words too, is asked the same again, once. Only what it says then is kept.
local function test_a_reply_that_was_reset_is_asked_for_again()
  local s, a = kept({ text_reply("one"), text_reply("two"), text_reply("three"), text_reply("four") })
  local whole = a.send
  local cuts = 1
  s.send = function(url: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
    local got = assert(whole(url, opts))
    if #a.sent > cuts then return got end
    local body: Reset = { source = got.body, said = "", skip = nil }
    return { status = got.status, headers = got.headers, body = body }
  end
  local heard = ""
  s.on = function(e: Agent.Event)
    if e.kind == "delta" then heard = heard .. e.text end
  end
  local _ = assert(s:prompt("hi"))
  assert(#a.sent == 2 and a.bodies[1] == a.bodies[2], tostring(#a.sent))
  assert(heard == "on\n\ntwo", heard)
  assert(#s.messages == 2, tostring(#s.messages))
  cuts = 4
  local done, why = s:prompt("and now")
  assert(done == nil and why.errno == sys.ECONNRESET and #a.sent == 4, tostring(why))
end
