--- The OpenRouter provider: the request it writes, the stream it reads, and what it says of a failure.

local Agent = require("cosmic.agent")
local agent_fixture = require("internal.build.agent_fixture")
local Bench = require("cosmic.bench")
local Failure = require("cosmic.failure")
local type Http = require("cosmic.http")
local Json = require("cosmic.json")
local OpenRouter = require("cosmic.agent.openrouter")
local Provider = require("cosmic.agent.provider")
local Stream = require("cosmic.stream")
local Streamed = require("cosmic.agent.stream")
local Test = require("cosmic.test")

Test.policy{}

local function reading(text: string): Streamed.Read
  local whole = Stream.from_string(text)
  return function(): (string | false) | (nil, Failure) return whole:read() end
end

local function has(text: string, part: string): boolean
  return text:find(part, 1, true) ~= nil
end

local function chunk(data: string): string
  return "data: " .. data .. "\n\n"
end

local function test_the_key_and_the_base_url_come_from_the_environment()
  local none = function(_: string): string? return nil end
  local sign, why = OpenRouter.sign(none)
  assert(sign == nil and has(why, "OPENROUTER_API_KEY"), why)
  local signed = assert(OpenRouter.sign(function(name: string): string?
    if name == "OPENROUTER_API_KEY" then return "k" end
    return nil
  end))
  local headers = assert(signed())
  assert(headers["authorization"] == "Bearer k")
  assert(OpenRouter.base_url(none) == "https://openrouter.ai/api/v1")
  assert(OpenRouter.base_url(function(name: string): string?
    if name == "OPENROUTER_BASE_URL" then return "http://localhost:1/v1/" end
    return nil
  end) == "http://localhost:1/v1")
end

local function test_a_conversation_is_written_as_chat_messages()
  local tools = assert(Json.decode_array('[{"name":"run","description":"d","input_schema":{"type":"object"}}]'))
  local messages = assert(Json.decode_array('[' ..
      '{"role":"user","content":[{"type":"text","text":"hi"}]},' ..
      '{"role":"assistant","content":[{"type":"thinking","thinking":"t"},{"type":"text","text":"ok"},' ..
      '{"type":"tool_use","id":"c1","name":"run","input":{"a":1}}]},' ..
      '{"role":"user","content":[{"type":"tool_result","tool_use_id":"c1","content":"bad","is_error":true}]}]'))
  local input: Provider.Input = { model = "anthropic/claude-haiku-4.5", effort = "max", system = "sys",
    where = "", tools = Json.array(tools), messages = messages, max_tokens = 100, stream = true }
  local out = OpenRouter.provider.body(input)
  local text = assert(Json.encode(out))
  assert(has(text, '"reasoning":{"effort":"high"}'), text)
  assert(has(text, '"stream_options":{"include_usage":true}'), text)
  assert(has(text, '"cache_control":{"type":"ephemeral"}'), text)
  assert(has(text, '"tool_calls":[{"function":{"arguments":"{\\"a\\":1}","name":"run"},"id":"c1","type":"function"}]'), text)
  assert(has(text, '{"content":"Error: bad","role":"tool","tool_call_id":"c1"}'), text)
  assert(not has(text, "thinking"), text)
  local plain = assert(Json.encode(OpenRouter.provider.body({ model = "x/y", effort = "low", system = "a",
    where = "b", tools = Json.array({}), messages = {}, max_tokens = 5, stream = false })))
  assert(has(plain, '"content":"a\\n\\nb"') and not has(plain, "tools"), plain)
end

local function test_an_image_goes_as_a_data_url_after_the_words()
  local messages = assert(Json.decode_array('[{"role":"user","content":[{"type":"text","text":"what is this?"},' ..
      '{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AAEC"}},' ..
      '{"type":"text","text":"budget"}]},' ..
      '{"role":"user","content":[{"type":"text","text":"and words alone"}]}]'))
  local out = OpenRouter.provider.body({ model = "m/n", effort = "low", system = "", where = "",
    tools = Json.array({}), messages = messages, max_tokens = 5, stream = false })
  local text = assert(Json.encode(out))
  assert(has(text, '{"content":[{"text":"what is this?\\nbudget","type":"text"},' ..
      '{"image_url":{"url":"data:image/png;base64,AAEC"},"type":"image_url"}],"role":"user"}'), text)
  assert(has(text, '{"content":"and words alone","role":"user"}'), text)
end

local function test_audio_goes_as_input_audio_after_the_words()
  local messages = assert(Json.decode_array('[{"role":"user","content":[{"type":"text","text":"what is said?"},' ..
      '{"type":"input_audio","input_audio":{"data":"AAEC","format":"mp3"}}]}]'))
  local out = OpenRouter.provider.body({ model = "m/n", effort = "low", system = "", where = "",
    tools = Json.array({}), messages = messages, max_tokens = 5, stream = false })
  local text = assert(Json.encode(out))
  assert(has(text, '{"content":[{"text":"what is said?","type":"text"},' ..
      '{"input_audio":{"data":"AAEC","format":"mp3"},"type":"input_audio"}],"role":"user"}'), text)
  assert(OpenRouter.provider.takes_audio)
  local said = OpenRouter.provider.explain(404, '{"error":{"message":"No endpoints found that support audio input"}}')
  assert(has(said, "takes audio") and has(said, "--audio"), said)
end

local function test_a_model_with_no_image_input_is_told_so()
  local said = OpenRouter.provider.explain(404, '{"error":{"message":"No endpoints found that support image input"}}')
  assert(has(said, "takes images") and has(said, "--image"), said)
  assert(has(OpenRouter.provider.explain(404, "{}"), "takes tools"))
end

local function test_a_streamed_reply_is_put_back_together()
  local wire = ": OPENROUTER PROCESSING\n\n" ..
    chunk('{"id":"g","model":"m/n","choices":[{"delta":{"content":"he"}}]}') ..
    chunk('{"choices":[{"delta":{"content":"llo"}}]}') ..
    chunk('{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"run","arguments":"{\\"a\\""}}]}}]}') ..
    chunk('{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":":1}"}}]},"finish_reason":"tool_calls"}]}') ..
    chunk('{"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":4,' ..
        '"prompt_tokens_details":{"cached_tokens":6},"cost":0.5}}') ..
    "data: [DONE]\n\n"
  local kinds: mut {string} = {}
  local m = assert(OpenRouter.provider.message(reading(wire), function(piece: Streamed.Piece)
    kinds[#kinds + 1] = piece.kind
  end))
  assert(table.concat(kinds, ",") == "text_delta,text_delta,input_json_delta,input_json_delta", table.concat(kinds, ","))
  local text = assert(Json.encode(m))
  assert(text == '{"content":[{"text":"hello","type":"text"},{"id":"c1","input":{"a":1},"name":"run","type":"tool_use"}],' ..
      '"id":"g","model":"m/n","role":"assistant","stop_reason":"tool_use","type":"message","usage":{"cache_creation_input_tokens":0,' ..
      '"cache_read_input_tokens":6,"cost":0.5,"input_tokens":4,"output_tokens":4}}', text)
end

local function test_a_stream_that_fails_says_so()
  local failed, why = OpenRouter.provider.message(reading(chunk('{"error":{"code":429,"message":"slow down"}}')))
  assert(failed == nil and why == "the stream failed: 429: slow down", why)
  local bad = chunk('{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"run","arguments":"{"}}]},' ..
      '"finish_reason":"tool_calls"}]}') .. "data: [DONE]\n\n"
  -- Broken arguments end no request: the call keeps an empty input, and bad_calls says why, for the model.
  local told = assert(OpenRouter.provider.message(reading(bad)))
  local told_text = assert(Json.encode(told))
  assert(has(told_text, '"input":{}') and has(told_text, '"bad_calls":{"c":"its arguments are not a JSON object'),
    told_text)
  local cut, cut_why = OpenRouter.provider.message(reading(chunk('{"choices":[{"delta":{"content":"x"}}]}')))
  assert(cut == nil and cut_why == "the stream ended before its message did", cut_why)
end

local function test_a_refusal_tells_what_to_do()
  assert(has(OpenRouter.provider.explain(401, '{"error":{"message":"no"}}'), "OPENROUTER_API_KEY"))
  assert(has(OpenRouter.provider.explain(402, "{}"), "credit"))
  assert(has(OpenRouter.provider.explain(404, "{}"), "openrouter.ai/models"))
  assert(OpenRouter.provider.explain(500, "boom") == "HTTP 500: boom")
end

local function test_parallel_calls_sent_whole_at_one_index_stay_apart()
  local wire = chunk('{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"run","arguments":"{\\"a\\":1}"}}]}}]}') ..
    chunk('{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"b","function":{"name":"run","arguments":"{\\"b\\":2}"}}]},' ..
        '"finish_reason":"tool_calls"}]}') .. "data: [DONE]\n\n"
  local m = assert(OpenRouter.provider.message(reading(wire)))
  local text = assert(Json.encode(m))
  assert(has(text, '{"id":"a","input":{"a":1},"name":"run","type":"tool_use"},{"id":"b","input":{"b":2},"name":"run","type":"tool_use"}'), text)
end

local function test_a_call_cut_off_by_length_is_kept_for_the_model()
  local wire = chunk('{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c9","function":{"name":"run",' ..
      '"arguments":"{\\"code\\":\\"print(1"}}]}}]}') ..
    chunk('{"choices":[{"delta":{},"finish_reason":"length"}]}') .. "data: [DONE]\n\n"
  local m = assert(OpenRouter.provider.message(reading(wire)))
  assert(m["stop_reason"] == "max_tokens", tostring(m["stop_reason"]))
  local bad = assert(Json.object_of(m["bad_calls"]))
  local why = bad["c9"]
  assert(why is string and has(why, "not a JSON object") and has(why, "print(1"), tostring(why))
  -- Whole arguments name no bad call.
  local fine = assert(OpenRouter.provider.message(reading(chunk('{"choices":[{"delta":{"tool_calls":[{"index":0,' ..
      '"id":"c1","function":{"name":"run","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}') .. "data: [DONE]\n\n")))
  assert(fine["bad_calls"] == nil)
end

local function test_reasoning_details_come_back_with_the_message()
  local wire = chunk('{"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.text","text":"first ",' ..
      '"signature":null,"format":"anthropic-claude-v1","index":0}]}}]}') ..
    chunk('{"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.text","text":"then","signature":"sig",' ..
        '"index":0}]}}]}') ..
    chunk('{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"run","arguments":"{}"}}]},' ..
        '"finish_reason":"tool_calls"}]}') .. "data: [DONE]\n\n"
  local m = assert(OpenRouter.provider.message(reading(wire)))
  local details = assert(Json.encode(m["reasoning_details"]!))
  assert(details == '[{"format":"anthropic-claude-v1","index":0,"signature":"sig","text":"first then",' ..
      '"type":"reasoning.text"}]', details)
  -- Kept on the message with the model that wrote it, it goes back with it to that model alone.
  local messages: {Json.Value} = { { role = "user", content = "hi" },
    { role = "assistant", content = m["content"]!, reasoning_details = m["reasoning_details"]!, reasoning_model = "m/n" } }
  local other = assert(Json.encode(OpenRouter.provider.body({ model = "o/p", effort = "low", system = "", where = "",
    tools = Json.array({}), messages = messages, max_tokens = 5, stream = false })))
  assert(not has(other, "reasoning_details"), other)
  local out = assert(Json.encode(OpenRouter.provider.body({ model = "m/n", effort = "low", system = "", where = "",
    tools = Json.array({}), messages = messages, max_tokens = 5, stream = false })))
  assert(has(out, '"reasoning_details":' .. details) and has(out, '"tool_calls"'), out)
  -- The Messages API is sent each message's role and content alone.
  local Anthropic = require("cosmic.agent.anthropic")
  local sent = assert(Json.encode(Anthropic.provider.body({ model = "m", effort = "low", system = "", where = "",
    tools = Json.array({}), messages = messages, max_tokens = 5, stream = false })))
  assert(not has(sent, "reasoning_details") and has(sent, '"tool_use"'), sent)
end

local function test_reasoning_pieces_of_other_types_stay_apart()
  local wire = chunk('{"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.summary","summary":"in ",' ..
      '"index":0}]}}]}') ..
    chunk('{"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.summary","summary":"short","index":0},' ..
        '{"type":"reasoning.encrypted","data":"QUJD","index":0},{"type":"reasoning.text","text":null}]}}]}') ..
    chunk('{"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}') .. "data: [DONE]\n\n"
  local m = assert(OpenRouter.provider.message(reading(wire)))
  local details = assert(Json.encode(m["reasoning_details"]!))
  assert(details == '[{"index":0,"summary":"in short","type":"reasoning.summary"},' ..
      '{"data":"QUJD","index":0,"type":"reasoning.encrypted"},{"type":"reasoning.text"}]', details)
end

local function test_a_session_is_named_and_googles_models_are_marked_for_the_cache()
  local input: Provider.Input = { model = "google/gemini-2.5-flash", effort = "low", system = "sys", where = "here",
    tools = Json.array({}), messages = {}, max_tokens = 5, stream = true, session = "cosmic-agent-7" }
  local text = assert(Json.encode(OpenRouter.provider.body(input)))
  assert(has(text, '"session_id":"cosmic-agent-7"') and has(text, '"cache_control":{"type":"ephemeral"}'), text)
  -- Another maker caches on its own: no mark, and no session where none is kept.
  local plain = assert(Json.encode(OpenRouter.provider.body({ model = "openai/gpt-5", effort = "low", system = "sys",
    where = "", tools = Json.array({}), messages = {}, max_tokens = 5, stream = true })))
  assert(not has(plain, "cache_control") and not has(plain, "session_id"), plain)
  local gemma = assert(Json.encode(OpenRouter.provider.body({ model = "google/gemma-3-27b-it", effort = "low",
    system = "sys", where = "", tools = Json.array({}), messages = {}, max_tokens = 5, stream = true })))
  assert(not has(gemma, "cache_control"), gemma)
end

--- A reply of `text` alone, as OpenRouter streams it, having read `read` tokens of input, ended for `finish` (stop).
local function streamed_text(text: string, read: integer, finish?: string): string
  return chunk(assert(Json.encode({ id = "g", model = "x/y", choices = { { delta = { content = text },
    finish_reason = finish or "stop" } } }))) .. chunk('{"choices":[],"usage":{"prompt_tokens":' .. tostring(read) ..
        ',"completion_tokens":3,"cost":0.01}}') .. "data: [DONE]\n\n"
end

--- A session on OpenRouter whose API replies with each of `replies` in turn (a stream, or a status and body where it
--- starts with digits), the bodies it was sent, and the words shown as they streamed.
local function session_on(replies: {string}): Agent.Session, {{string: Json.Value}}, {string}
  local sent: mut {{string: Json.Value}} = {}
  local shown: mut {string} = {}
  local function send(url: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
    assert(url == "https://or.test/chat/completions", url)
    local given = opts.body
    local decoded = assert(Json.decode_object(if given is string then given else "" end))
    sent[#sent + 1] = decoded
    local reply = replies[#sent]
    if reply == nil then return nil, Failure.new("no more replies") end
    local status = reply:match("^(%d%d%d) ")
    if status ~= nil then
      return { status = math.tointeger(tonumber(status))!, headers = {}, body = Stream.from_string(reply:sub(5)) }
    end
    return { status = 200, headers = {}, body = Stream.from_string(reply) }
  end
  local s = Agent.new({ provider = OpenRouter.provider, model = "x/y", effort = "high", base_url = "https://or.test",
    sign = function(): {string: string}?, string return { authorization = "Bearer k" }, "" end, system = "sys",
    cwd = "/", send = send, tools = {} })
  s.on = function(e: Agent.Event)
    if e.kind == "delta" then shown[#shown + 1] = e.text end
  end
  return s, sent, shown
end

--- The messages of the `i`th body of `sent`, as JSON text.
local function messages_sent(sent: {{string: Json.Value}}, i: integer): string
  return (assert(Json.encode(assert(sent[i], "no request " .. tostring(i))["messages"]!)))
end

local function test_a_long_conversation_is_summed_up_and_sent_from_the_summary()
  local s, sent, shown = session_on({ streamed_text("first answer", OpenRouter.COMPACT_AT),
    streamed_text("the summary", 900), streamed_text("second answer", 400), streamed_text("third answer", 600) })
  assert(s:prompt("first question"))
  assert(#sent == 1)
  -- The next request is past the limit: a request for the summary of all of it goes first, at low effort, with no
  -- tool called and no word of it shown.
  assert(s:prompt("second question"))
  assert(#sent == 3)
  local asked = messages_sent(sent, 2)
  assert(has(asked, "first question") and has(asked, "first answer") and has(asked, "second question") and
      has(asked, "replaced by your summary"), asked)
  assert(assert(Json.encode(sent[2]!["reasoning"]!)) == '{"effort":"low"}')
  assert(not has(table.concat(shown, "|"), "the summary"), table.concat(shown, "|"))
  -- The summary goes alone in place of the conversation, and heads the reply to it.
  local alone = messages_sent(sent, 3)
  assert(has(alone, "the summary") and not has(alone, "first question") and not has(alone, "second question"), alone)
  local answer = assert(Json.encode(s.messages[4]!))
  assert(has(answer, '{"content":"the summary","type":"compaction"}') and has(answer, "second answer"), answer)
  -- A request after it sends the summary and what came since; under the limit, no summary is asked for.
  assert(s:prompt("third question"))
  assert(#sent == 4)
  local after = messages_sent(sent, 4)
  assert(not has(after, "first question") and has(after, OpenRouter.SUMMED_UP:sub(1, 30)) and
      has(after, "the summary") and has(after, "second answer") and has(after, "third question"), after)
end

local function test_a_summary_that_fails_or_is_cut_off_leaves_the_conversation_whole()
  local failing = { streamed_text("first answer", OpenRouter.COMPACT_AT + 1), '500 {"error":{"message":"down"}}',
    streamed_text("second answer", OpenRouter.COMPACT_AT + 2) }
  local cut = { streamed_text("first answer", OpenRouter.COMPACT_AT + 1), streamed_text("the summ", 900, "length"),
    streamed_text("second answer", OpenRouter.COMPACT_AT + 2) }
  for _, replies in ipairs({ failing, cut }) do
    local s, sent = session_on(replies)
    assert(s:prompt("first question"))
    local ok, why = s:prompt("second question")
    assert(ok, why)
    assert(#sent == 3)
    local whole = messages_sent(sent, 3)
    assert(has(whole, "first question") and has(whole, "second question"), whole)
    local answer = assert(Json.encode(s.messages[4]!))
    assert(not has(answer, "compaction") and has(answer, "second answer"), answer)
  end
end

local function test_a_summed_up_reply_keeps_its_calls_with_their_results()
  local messages = assert(Json.decode_array('[' ..
      '{"role":"user","content":[{"type":"text","text":"old question"}]},' ..
      '{"role":"assistant","content":[{"type":"compaction","content":null},{"type":"text","text":"old"}]},' ..
      '{"role":"assistant","content":[{"type":"compaction","content":"what came before"},' ..
      '{"type":"tool_use","id":"c1","name":"run","input":{}}]},' ..
      '{"role":"user","content":[{"type":"tool_result","tool_use_id":"c1","content":"done"}]}]'))
  local text = assert(Json.encode(OpenRouter.provider.body({ model = "x/y", effort = "low", system = "",
    where = "", tools = Json.array({}), messages = messages, max_tokens = 5, stream = true })["messages"]!))
  assert(text == '[{"content":"' .. OpenRouter.SUMMED_UP:gsub("\n", "\\n") .. 'what came before","role":"user"},' ..
      '{"content":null,"role":"assistant","tool_calls":[{"function":{"arguments":"{}","name":"run"},"id":"c1",' ..
      '"type":"function"}]},{"content":"done","role":"tool","tool_call_id":"c1"}]', text)
end

local function test_a_summary_names_the_tools_and_calls_none()
  local tools = assert(Json.decode_array('[{"name":"run","description":"d","input_schema":{"type":"object"}}]'))
  local input: Provider.Input = { model = "x/y", effort = "low", system = "sys", where = "", tools = Json.array(tools),
    messages = assert(Json.decode_array('[{"role":"user","content":"hi"}]')), max_tokens = 8000, stream = true }
  local summary = assert(OpenRouter.provider.summary)
  local text = assert(Json.encode(summary(input)))
  assert(has(text, '"tool_choice":"none"') and has(text, '"name":"run"') and has(text, "replaced by your summary"), text)
end

local function long_input(): Provider.Input
  return { model = "m/n", effort = "low", system = "sys", where = "", tools = Json.array({}),
    messages = agent_fixture.history(500, 100), max_tokens = 5, stream = true }
end

local function test_a_body_takes_the_conversation_as_it_is_and_copies_none_of_it()
  local thought: Json.Value = Json.array({ { type = "reasoning.text", text = "hm", index = 0 } })
  local messages: {Json.Value} = { { role = "user", content = "hi" },
    { role = "assistant", content = Json.array({ { type = "text", text = "so" } }), reasoning_details = thought,
      reasoning_model = "m/n" } }
  local body = OpenRouter.provider.body({ model = "m/n", effort = "low", system = "", where = "",
    tools = Json.array({}), messages = messages, max_tokens = 5, stream = false })
  local sent = assert(Json.array_of(body["messages"]))
  local said = assert(Json.object_of(sent[#sent]))
  -- The very table the conversation holds, not a copy of it: each request reads the whole conversation.
  assert(rawequal(said["reasoning_details"], thought))
  -- 1001 messages: the prompt, then a reply with a call and its result 500 times.
  local long = OpenRouter.provider.body(long_input())
  assert(#assert(Json.array_of(long["messages"])) == 1002)
end

-- Each request writes the whole conversation: at 1000 messages it took 41 ms when it copied each message and block.
local function bench_body_of_1000_messages(b: Bench.B)
  local input = long_input()
  b.reset()
  for _ = 1, b.n do
    OpenRouter.provider.body(input)
  end
end
