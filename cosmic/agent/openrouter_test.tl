--- The OpenRouter provider: the request it writes, the stream it reads, and what it says of a failure.

local Agent = require("cosmic.agent")
local agent_fixture = require("internal.build.agent_fixture")
local Bench = require("cosmic.bench")
local Compaction = require("cosmic.agent.compaction")
local Failure = require("cosmic.failure")
local type Http = require("cosmic.http")
local Json = require("cosmic.json")
local OpenRouter = require("cosmic.agent.openrouter")
local Provider = require("cosmic.agent.provider")
local Sessions = require("cosmic.agent.sessions")
local Stream = require("cosmic.stream")
local Streamed = require("cosmic.agent.stream")
local Test = require("cosmic.test")
local Tools = require("cosmic.agent.tools")

Test.policy{}

local reading = agent_fixture.reading

local function has(text: string, part: string): boolean
  return text:find(part, 1, true) ~= nil
end

--- `tokens` as the API gives the endpoints of a model whose largest takes that many.
local function endpoints(tokens: integer): string
  return (assert(Json.encode({ data = { id = "x/y", endpoints = Json.array({ { context_length = tokens // 2 },
    { context_length = tokens }, { name = "says none" } }) } })))
end

local function chunk(data: string): string
  return "data: " .. data .. "\n\n"
end

local function test_the_key_and_the_base_url_come_from_the_environment()
  local none = function(_: string): string? return nil end
  local sign, why = OpenRouter.sign(none)
  assert(sign == nil and has(tostring(why), "OPENROUTER_API_KEY"), why)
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
  -- The end of the conversation is marked for the cache.
  assert(has(text, '{"content":[{"cache_control":{"type":"ephemeral"},"text":"Error: bad","type":"text"}],' ..
      '"role":"tool","tool_call_id":"c1"}'), text)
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

local function test_media_in_a_tool_result_goes_in_a_user_message_after_the_results()
  local messages = assert(Json.decode_array('[{"role":"user","content":[' ..
      '{"type":"tool_result","tool_use_id":"c1","content":[{"type":"text","text":"a shot"},' ..
      '{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AAEC"}}]},' ..
      '{"type":"tool_result","tool_use_id":"c2","content":[{"type":"input_audio","input_audio":{"data":"AwQ=","format":"wav"}}]},' ..
      '{"type":"tool_result","tool_use_id":"c3","content":"words"},{"type":"text","text":"budget"}]}]'))
  local text = assert(Json.encode(OpenRouter.provider.body({ model = "m/n", effort = "low", system = "", where = "",
    tools = Json.array({}), messages = messages, max_tokens = 5, stream = false })["messages"]!))
  local note = "[Its images and sounds are in the user message after the tool results.]"
  assert(text == '[{"content":"a shot\\n' .. note .. '","role":"tool","tool_call_id":"c1"},' ..
      '{"content":"' .. note .. '","role":"tool","tool_call_id":"c2"},' ..
      '{"content":"words","role":"tool","tool_call_id":"c3"},' ..
      '{"content":[{"text":"budget","type":"text"},{"text":"From the result of tool call c1:","type":"text"},' ..
      '{"image_url":{"url":"data:image/png;base64,AAEC"},"type":"image_url"},' ..
      '{"text":"From the result of tool call c2:","type":"text"},' ..
      '{"input_audio":{"data":"AwQ=","format":"wav"},"type":"input_audio"}],"role":"user"}]', text)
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

--- Counts of tokens no request has are held to a size that adds up.
local function test_a_reply_with_huge_token_counts_is_read()
  for _, usage in ipairs({
      '{"prompt_tokens":10,"completion_tokens":4,"prompt_tokens_details":{"cached_tokens":9223372036854775807,"cache_write_tokens":1}}',
      '{"prompt_tokens":9223372036854775807,"completion_tokens":4,"prompt_tokens_details":{"cached_tokens":-1}}',
  }) do
    local wire = chunk('{"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}') ..
      chunk('{"choices":[],"usage":' .. usage .. "}") .. "data: [DONE]\n\n"
    local m = assert(OpenRouter.provider.message(reading(wire)))
    local text = assert(Json.encode(m))
    assert(has(text, '"output_tokens":4') and has(text, "9007199254740992"), text)
  end
end

local function test_a_stream_that_fails_says_so()
  local failed, why = OpenRouter.provider.message(reading(chunk('{"error":{"code":429,"message":"slow down"}}')))
  assert(failed == nil and tostring(why) == "the stream failed: 429: slow down", why)
  local bad = chunk('{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"run","arguments":"{"}}]},' ..
      '"finish_reason":"tool_calls"}]}') .. "data: [DONE]\n\n"
  -- Broken arguments end no request: the call keeps an empty input, and bad_calls says why, for the model.
  local told = assert(OpenRouter.provider.message(reading(bad)))
  local told_text = assert(Json.encode(told))
  assert(has(told_text, '"input":{}') and has(told_text, '"bad_calls":{"c":"its arguments are not a JSON object'),
    told_text)
  local cut, cut_why = OpenRouter.provider.message(reading(chunk('{"choices":[{"delta":{"content":"x"}}]}')))
  assert(cut == nil and tostring(cut_why) == "the stream ended before its message did", cut_why)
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
  local said: {Json.Value} = { { role = "user", content = "hello" } }
  local input: Provider.Input = { model = "google/gemini-2.5-flash", effort = "low", system = "sys", where = "here",
    tools = Json.array({}), messages = said, max_tokens = 5, stream = true, session = "cosmic-agent-7" }
  local text = assert(Json.encode(OpenRouter.provider.body(input)))
  assert(has(text, '"session_id":"cosmic-agent-7"') and has(text, '"cache_control":{"type":"ephemeral"}'), text)
  -- The system prompt alone is marked.
  assert(has(text, '{"content":"hello","role":"user"}'), text)
  -- Another maker caches on its own: no mark, and no session where none is kept.
  local plain = assert(Json.encode(OpenRouter.provider.body({ model = "openai/gpt-5", effort = "low", system = "sys",
    where = "", tools = Json.array({}), messages = said, max_tokens = 5, stream = true })))
  assert(not has(plain, "cache_control") and not has(plain, "session_id"), plain)
  -- Anthropic's models have the end of the conversation marked too, on its last part.
  local claude: Provider.Input = { model = "anthropic/claude-haiku-4.5", effort = "low", system = "sys", where = "",
    tools = Json.array({}), messages = assert(Json.decode_array('[{"role":"user","content":[' ..
        '{"type":"text","text":"first"}]},{"role":"assistant","content":"yes"},{"role":"user","content":[' ..
        '{"type":"text","text":"look"},{"type":"image","source":{"type":"url","url":"https://x.example/a.png"}}]}]')),
    max_tokens = 5, stream = true }
  local MARK <const> = '"cache_control":{"type":"ephemeral"}'
  local asked = OpenRouter.provider.body(claude)
  local whole = assert(Json.encode(asked))
  assert(asked["cache_control"] == nil and has(whole, '{"content":"first","role":"user"}'), whole)
  assert(has(whole, '{' .. MARK .. ',"image_url":{"url":"https://x.example/a.png"},"type":"image_url"}'), whole)
  local _, marks = whole:gsub('"cache_control"', "")
  assert(marks == 2, whole)
  local gemma = assert(Json.encode(OpenRouter.provider.body({ model = "google/gemma-3-27b-it", effort = "low",
    system = "sys", where = "", tools = Json.array({}), messages = said, max_tokens = 5, stream = true })))
  assert(not has(gemma, "cache_control"), gemma)
end

local function test_the_mark_is_on_the_last_words_the_model_did_not_write()
  local MARKED <const> = '"content":[{"cache_control":{"type":"ephemeral"},"text":"%s","type":"text"}]'
  local function sent(messages: string): string
    local given = assert(Json.decode_array(messages))
    local before = assert(Json.encode(Json.array(given)))
    local text = assert(Json.encode(OpenRouter.provider.body({ model = "anthropic/claude-haiku-4.5", effort = "low",
      system = "", where = "", tools = Json.array({}), messages = given, max_tokens = 5, stream = true })))
    assert(assert(Json.encode(Json.array(given))) == before, "the conversation is left as it was")
    local _, marks = text:gsub('"cache_control"', "")
    assert(marks == 1, text)
    return text
  end
  local function marks(messages: string, words: string)
    local text = sent(messages)
    assert(has(text, (MARKED:format(words))), text)
  end
  marks('[{"role":"user","content":"plain"}]', "plain")
  marks('[{"role":"user","content":"asked"},{"role":"assistant","content":"said"}]', "asked")
  -- An empty result is passed over.
  marks('[{"role":"user","content":"asked"},{"role":"assistant","content":[{"type":"tool_use","id":"c1","name":"run",' ..
      '"input":{}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"c1","content":""}]}]', "asked")
  -- A summary is the user's words, where nothing came since.
  local summed = sent('[{"role":"assistant","content":[{"type":"compaction",' ..
      '"content":"SUM"},{"type":"text","text":"ok"}]}]')
  assert(has(summed, 'SUM","type":"text"}]'), summed)
end

local function equal(got: string, want: string)
  assert(got == want, got .. " is not " .. want)
end

local function test_a_prefix_told_as_read_and_written_counts_once()
  local function usage_of(model: string, read: integer, written: integer): string
    local wire = chunk('{"model":"' .. model .. '","choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}') ..
      chunk('{"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":1,"prompt_tokens_details":{' ..
          '"cached_tokens":' .. tostring(read) .. ',"cache_write_tokens":' .. tostring(written) .. '}}}') ..
      "data: [DONE]\n\n"
    local usage = Json.object_of(assert(OpenRouter.provider.message(reading(wire)))["usage"])
    assert(usage ~= nil)
    return ("%s %s %s"):format(tostring(usage["input_tokens"]), tostring(usage["cache_read_input_tokens"]),
      tostring(usage["cache_creation_input_tokens"]))
  end
  -- As Gemini tells the request that makes its cache.
  equal(usage_of("google/gemini-2.5-flash", 90, 90), "10 90 0")
  equal(usage_of("google/gemini-2.5-flash", 40, 40), "60 40 0")
  -- More than the whole prompt can only overlap.
  equal(usage_of("google/gemini-2.5-flash", 90, 40), "10 90 0")
  -- Another maker's are apart, alike or not.
  equal(usage_of("anthropic/claude-haiku-4.5", 30, 30), "40 30 30")
  equal(usage_of("anthropic/claude-haiku-4.5", 60, 30), "10 60 30")
end

local function test_a_model_that_stops_with_an_error_says_the_providers_reason()
  local wire = chunk('{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{"}}]},"finish_reason":"error",' ..
      '"native_finish_reason":"MALFORMED_FUNCTION_CALL"}]}')
  local m, why = OpenRouter.provider.message(reading(wire .. "data: [DONE]\n\n"))
  assert(m == nil and has(tostring(why), "stopped with an error (MALFORMED_FUNCTION_CALL)"), why)
  -- What it used, where it says so, comes with why, so that it is counted.
  local told = assert(OpenRouter.provider.message(reading(wire ..
      chunk('{"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":90,"cost":0.01}}') .. "data: [DONE]\n\n")))
  assert(told["failed"] == tostring(why) and told["content"] == nil)
  assert(has(assert(Json.encode(told["usage"]!)), '"cost":0.01') and has(assert(Json.encode(told["usage"]!)), '"output_tokens":90'))
end

--- A reply of `text` alone, as OpenRouter streams it, having read `read` tokens of input, ended for `finish` (stop).
local function streamed_text(text: string, read: integer, finish?: string): string
  return chunk(assert(Json.encode({ id = "g", model = "x/y", choices = { { delta = { content = text },
    finish_reason = finish or "stop" } } }))) .. chunk('{"choices":[],"usage":{"prompt_tokens":' .. tostring(read) ..
        ',"completion_tokens":3,"cost":0.01}}') .. "data: [DONE]\n\n"
end

--- A streamed reply that calls SAY with `text`, having read `read` tokens.
local function streamed_call(text: string, read: integer): string
  return chunk(assert(Json.encode({ id = "g", model = "x/y", choices = { { delta = { tool_calls = { { index = 0, id = "c1",
    ["function"] = { name = "say", arguments = assert(Json.encode({ text = text })) } } } },
    finish_reason = "tool_calls" } } }))) .. chunk('{"choices":[],"usage":{"prompt_tokens":' .. tostring(read) ..
        ',"completion_tokens":3}}') .. "data: [DONE]\n\n"
end

--- A session on OpenRouter whose API replies with each of `replies` in turn (a stream, or a status and body where it
--- starts with digits), the bodies it was sent, and the words shown as they streamed. The API says the model takes
--- `context` tokens, and nothing where that is nil. `reply_to`, where given, makes each reply from the body instead.
local function session_on(replies: {string}, context?: integer, tools?: {Tools.Tool},
                          messages?: {Json.Value}, reply_to?: function(body: {string: Json.Value}): string):
    Agent.Session, {{string: Json.Value}}, {string}
  local sent: mut {{string: Json.Value}} = {}
  local shown: mut {string} = {}
  -- The context is asked for once a session, and again after a refusal that does not name it.
  local asked, unnamed = 0, false
  local function send(url: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
    if url == "https://or.test/models/x/y/endpoints" then
      asked = asked + 1
      assert((asked == 1 or unnamed) and opts.method == "GET" and assert(opts.headers)["authorization"] == "Bearer k")
      if context == nil then
        return { status = 404, headers = {}, body = Stream.from_string("{}") }
      end
      return { status = 200, headers = {}, body = Stream.from_string(endpoints(context)) }
    end
    assert(url == "https://or.test/chat/completions", url)
    local given = opts.body
    local decoded = assert(Json.decode_object(if given is string then given else "" end))
    sent[#sent + 1] = decoded
    local reply = if reply_to ~= nil then reply_to(decoded) else replies[#sent] end
    if reply == nil then return nil, Failure.new("no more replies") end
    local status = reply:match("^(%d%d%d) ")
    if status ~= nil then
      if has(reply, "past the maximum context length") or has(reply, "length is exceeded") then
        unnamed = true
      end
      return { status = math.tointeger(tonumber(status))!, headers = {}, body = Stream.from_string(reply:sub(5)) }
    end
    return { status = 200, headers = {}, body = Stream.from_string(reply) }
  end
  local s = Agent.new({ provider = OpenRouter.provider, model = "x/y", effort = "high", base_url = "https://or.test",
    sign = function(): ({string: string}) | (nil, Failure) return { authorization = "Bearer k" } end, system = "sys",
    cwd = "/", send = send, tools = tools or {},
    messages = messages })
  s.on = function(e: Agent.Event)
    if e.kind == "delta" then shown[#shown + 1] = e.text end
  end
  return s, sent, shown
end

--- The messages of the `i`th body of `sent`, as JSON text.
local function messages_sent(sent: {{string: Json.Value}}, i: integer): string
  return (assert(Json.encode(assert(sent[i], "no request " .. tostring(i))["messages"]!)))
end

--- The stream of a model that fails, after `text`, as its finish reason says.
local function failed_stream(text: string): string
  return chunk('{"choices":[{"delta":{"content":"' .. text .. '"},"finish_reason":"error"}]}') .. "data: [DONE]\n\n"
end

--- A model that fails before any word or call is asked once more, and no more than once in a row.
local function test_a_model_that_fails_having_said_nothing_is_asked_once_more()
  local empty = failed_stream("")
  local s, sent = session_on({ empty, streamed_text("an answer", 10) })
  local requests: mut {string} = {}
  s.on = function(e: Agent.Event)
    if e.kind == "request" then requests[#requests + 1] = e.request.error or "" end
  end
  assert(s:prompt("a question"))
  assert(#sent == 2 and messages_sent(sent, 1) == messages_sent(sent, 2), "the same request goes again")
  assert(#s.messages == 2 and #requests == 2 and has(requests[1]!, "stopped with an error") and requests[2] == "")

  -- An error told in the stream, as OpenRouter does where a provider breaks off.
  local broke = chunk('{"error":{"code":502,"message":"Provider disconnected"},' ..
      '"choices":[{"delta":{"content":""},"finish_reason":"error"}]}')
  local t, t_sent = session_on({ broke, empty, streamed_text("an answer", 10) })
  local twice, twice_why = t:prompt("a question")
  assert(not twice and #t_sent == 2 and has(tostring(twice_why), "stopped with an error"), twice_why)

  -- A reply that said something was shown: it is not asked for again.
  local u, u_sent = session_on({ failed_stream("wo"), streamed_text("an answer", 10) })
  local whole, whole_why = u:prompt("a question")
  assert(not whole and #u_sent == 1 and has(tostring(whole_why), "stopped with an error"), whole_why)

  -- Nor is one that began a call.
  local half = chunk('{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"say","arguments":"{"}}]},' ..
      '"finish_reason":"error"}]}')
  local c, c_sent = session_on({ half, streamed_text("an answer", 10) }, nil, { agent_fixture.SAY })
  assert(not c:prompt("a question") and #c_sent == 1)

  -- A reply between them, and each of two failures is asked once more.
  local r, r_sent = session_on({ empty, streamed_call("x", 10), empty, streamed_text("an answer", 10) }, nil,
    { agent_fixture.SAY })
  assert(r:prompt("a question"))
  assert(#r_sent == 4)

  -- What the failed request used counts: where it spent the budget, the turn ends with why it failed.
  local dear = chunk('{"choices":[{"delta":{"content":""},"finish_reason":"error"}]}') ..
    chunk('{"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":90,"cost":0.01}}') .. "data: [DONE]\n\n"
  local budgets: {Agent.Budget} = { { turns = 1 }, { cost = 0.005 }, { tokens = 100 } }
  for _, budget in ipairs(budgets) do
    local v, v_sent = session_on({ dear, streamed_text("an answer", 10) })
    v.budget = budget
    local ok, why = v:prompt("a question")
    assert(not ok and #v_sent == 1 and has(tostring(why), "stopped with an error"), why)
  end

  -- The user's stop as it failed ends the turn, unasked.
  local w, w_sent = session_on({ empty, streamed_text("an answer", 10) })
  w.stopping = function(): boolean return #w_sent > 0 end
  assert(not w:prompt("a question") and #w_sent == 1 and w.stopped)
end

local function test_a_long_conversation_is_summed_up_and_sent_from_the_summary()
  local s, sent, shown = session_on({ streamed_text("first answer", OpenRouter.COMPACT_AT),
    streamed_text("the summary", 900), streamed_text("second answer", 400), streamed_text("third answer", 600) })
  assert(s:prompt("first question"))
  assert(#sent == 1)
  -- The next request is past the limit: a request for the summary of what came before the new prompt goes first, at low
  -- effort, with no tool called and no word of it shown.
  local summaries: mut {boolean} = {}
  local on = s.on
  s.on = function(e: Agent.Event)
    if e.kind == "request" then summaries[#summaries + 1] = e.request.summary == true end
    if on ~= nil then on(e) end
  end
  assert(s:prompt("second question"))
  assert(#sent == 3)
  -- The request for the summary says that it is one, and the turn's own does not.
  assert(#summaries == 2 and summaries[1] and not summaries[2])
  local asked = messages_sent(sent, 2)
  assert(has(asked, "first question") and has(asked, "first answer") and not has(asked, "second question") and
      has(asked, "replaced by your summary"), asked)
  assert(assert(Json.encode(sent[2]!["reasoning"]!)) == '{"effort":"low"}')
  assert(not has(table.concat(shown, "|"), "the summary"), table.concat(shown, "|"))
  -- The summary goes in place of what it covers, the new prompt whole after it, and is kept before the reply.
  local after = messages_sent(sent, 3)
  local headed = '{"content":"' .. Compaction.SUMMED_UP:gsub("\n", "\\n") ..
    'the summary","role":"user"},{"content":"second question","role":"user"}'
  assert(has(after, '"role":"system"},' .. headed .. "]"), after)
  local answer = assert(Json.encode(s.messages[4]!))
  assert(has(answer, '{"content":"the summary","type":"compaction"}') and has(answer, '"carried":1'), answer)
  assert(has(assert(Json.encode(s.messages[5]!)), "second answer") and #s.messages == 5)
  -- A request after it sends the same, so the cache holds it, and what came since; under the limit, no summary is
  -- asked for.
  assert(s:prompt("third question"))
  assert(#sent == 4)
  local third = messages_sent(sent, 4)
  local rest = ',{"content":"second answer","role":"assistant"},{"content":"third question","role":"user"}]'
  assert(has(third, '"role":"system"},' .. headed .. rest), third)
  -- A session gone on with sends it too, and so does one that goes on with the Messages API.
  local again, again_sent = session_on({ streamed_text("fourth answer", 700) }, nil, nil, s.messages)
  assert(again:prompt("fourth question"))
  local fourth = messages_sent(again_sent, 1)
  assert(has(fourth, headed) and has(fourth, "fourth question") and not has(fourth, "first question"), fourth)
  local k = agent_fixture.kept({ agent_fixture.text_reply("ok") }, s.messages)
  assert(k.session:prompt("fifth question"))
  local direct = agent_fixture.said(k.api, 1)
  assert(has(direct, "[" .. headed .. ",") and not has(direct, "carried"), direct)
end

local function test_a_model_of_a_small_context_is_summed_up_before_it_overflows()
  assert(Compaction.at(OpenRouter.COMPACT_AT, 64000) == 38400 and Compaction.at(OpenRouter.COMPACT_AT) == OpenRouter.COMPACT_AT)
  assert(Compaction.at(OpenRouter.COMPACT_AT, 1000000) == 150000)
  local s, sent = session_on({ streamed_text("first answer", 38400), streamed_text("the summary", 900),
    streamed_text("second answer", 400), streamed_text("third answer", 500) }, 64000)
  assert(s:prompt("first question"))
  assert(s.context == 64000)
  -- A reply may take a quarter of the context, so the input and it fit.
  assert(sent[1]!["max_tokens"] == 16000)
  assert(s:prompt("second question"))
  assert(#sent == 3 and has(messages_sent(sent, 2), "replaced by your summary"))
  assert(s:prompt("third question"))
  assert(#sent == 4)
end

local function test_a_tool_result_that_passes_the_limit_is_sent_whole_after_a_summary()
  -- 9000 bytes are about 3000 tokens: with the 10003 read and written they pass three fifths of 20000.
  local said = string.rep("x", 9000)
  local s, sent = session_on({ streamed_text("first answer", 9000), streamed_call(said, 10000),
    streamed_text("the summary", 900), streamed_text("done", 4000), streamed_text("more", 4100) }, 20000,
    { agent_fixture.SAY })
  assert(s:prompt("first question"))
  local ok, why = s:prompt("second question")
  assert(ok, why)
  assert(#sent == 4 and sent[3]!["max_tokens"] == 5000)
  local asked = messages_sent(sent, 3)
  assert(has(asked, "replaced by your summary") and has(asked, "second question") and not has(asked, "xxx"), asked)
  -- The call and its result stay a pair, and whole.
  local after = messages_sent(sent, 4)
  assert(has(after, "the summary") and has(after, '"tool_calls"') and has(after, '"content":"' .. said .. '"') and
      not has(after, "second question"), after)
  assert(s:prompt("third question"))
  local later = messages_sent(sent, 5)
  assert(has(later, after:sub(1, -2)) and has(later, "done") and has(later, "third question"), later)
end

local function test_two_large_steps_in_a_row_are_each_summed_up()
  -- The step the first summary left out is what the second covers, with that summary.
  local one, two = string.rep("x", 30000), string.rep("y", 30000)
  local s, sent = session_on({ streamed_text("first answer", 16000), streamed_call("x", 17000),
    streamed_text("summary one", 900), streamed_call("y", 13000), streamed_text("summary two", 900),
    streamed_text("done", 12000), streamed_text("more", 12100) }, 32000, { agent_fixture.SAY })
  assert(s:prompt("first question"))
  s.tools = { { ...agent_fixture.SAY, run = function(input: Tools.Object, _: Tools.Context): Tools.Result
    local text = input["text"]
    return { text = if text is string then text:rep(30000) else "" end, is_error = false }
  end } }
  local ok, why = s:prompt("second question")
  assert(ok, why)
  assert(#sent == 6, tostring(#sent))
  local asked = messages_sent(sent, 5)
  assert(has(asked, "summary one") and has(asked, one) and not has(asked, two) and
      not has(asked, "first question") and has(asked, "replaced by your summary"), asked:sub(1, 400))
  local after = messages_sent(sent, 6)
  assert(has(after, "summary two") and not has(after, "summary one") and has(after, two) and
      not has(after, one), after:sub(1, 400))
  assert(s:prompt("third question"))
  local later = messages_sent(sent, 7)
  assert(has(later, after:sub(1, -2)) and has(later, "third question"), later:sub(1, 400))
end

local function test_a_summary_takes_what_room_the_context_leaves()
  local s, sent = session_on({ streamed_text("first answer", 29000), streamed_text("the summary", 900),
    streamed_text("second answer", 400) }, 32000)
  assert(s:prompt("first question"))
  assert(s:prompt("second question"))
  local most = Json.integer_of(sent[2]!["max_tokens"])!
  assert(#sent == 3 and most > 2000 and most + 29000 < 32000, tostring(most))
end

local function test_a_summary_with_no_usage_after_it_is_not_asked_for_twice()
  local bare = chunk('{"choices":[{"delta":{"content":"hm"},"finish_reason":"stop"}]}') .. "data: [DONE]\n\n"
  local s, sent = session_on({ streamed_text("first answer", 38400), streamed_text("the summary", 900), bare,
    streamed_text("third answer", 500) }, 64000)
  assert(s:prompt("first question") == true and s:prompt("second question") == true and s:prompt("third question") == true)
  assert(#sent == 4, tostring(#sent))
end

local function test_a_summary_that_spends_the_budget_is_kept_by_one_reply()
  local s, sent = session_on({ streamed_text("first answer", 38400), streamed_text("the summary", 900),
    streamed_text("second answer", 400), streamed_text("third answer", 500) }, 64000)
  assert(s:prompt("first question"))
  s.budget = { cost = 0.005 }
  local ok, why = s:prompt("second question")
  assert(ok, why)
  assert(#sent == 3 and has(assert(Json.encode(s.messages[4]!)), "the summary"))
  -- The next turn does not pay for the summary again.
  assert(s:prompt("third question"))
  assert(#sent == 4)
end

local function test_a_failed_summary_that_spends_the_budget_ends_the_turn()
  local s, sent = session_on({ streamed_text("first answer", 38400), streamed_text("cut", 900, "length") }, 64000)
  assert(s:prompt("first question"))
  s.budget = { cost = 0.005 }
  local ok, why = s:prompt("second question")
  assert(not ok and has(tostring(why), Agent.BUDGET_SPENT) and s.spent, why)
  -- The whole conversation is not sent once more.
  assert(#sent == 2, tostring(#sent))
end

--- A provider that takes `context` tokens, `max_tokens` too, at 4 bytes a token, and refuses more; a tool's result with
--- no call before it fails. Its first `failing` summaries are cut off, and so is one with room for under 5000 tokens; each
--- reply is `text` and calls no tool.
local function strict(context: integer, failing: integer, text: string): function(body: {string: Json.Value}): string
  local summaries = 0
  return function(body: {string: Json.Value}): string
    local messages = assert(Json.array_of(body["messages"]))
    local called = false
    for _, item in ipairs(messages) do
      local message = assert(Json.object_of(item))
      assert(message["role"] ~= "tool" or called, "a result without its call")
      called = message["tool_calls"] ~= nil
    end
    local said = assert(Json.encode(body["messages"]!))
    local read, most = #said // 4, Json.integer_of(body["max_tokens"])!
    if read + most > context then
      return '400 {"error":{"message":"This is past the maximum context length"}}'
    end
    if not has(said, "replaced by your summary") then return streamed_text(text, read) end
    summaries = summaries + 1
    if summaries <= failing or most < 5000 then return streamed_text("cut", read, "length") end
    return streamed_text("summary " .. tostring(summaries), read)
  end
end

local function test_a_session_whose_context_is_full_goes_on_after_two_failed_summaries()
  local s, sent = session_on({}, 64000, nil, nil, strict(64000, 2, "ok"))
  -- Each prompt is 16000 tokens: the summaries asked for at the third and fourth are cut off, and the context is full.
  for _ = 1, 4 do
    local _, _ = s:prompt(string.rep("word ", 12800))
  end
  local ok, why = s:prompt("go on")
  assert(ok, why)
  assert(has(messages_sent(sent, #sent), "replaced by this summary"))
end

local function test_a_summary_of_little_makes_room_for_a_long_prompt()
  -- 12000 tokens, then a prompt that fits a context of 200000 only without them.
  local s, sent = session_on({}, 200000, nil, nil, strict(200000, 0, "ok"))
  assert(s:prompt(string.rep("word ", 9600)))
  local ok, why = s:prompt(string.rep("word ", 149600))
  assert(ok, why)
  assert(#sent == 3 and has(messages_sent(sent, 2), "replaced by your summary"), tostring(#sent))
end

local function test_a_long_summary_is_not_summed_up_again_alone()
  -- A summary of 12000 tokens, two short prompts, and one of 160000: a second would cover little but the first.
  local s, sent = session_on({ streamed_text("first", 160000), streamed_text(string.rep("word ", 7200), 100),
    streamed_text("second", 12000), streamed_text("third", 12010), streamed_text("fourth", 172000) }, 200000)
  assert(s:prompt(string.rep("word ", 90000)))
  assert(s:prompt("go") and #sent == 3)
  assert(s:prompt("go on") and s:prompt(string.rep("word ", 96000)))
  assert(#sent == 5 and not has(messages_sent(sent, 5), "replaced by your summary"), tostring(#sent))
end

local function test_a_summary_is_16000_tokens_where_the_context_has_the_room()
  -- Of a context of 64000 tokens it is 8000 (below): more leaves the conversation too little.
  for context, most in pairs({ [128000] = 16000, [1000000] = 16000, [96000] = 12000, [32000] = 8000 }) do
    local s, sent = session_on({}, context, { agent_fixture.SAY }, agent_fixture.history(20, math.min(context, 200000) // 12),
      strict(context, 0, "done"))
    assert(s:prompt("go on"))
    assert(has(messages_sent(sent, 1), "replaced by your summary") and sent[1]!["max_tokens"] == most,
      tostring(context) .. " " .. tostring(sent[1]!["max_tokens"]))
  end
end

local function test_a_summary_leaves_out_the_newest_steps_that_leave_it_no_room()
  -- 60000 tokens of 64000: a whole summary of them does not fit.
  local s, sent = session_on({}, 64000, { agent_fixture.SAY }, agent_fixture.history(20, 6000),
    strict(64000, 0, "done"))
  local ok, why = s:prompt("go on")
  assert(ok, why)
  assert(#sent == 2 and sent[1]!["max_tokens"] == 8000)
  -- The steps it left out are sent whole after it, each call with its result.
  local kept = messages_sent(sent, 2)
  assert(has(kept, "summary 1") and has(kept, '"id":"t20"') and has(kept, "go on") and not has(kept, '"id":"t1"'))
  assert(not has(messages_sent(sent, 1), '"id":"t20"'))
  -- A later request sends the same, and what came since; so does a session gone on with.
  assert(s:prompt("and on"))
  assert(has(messages_sent(sent, 3), kept:sub(1, -2)))
  local again, again_sent = session_on({}, 64000, { agent_fixture.SAY }, s.messages, strict(64000, 0, "done"))
  assert(again:prompt("still on"))
  assert(has(messages_sent(again_sent, #again_sent), "summary"))
end

local function test_a_history_past_the_context_is_summed_up_in_parts()
  -- About 180000 tokens.
  local s, sent = session_on({}, 64000, { agent_fixture.SAY }, agent_fixture.history(60, 6000),
    strict(64000, 0, "done"))
  local ok, why = s:prompt("go on")
  assert(ok, why)
  -- Each summary after the first covers the one before it.
  assert(#sent > 3 and has(messages_sent(sent, 2), "summary 1") and has(messages_sent(sent, 3), "summary 2"))
  local last = messages_sent(sent, #sent)
  assert(has(last, "summary " .. tostring(#sent - 1)) and not has(last, "summary 1\""))
end

local function test_a_new_summary_replaces_one_that_heads_a_message_it_leaves_out()
  -- The last summary heads the reply at 42, and left out the ten messages before it.
  local head: Json.Value = { role = "assistant", carried = 10, content = Json.array({
    { type = "compaction", content = "the old summary" }, { type = "text", text = "the reply it heads" } }) }
  local messages: mut {Json.Value} = {}
  for _, message in ipairs(agent_fixture.history(20, 6000)) do
    messages[#messages + 1] = message
  end
  messages[#messages + 1] = head
  for _, message in ipairs(agent_fixture.history(8, 6000)) do
    messages[#messages + 1] = message
  end
  local s, sent = session_on({ streamed_text("the new summary", 900), streamed_text("done", 900) }, 64000,
    { agent_fixture.SAY }, messages)
  -- So the next covers few steps, and stops before that reply.
  s.summary_failures = 2
  local ok, why = s:prompt("go on")
  assert(ok, why)
  assert(has(messages_sent(sent, 1), "the old summary") and not has(messages_sent(sent, 1), "the reply it heads"))
  local last = messages_sent(sent, #sent)
  assert(has(last, "the reply it heads") and has(last, "the new summary") and not has(last, "the old summary"),
    last:sub(1, 400))
end

local function test_a_refused_request_goes_again_after_a_summary()
  -- By the count here the request fits, with room for a reply; the provider says that it does not.
  local s, sent = session_on({ streamed_text("first answer", 38000),
    '400 {"error":{"message":"maximum context length is 38000 tokens"}}', streamed_text("the summary", 900),
    streamed_text("second answer", 500) }, 64000)
  assert(s:prompt("first question"))
  local ok, why = s:prompt(string.rep("w", 1200))
  assert(ok, why)
  assert(#sent == 4 and has(messages_sent(sent, 4), "the summary") and not s.refused)
end

local function test_a_model_that_takes_less_than_is_said_is_summed_up_once_it_refuses()
  -- The API says 400000 tokens, and the server that replies takes 64000.
  local s = session_on({}, 400000, { agent_fixture.SAY }, agent_fixture.history(17, 6000), strict(64000, 0, "done"))
  assert(s:prompt("go on"))
  local ok, why = s:prompt(string.rep("word ", 8000))
  assert(ok, why)
  -- So is a session that a new process goes on with, whose summary is refused first.
  local late, late_sent = session_on({}, 128000, { agent_fixture.SAY }, agent_fixture.history(5, 24000),
    strict(64000, 0, "done"))
  local late_ok, late_why = late:prompt("go on")
  assert(late_ok, late_why)
  assert(has(messages_sent(late_sent, 1), "replaced by your summary"))
  -- A refusal for another reason is no reason to sum up.
  local bad, bad_sent = session_on({ streamed_text("first answer", 30000), '400 {"error":{"message":"bad effort"}}' },
    64000)
  assert(bad:prompt("first question") == true and not bad:prompt("second question"))
  assert(#bad_sent == 2 and not bad.refused)
  -- Nor is one of another limit, which a summary would not help.
  local most, most_sent = session_on({ streamed_text("first answer", 30000),
    '400 {"error":{"message":"max_tokens is too large: 32000. This model supports at most 16384 completion tokens"}}' },
    128000)
  assert(most:prompt("first question") == true and not most:prompt("second question") and #most_sent == 2)
end

local function test_a_refusal_as_too_long_lowers_the_next_max_tokens()
  -- What the model takes is not known, and the refusal does not say.
  local s, sent = session_on({}, nil, nil, nil, strict(16000, 0, "done"))
  local ok, why = s:prompt("hello")
  assert(ok, why)
  assert(sent[1]!["max_tokens"] == 32000)
  for i = 2, #sent do
    assert(Json.integer_of(sent[i]!["max_tokens"])! < Json.integer_of(sent[i - 1]!["max_tokens"])!)
  end
  -- That was a guess, for the turn alone: the next finds out anew.
  assert(s:prompt("again") == true and #sent == 4 and sent[3]!["max_tokens"] == 32000 and not s.refused)
  -- One that the refusal names is taken at its word.
  for _, said in ipairs({ "This endpoint's maximum context length is 16,000 tokens. However, you requested 32010 tokens",
      "prompt is too long: 32010 tokens > 16000 maximum",
      "input length and `max_tokens` exceed context limit: 10 + 32000 > 16000",
      "the request exceeds the available context size (16000 tokens)", "it has a context window of 16000",
      "The prompt is too long: 32010, model maximum context length: 16000",
      "`inputs` tokens + `max_new_tokens` must be <= 16000. Given: 10 `inputs` tokens" }) do
    local named, named_sent = session_on({ "400 " .. assert(Json.encode({ error = { message = said } })),
      streamed_text("done", 10), streamed_text("done", 10) })
    local named_ok, named_why = named:prompt("hello")
    assert(named_ok, said .. ": " .. tostring(named_why))
    assert(named.context == 16000 and #named_sent == 2 and named_sent[2]!["max_tokens"] == 4000, said)
    -- It holds in the next turn too.
    assert(named:prompt("again") == true and #named_sent == 3 and named_sent[3]!["max_tokens"] == 4000, said)
  end
end

local function test_a_refusal_for_the_credit_left_asks_for_a_shorter_reply()
  local function no_credit(afford: string): string
    return '402 {"error":{"message":"This request requires more credits, or fewer max_tokens. You requested up to ' ..
      '32000 tokens' .. afford .. '","code":402}}'
  end
  for afford, most in pairs({ [", but can only afford 6174."] = 6174, [", but can only afford 20000."] = 8000, [""] = 8000 }) do
    local s, sent = session_on({ no_credit(afford), streamed_call("x", 10), streamed_text("done", 10),
      streamed_text("more", 10) }, nil, { agent_fixture.SAY })
    local ok, why = s:prompt("hello")
    assert(ok, why)
    -- The refused request is no turn's, and the rest of the turn asks for as little.
    assert(#sent == 3 and sent[1]!["max_tokens"] == 32000 and sent[2]!["max_tokens"] == most and
        sent[3]!["max_tokens"] == most, afford)
    -- Credit may have been added since: the next turn asks for a whole reply.
    assert(s:prompt("again") == true and sent[4]!["max_tokens"] == 32000)
  end
  -- Less credit left: shorter once more.
  local s, sent = session_on({ no_credit(""), no_credit(", but can only afford 2500."), streamed_text("done", 10) })
  assert(s:prompt("hello") == true and sent[3]!["max_tokens"] == 2500)
  -- It goes down as the turn spends, however many steps that takes.
  local steps: mut {string} = {}
  for left = 7000, 3000, -1000 do
    steps[#steps + 1] = no_credit(", but can only afford " .. tostring(left) .. ".")
    steps[#steps + 1] = streamed_call("x", 10)
  end
  steps[#steps + 1] = streamed_text("cut", 10, "length")
  local long, long_sent = session_on(steps, nil, { agent_fixture.SAY })
  local ended, end_why = long:prompt("hello")
  assert(not ended and #long_sent == 11 and long_sent[11]!["max_tokens"] == 3000, end_why)
  assert(tostring(end_why) == "the reply ran past max_tokens, which a refusal for the credit left lowered to 3000", end_why)
  -- Too little for any reply, or the same refusal again: the turn ends and says so.
  for _, replies in ipairs({ { no_credit(", but can only afford 1500.") }, { no_credit(""), no_credit("") } }) do
    local poor, poor_sent = session_on(replies)
    local ok, why = poor:prompt("hello")
    assert(not ok and #poor_sent == #replies and has(tostring(why), "too little credit"), why)
  end
end

local function test_a_refusal_whose_number_is_no_context_is_not_believed()
  for _, said in ipairs({ "maximum context length of 20k tokens", "a context window of 1M tokens", "context length is 12" }) do
    local s = session_on({ '400 {"error":{"message":"' .. said .. '"}}', streamed_text("done", 10) })
    assert(s:prompt("hello"))
    assert(s.context! > 15000, said)
  end
end

local function test_what_is_guessed_of_a_server_that_refuses_all_is_gone_the_next_turn()
  local down = true
  local s, sent = session_on({}, 200000, { agent_fixture.SAY }, agent_fixture.history(200, 1200),
    function(_: {string: Json.Value}): string
      if down then return '400 {"error":{"message":"the context length is exceeded"}}' end
      return streamed_text("done", 20000)
    end)
  assert(not s:prompt("hello") and #sent < 15, tostring(#sent))
  assert(s.context! >= 4000)
  down = false
  local before = #sent
  local ok, why = s:prompt("go on")
  assert(ok, why)
  assert(s.context == 200000 and #sent <= before + 3, tostring(#sent - before))
  -- A limit of the reply alone is no context.
  local most = session_on({ '400 {"error":{"message":"`max_new_tokens` must be <= 4096"}}' }, 200000)
  assert(not most:prompt("hello") and most.context == 200000)
end

local function test_a_turn_asks_for_a_shorter_reply_a_few_times_at_most()
  -- Each refusal names a little less.
  local takes = 60000
  local s, sent = session_on({}, nil, nil, nil, function(_: {string: Json.Value}): string
    takes = takes - 40
    return '400 {"error":{"message":"maximum context length is ' .. tostring(takes) .. ' tokens"}}'
  end)
  assert(not s:prompt("hello") and #sent == 4, tostring(#sent))
end

local function test_a_refused_summary_asks_for_fewer_tokens_the_next_time()
  -- The API says 40000 tokens, and the server that replies takes 28000: a step of 21000 leaves a summary of it 7000.
  local s, sent = session_on({}, 40000, nil, { { role = "user", content = string.rep("word", 21000) },
    { role = "assistant", content = "read" } }, strict(28000, 0, "done"))
  local ok, why = s:prompt("go on")
  assert(ok, why)
  local first, second = Json.integer_of(sent[1]!["max_tokens"])!, Json.integer_of(sent[2]!["max_tokens"])!
  assert(has(messages_sent(sent, 1), "replaced by your summary") and has(messages_sent(sent, 2), "replaced by your summary"))
  assert(second < first, tostring(first) .. " " .. tostring(second))
end

--- Each prompt of `cosmic agent ask --continue` is a process of its own, and its summary may spend the budget.
local function test_a_summary_that_no_request_could_follow_is_kept_for_the_next_turn()
  local provider = strict(64000, 0, "done")
  local messages: {Json.Value} = agent_fixture.history(60, 6000)
  local turns, ok = 0, false
  while not ok and turns < 8 do
    turns = turns + 1
    local s, sent = session_on({}, 64000, { agent_fixture.SAY }, messages, provider)
    s.budget = { cost = 0.005 }
    ok = s:prompt("go on") == true
    -- One summary a turn, and no request that would not fit.
    assert(#sent == 1 or ok, tostring(#sent))
    messages = s.messages
  end
  assert(ok and turns < 8, tostring(turns))
end

local function test_a_summary_is_kept_over_a_request_that_fails()
  local s, sent = session_on({ streamed_text("first answer", 38400), streamed_text("the summary", 900), "503 {}",
    streamed_text("third answer", 500) }, 64000)
  assert(s:prompt("first question"))
  assert(not s:prompt("second question"))
  assert(s:prompt("third question"))
  assert(#sent == 4)
  local last = messages_sent(sent, 4)
  assert(has(last, "the summary") and has(last, "second question") and has(last, "third question") and
      not has(last, "first question"), last)
  -- A turn that ended after a summary is taken up again as any other is.
  local ended, ended_sent = session_on({ streamed_text("first answer", 38400), streamed_text("the summary", 900),
    "503 {}", streamed_text("second answer", 500) }, 64000)
  assert(ended:prompt("first question") == true and not ended:prompt("second question"))
  assert(ended:unfinished() and ended:resume() == true)
  assert(#ended_sent == 4 and messages_sent(ended_sent, 4) == messages_sent(ended_sent, 3))
end

local function test_a_request_that_fails_after_a_summary_spent_the_budget_ends_the_turn()
  local s, sent = session_on({ streamed_text("first answer", 38400), streamed_text("the summary", 900), "400 {}" },
    64000)
  assert(s:prompt("first question"))
  s.budget = { cost = 0.005 }
  local ok, why = s:prompt("second question")
  assert(not ok and has(tostring(why), Agent.BUDGET_SPENT) and has(tostring(why), "400") and s.spent, why)
  -- It is not resumed, which would pay for the summary again.
  assert(#sent == 3 and not s:unfinished())
  -- One that fails where the summary left some of the budget is resumed as any other is.
  local left, left_sent = session_on({ streamed_text("first answer", 38400), streamed_text("the summary", 900),
    "400 {}" }, 64000)
  assert(left:prompt("first question"))
  left.budget = { turns = 1 }
  local left_ok, left_why = left:prompt("second question")
  assert(not left_ok and has(tostring(left_why), "400") and not has(tostring(left_why), Agent.BUDGET_SPENT), left_why)
  assert(#left_sent == 3 and not left.spent and left:unfinished())
end

local function test_a_summary_of_little_but_the_last_one_is_not_asked_for()
  -- Each request reads past the limit, and the step the summary left out is a few words.
  local s, sent = session_on({ streamed_text("first answer", 19300), streamed_text("the summary", 900),
    streamed_call("a", 19300), streamed_text("done", 19400) }, 32000, { agent_fixture.SAY })
  assert(s:prompt("first question"))
  local ok, why = s:prompt("second question")
  assert(ok, why)
  assert(#sent == 4 and has(messages_sent(sent, 2), "replaced by your summary") and
      not has(messages_sent(sent, 4), "replaced by your summary"))
end

local function test_a_session_gone_on_with_is_summed_up_by_its_size()
  local s, sent = session_on({ streamed_text("the summary", 900), streamed_text("answer", 400) }, 64000, nil,
    agent_fixture.history(10, 12000))
  assert(s:prompt("go on"))
  assert(#sent == 2 and has(messages_sent(sent, 1), "replaced by your summary"))
  assert(has(messages_sent(sent, 2), "go on"))
  -- A system prompt that fills most of a small context, or a large new prompt, is no reason to sum up a short
  -- conversation.
  local full, full_sent = session_on({ streamed_text("one", 7000), streamed_text("two", 7100) }, 10000)
  full.system = string.rep("s", 20000)
  assert(full:prompt("first"))
  assert(full:prompt("second"))
  assert(#full_sent == 2)
  local large, large_sent = session_on({ streamed_text("one", 50), streamed_text("two", 40000) }, 64000)
  assert(large:prompt("first"))
  assert(large:prompt(string.rep("words ", 20000)))
  assert(#large_sent == 2)
end

local function test_a_reply_with_no_usage_does_not_empty_the_count()
  local bare = chunk('{"choices":[{"delta":{"content":"hm"},"finish_reason":"stop"}]}') .. "data: [DONE]\n\n"
  local s, sent = session_on({ streamed_text("first answer", 38400), bare }, 128000)
  assert(s:prompt("first question"))
  assert(s:prompt("second question"))
  assert(#sent == 2 and s.read == 38403 and s.read_to == 2)
end

local function test_a_context_the_api_did_not_answer_is_asked_for_again_next_turn()
  local down, asked, sent = true, 0, 0
  local stopping = false
  local function send(url: string, _: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
    if url:sub(-10) == "/endpoints" then
      asked = asked + 1
      if down then return nil, Failure.new("timed out") end
      return { status = 200, headers = {}, body = Stream.from_string(endpoints(64000)) }
    end
    sent = sent + 1
    return { status = 200, headers = {}, body = Stream.from_string(streamed_text("ok", 10)) }
  end
  local s = Agent.new({ provider = OpenRouter.provider, model = "x/y", base_url = "https://or.test", system = "sys",
    sign = function(): ({string: string}) | (nil, Failure) return { authorization = "Bearer k" } end, cwd = "/", send = send,
    tools = {} })
  assert(s:prompt("one") == true and asked == 1 and s.context == nil)
  down = false
  assert(s:prompt("two") == true and asked == 2 and s.context == 64000)
  assert(s:prompt("three") == true and asked == 2)
  -- Another model is asked of anew; a turn stopped meanwhile sends nothing.
  s.model = "z/w"
  s.stopping = function(): boolean return stopping end
  stopping = true
  local ok, why = s:prompt("four")
  assert(not ok and has(tostring(why), "stopped") and asked == 3 and sent == 3, why)
end

local function test_a_kept_session_goes_on_with_the_count_it_had()
  local k = agent_fixture.kept({}, agent_fixture.history(1, 10), "x/y")
  assert(Sessions.request(k.db, k.session.id!, { seq = 3, started = 0, ms = 0, model = "x/y", effort = "low",
    max_tokens = 1, betas = "", system = "", status = 200, headers = "{}", shape = "{}", input_tokens = 90000,
    output_tokens = 10, cache_read = 5, cache_write_5m = 0, cache_write_1h = 0 }))
  local last = assert(Sessions.last_read(k.db, k.session.id!))
  assert(last.tokens == 90015 and last.seq == 3)
  k.session.provider = OpenRouter.provider
  k.session.send = function(_: string, _: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
    return nil, Failure.new("down")
  end
  local ok, _ = k.session:prompt("go on")
  assert(not ok and k.session.read == 90015 and k.session.read_to == 3)
end

local function test_a_models_context_is_its_largest_endpoints()
  local asked: mut {string} = {}
  local function get(path: string): string?
    asked[#asked + 1] = path
    return endpoints(64000)
  end
  assert(assert(OpenRouter.context("x/y:free", get)).tokens == 64000 and asked[1] == "/models/x/y:free/endpoints")
  -- A suffix that says how a model is routed is no part of its name.
  assert(assert(OpenRouter.context("x/y:nitro", get)).tokens == 64000 and asked[2] == "/models/x/y/endpoints")
  -- A name that is none is asked of no one, and a reply that says nothing gives nothing.
  assert(OpenRouter.context("x/../y?z", get) == nil and OpenRouter.context("openrouter/auto", get) == nil and #asked == 2)
  for _, said in ipairs({ "", "[]", "not json", '{"data":{"endpoints":[]}}', '{"data":{"endpoints":[{"context_length":0}]}}' }) do
    assert(OpenRouter.context("x/y", function(_: string): string? return said end) == nil, said)
  end
  assert(OpenRouter.context("x/y", function(_: string): string? return nil end) == nil)
end

--- What the API gives of a model of 1M tokens whose prices rise from each of `steps` on.
local function priced(steps: {integer}): string
  local overrides: mut {Json.Value} = { { utc_start = 1, prompt = "0.1" } }
  for _, step in ipairs(steps) do
    overrides[#overrides + 1] = { min_prompt_tokens = step, prompt = "0.5" }
  end
  return (assert(Json.encode({ data = { endpoints = Json.array({ { context_length = 1000000, pricing = { prompt = "0.1" } },
    { context_length = 200000, pricing = { prompt = "0.1", overrides = Json.array(overrides) } } }) } })))
end

--- A model whose listed input holds no image is known to take none; one with no list is not.
local function test_a_model_that_takes_no_images_is_known()
  local function blind(architecture: string): boolean?
    return assert(OpenRouter.context("x/y", function(_: string): string?
      return '{"data":{"architecture":' .. architecture .. ',"endpoints":[{"context_length":9000}]}}'
    end)).no_images
  end
  assert(blind('{"input_modalities":["text"]}') == true)
  assert(blind('{"input_modalities":["text","image"]}') == false and blind("{}") == false and blind("null") == false)
end

local function test_a_conversation_is_summed_up_before_its_model_costs_more()
  local function step_of(steps: {integer}): integer?
    local takes = assert(OpenRouter.context("x/y", function(_: string): string?
      return priced(steps)
    end))
    assert(takes.tokens == 1000000)
    return takes.price_step
  end
  local none: {integer} = {}
  assert(step_of({ 100000 }) == 100000 and step_of({ 272000, 128000 }) == 128000 and step_of(none) == nil)
  -- One too low to be worth a summary is passed over.
  assert(step_of({ 32000, 256000 }) == 256000 and step_of({ 32000 }) == nil)
  assert(Compaction.at(OpenRouter.COMPACT_AT, 1000000, 100000) == 90000 and Compaction.at(OpenRouter.COMPACT_AT, 1000000, 272000) == 150000)
  assert(Compaction.at(OpenRouter.COMPACT_AT, 1000000) == 150000 and Compaction.at(OpenRouter.COMPACT_AT, nil, 100000) == 90000)
  assert(Compaction.at(OpenRouter.COMPACT_AT, 100000, 100000) == 60000)

  -- 92000 tokens read, of a model that takes 1M: summed up where the prices rise at 100000, and not otherwise.
  local function requests(steps: {integer}, replies: {string}): {string}
    local bodies: mut {string} = {}
    local s = Agent.new({ provider = OpenRouter.provider, model = "x/y", effort = "low", base_url = "https://or.test",
      sign = function(): ({string: string}) | (nil, Failure)
        return { authorization = "Bearer k" }
      end, system = "sys",
      cwd = "/", tools = {}, send = function(url: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
        if url:sub(-10) == "/endpoints" then
          return { status = 200, headers = {}, body = Stream.from_string(priced(steps)) }
        end
        local text = tostring(opts.body)
        bodies[#bodies + 1] = text
        return { status = 200, headers = {}, body = Stream.from_string(assert(replies[#bodies])) }
      end })
    assert(s:prompt(string.rep("word ", 72000)))
    assert(s:prompt("and then?"))
    return bodies
  end
  local first, second = streamed_text("first", 92000), streamed_text("second", 10)
  local summed = requests({ 100000 }, { first, streamed_text("the summary", 900), second })
  assert(#summed == 3 and has(summed[2]!, "replaced by your summary") and has(summed[3]!, "the summary"))
  local whole = requests(none, { first, second })
  assert(#whole == 2 and not has(whole[2]!, "replaced by your summary"))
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
      '{"role":"assistant","content":[{"type":"compaction","content":"what came before","signature":"s"}]},' ..
      '{"role":"assistant","content":[{"type":"compaction","content":null},' ..
      '{"type":"tool_use","id":"c1","name":"run","input":{}}]},' ..
      '{"role":"user","content":[{"type":"tool_result","tool_use_id":"c1","content":"done"}]}]'))
  local text = assert(Json.encode(OpenRouter.provider.body({ model = "x/y", effort = "low", system = "",
    where = "", tools = Json.array({}), messages = messages, max_tokens = 5, stream = true })["messages"]!))
  assert(text == '[{"content":"' .. Compaction.SUMMED_UP:gsub("\n", "\\n") .. 'what came before","role":"user"},' ..
      '{"content":null,"role":"assistant","tool_calls":[{"function":{"arguments":"{}","name":"run"},"id":"c1",' ..
      '"type":"function"}]},{"content":"done","role":"tool","tool_call_id":"c1"}]', text)
end

local function test_a_summary_names_the_tools_and_calls_none()
  local tools = assert(Json.decode_array('[{"name":"run","description":"d","input_schema":{"type":"object"}}]'))
  local input: Provider.Input = { model = "x/y", effort = "low", system = "sys", where = "", tools = Json.array(tools),
    messages = assert(Json.decode_array('[{"role":"user","content":"hi"}]')), max_tokens = 8000, stream = true }
  local summary = OpenRouter.provider.summary
  local text = assert(Json.encode(summary(input)))
  assert(has(text, '"tool_choice":"none"') and has(text, '"name":"run"') and has(text, "replaced by your summary"), text)
end

local function test_a_request_for_a_summary_reads_the_conversation_from_the_cache()
  local tools = assert(Json.decode_array('[{"name":"run","description":"d","input_schema":{"type":"object"}}]'))
  local input: Provider.Input = { model = "anthropic/claude-sonnet-5.6", effort = "medium", system = "sys", where = "here",
    tools = Json.array(tools), messages = assert(Json.decode_array('[{"role":"user","content":"hi"},{"role":"assistant",' ..
        '"content":[{"type":"tool_use","id":"c1","name":"run","input":{}}]},{"role":"user","content":[' ..
        '{"type":"tool_result","tool_use_id":"c1","content":"done"}]}]')), max_tokens = 9, stream = true,
    session = "s" }
  local reply, summary = OpenRouter.provider.body(input), OpenRouter.provider.summary(input)
  -- The cache holds what the last request sent up to its mark: the request for a summary is that request, then the ask.
  local sent, asked = assert(Json.array_of(reply["messages"])), assert(Json.array_of(summary["messages"]))
  assert(#asked == #sent + 1 and has(assert(Json.encode(sent[#sent]!)), '"cache_control"'))
  for i, m in ipairs(sent) do
    assert(assert(Json.encode(asked[i]!)) == assert(Json.encode(m)), "message " .. tostring(i))
  end
  assert(assert(Json.encode(asked[#asked]!)) == assert(Json.encode({ role = "user", content = Compaction.ASK })))
  for k, v in pairs(reply) do
    if k ~= "messages" then
      assert(assert(Json.encode(summary[k]!)) == assert(Json.encode(v)), k)
    end
  end
  assert(summary["tool_choice"] == "none" and reply["tool_choice"] == nil)
  -- An older model drops its earlier thinking at the ask, so its cache is no use: a cheap summary, with no mark but the
  -- system's.
  for model, effort in pairs({ ["claude-haiku-4.5"] = "low", ["claude-sonnet-4.5"] = "low", ["claude-opus-4.1"] = "low",
      ["claude-opus-4"] = "low", ["claude-3.5-haiku"] = "low", ["claude-opus-4.5"] = "medium",
      ["claude-sonnet-4.6"] = "medium", ["claude-haiku-5.5:nitro"] = "medium" }) do
    local body = OpenRouter.provider.summary({ ...input, model = "anthropic/" .. model })
    local _, marks = assert(Json.encode(body)):gsub('"cache_control"', "")
    assert(assert(Json.encode(body["reasoning"]!)) == '{"effort":"' .. effort .. '"}', model)
    assert(marks == (if effort == "low" then 1 else 2 end), model .. " " .. tostring(marks))
  end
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
