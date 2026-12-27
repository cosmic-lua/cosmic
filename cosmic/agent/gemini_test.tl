--- The Gemini provider: the request it writes, the stream it reads, and what it says of a failure.

local Agent = require("cosmic.agent")
local agent_fixture = require("internal.build.agent_fixture")
local Gemini = require("cosmic.agent.gemini")
local Json = require("cosmic.json")
local Provider = require("cosmic.agent.provider")
local Streamed = require("cosmic.agent.stream")
local Test = require("cosmic.test")

Test.policy{}

local reading = agent_fixture.reading

local function has(text: string, part: string): boolean
  return text:find(part, 1, true) ~= nil
end

local function event(data: string): string
  return "data: " .. data .. "\r\n\r\n"
end

--- A chunk of a reply that holds `parts`, and what else the candidate says.
local function chunk(parts: string, more?: string): string
  return event('{"candidates":[{"content":{"role":"model","parts":[' .. parts .. ']}' .. (more or "") ..
      '}],"modelVersion":"gemini-helium","responseId":"r1"}')
end

local TOOLS <const> = '[{"name":"run","description":"d","input_schema":{"type":"object"},"cache_control":{"type":"ephemeral"}}]'

local function asking(messages: {Json.Value}): Provider.Input
  return { model = "gemini-helium", effort = "xhigh", system = "sys", where = "here", tools = assert(Json.decode_array(TOOLS)),
    messages = messages, max_tokens = 9, stream = true, session = "s1" }
end

--- The contents of the request for the conversation `messages`, as JSON.
local function sent(messages: string, drops_thinking?: boolean): string
  local input = asking(assert(Json.decode_array(messages)))
  return (assert(Json.encode(Gemini.provider.body({ ...input, drops_thinking = drops_thinking })["contents"]!)))
end

local function test_the_key_goes_in_its_header_and_the_model_in_the_path()
  local none = function(_: string): string? return nil end
  local sign, why = Gemini.sign(none)
  assert(sign == nil and has(tostring(why), "GEMINI_API_KEY"), why)
  local signed = assert(Gemini.sign(function(name: string): string?
    return if name == "GEMINI_API_KEY" then "k" else nil end
  end))
  local headers = Gemini.provider.headers(assert(signed()), false)
  assert(headers["x-goog-api-key"] == "k" and headers["authorization"] == nil)
  assert(Gemini.base_url(none) == "https://generativelanguage.googleapis.com/v1beta")
  assert(Gemini.base_url(function(_: string): string? return "http://localhost:1/" end) == "http://localhost:1")
  assert(Gemini.provider.path("gemini-helium") == "/models/gemini-helium:streamGenerateContent?alt=sse")
  assert(Gemini.provider.path("a/../b?c") == "/models/a%2F..%2Fb%3Fc:streamGenerateContent?alt=sse")
end

local function test_a_request_holds_the_system_prompt_the_tools_and_the_effort()
  local body = assert(Json.encode(Gemini.provider.body(asking({ { role = "user", content = "hi" } }))))
  for _, part in ipairs({ '"systemInstruction":{"parts":[{"text":"sys"},{"text":"here"}]}', '"maxOutputTokens":9', '"thinkingLevel":"HIGH"',
      '"tools":[{"functionDeclarations":[{"description":"d","name":"run","parametersJsonSchema":{"type":"object"}}]}]' }) do
    assert(has(body, part), part .. " is not in " .. body)
  end
  assert(not has(body, "toolConfig"))
  local summary = assert(Json.encode(Gemini.provider.summary(asking({ { role = "user", content = "hi" } }))))
  assert(has(summary, '"mode":"NONE"') and has(summary, '"thinkingLevel":"LOW"'), summary)
end

--- What another model wrote goes with words in place of a signature, on the first of the calls it made at once.
local function test_a_conversation_is_written_as_contents()
  local out = sent('[{"role":"assistant","content":[{"type":"compaction","content":"before"}]},{"role":"user","content":"hi"},' ..
      '{"role":"assistant","content":[{"type":"thinking","thinking":"t"},{"type":"text","text":"ok"},' ..
      '{"type":"tool_use","id":"c1","name":"run","input":{"code":"x"}},{"type":"tool_use","id":"c2","name":"other","input":{}}]},' ..
      '{"role":"user","content":[{"type":"tool_result","tool_use_id":"c1","content":[{"type":"text","text":"seen"},' ..
      '{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AA"}}]},' ..
      '{"type":"tool_result","tool_use_id":"c2","is_error":true,"content":"no"},{"type":"text","text":"go on"},' ..
      '{"type":"input_audio","input_audio":{"data":"BB","format":"mp3"}}]}]')
  local want = '{"parts":[{"text":"hi"}],"role":"user"},' ..
    '{"parts":[{"text":"ok"},{"functionCall":{"args":{"code":"x"},"id":"c1","name":"run"},"thoughtSignature":"skip_thought_signature_validator"},' ..
    '{"functionCall":{"args":{},"id":"c2","name":"other"}}],"role":"model"},' ..
    '{"parts":[{"functionResponse":{"id":"c1","name":"run","parts":[{"inlineData":{"data":"AA","mimeType":"image/png"}}],"response":{"output":"seen"}}},' ..
    '{"functionResponse":{"id":"c2","name":"other","response":{"error":"no"}}}],"role":"user"},' ..
    '{"parts":[{"text":"go on"},{"inlineData":{"data":"BB","mimeType":"audio/mpeg"}}],"role":"user"}]'
  assert(has(out, want), out)
  assert(has(out, 'before"}],"role":"user"},{"parts":[{"text":"hi"}]'), out)
end

local USAGE <const> = event('{"candidates":[{"content":{"parts":[{"text":""}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":10,' ..
    '"cachedContentTokenCount":4,"candidatesTokenCount":3,"thoughtsTokenCount":5}}')

--- A reply's parts go back as they came, each signature on its own, to the model that wrote them alone.
local function test_a_reply_is_read_and_goes_back_as_it_came()
  local told: mut {string} = {}
  local m = assert(Gemini.provider.message(reading(chunk('{"text":"think","thought":true},{"text":"a"}') .. chunk('{"text":"b"}') ..
      chunk('{"text":"c","thoughtSignature":"S1"}') .. chunk('{"functionCall":{"id":"f1","name":"run","args":{"code":"x"}},"thoughtSignature":"S2"},' ..
          '{"functionCall":{"name":"run"}}') .. USAGE), function(piece: Streamed.Piece)
            told[#told + 1] = piece.kind .. (piece.text or "") .. tostring(piece.index)
          end))
  assert(table.concat(told, " ") == "text_deltaa0 text_deltab0 text_deltac0 input_json_delta1 input_json_delta2", table.concat(told, " "))
  assert(assert(Json.encode(m["content"]!)) == '[{"text":"abc","type":"text"},{"id":"f1","input":{"code":"x"},"name":"run","type":"tool_use"},' ..
      '{"id":"call_r1_3","input":{},"name":"run","type":"tool_use"}]', (Json.encode(m["content"]!)))
  assert(m["stop_reason"] == "tool_use" and m["model"] == "gemini-helium" and m["id"] == "r1")
  assert(assert(Json.encode(m["usage"]!)) == '{"cache_creation_input_tokens":0,"cache_read_input_tokens":4,"input_tokens":6,"output_tokens":8}')

  local kept = { role = "assistant", content = m["content"]!, reasoning_details = m["reasoning_details"]!, reasoning_model = "gemini-helium" }
  local calls = '{"functionCall":{"args":{"code":"x"},"id":"f1","name":"run"},"thoughtSignature":"S2"},{"functionCall":{"args":{},"id":"call_r1_3","name":"run"}}'
  local back = sent(assert(Json.encode(Json.array({ kept }))))
  assert(back == '[{"parts":[{"text":"ab"},{"text":"c","thoughtSignature":"S1"},' .. calls .. '],"role":"model"}]', back)
  for _, unsigned in ipairs({ sent(assert(Json.encode(Json.array({ { ...kept, reasoning_model = "gemini-4-neon" } })))),
      sent(assert(Json.encode(Json.array({ kept }))), true) }) do
    assert(has(unsigned, '{"text":"abc"},') and has(unsigned, "skip_thought") and not has(unsigned, "S1") and not has(unsigned, "S2"), unsigned)
  end
end

--- A signature may come alone, after the last of the text or with no text at all.
local function test_a_signature_alone_is_kept()
  for first, want in pairs({ ['{"text":"a"}'] = '{"text":"a"},{"text":"","thoughtSignature":"S"}', ['{"text":""}'] = '{"text":"","thoughtSignature":"S"}' }) do
    local m = assert(Gemini.provider.message(reading(chunk(first) .. chunk('{"text":"","thoughtSignature":"S"}', ',"finishReason":"STOP"'))))
    assert(m["stop_reason"] == "end_turn")
    local back = sent(assert(Json.encode(Json.array({ { role = "assistant", content = m["content"]!,
      reasoning_details = m["reasoning_details"]!, reasoning_model = "gemini-helium" } }))))
    assert(back == '[{"parts":[' .. want .. '],"role":"model"}]', back)
  end
end

local function test_how_a_reply_ends()
  local function ended(wire: string): {string: Json.Value}
    return (assert(Gemini.provider.message(reading(wire))))
  end
  assert(ended(chunk('{"text":"a"}', ',"finishReason":"MAX_TOKENS"'))["stop_reason"] == "max_tokens")
  assert(ended(chunk('{"text":"a"}', ',"finishReason":"SAFETY"'))["stop_reason"] == "refusal")
  assert(ended(event('{"promptFeedback":{"blockReason":"SAFETY"}}'))["stop_reason"] == "refusal")
  local failed = ended(event('{"candidates":[{"finishReason":"MALFORMED_FUNCTION_CALL","finishMessage":"bad call"}],"usageMetadata":{"promptTokenCount":2}}'))
  assert(failed["failed"] == "the reply failed: MALFORMED_FUNCTION_CALL: bad call" and
      assert(Json.object_of(failed["usage"]))["input_tokens"] == 2)
  for wire, part in pairs({ [chunk('{"text":"a"}')] = "ended before its message did", [event('{"error":{"code":503,"message":"busy"}}')] = "503: busy",
      [chunk('{"functionCall":{}}')] = "no name" }) do
    local none, why = Gemini.provider.message(reading(wire))
    assert(none == nil and has(tostring(why), part), why)
  end
end

local function test_what_a_model_takes_and_costs()
  local asked = ""
  local takes = assert(Gemini.provider.context("gemini-3.1-pro-preview", function(path: string): string?
    asked = path
    return '{"inputTokenLimit":1048576}'
  end))
  assert(asked == "/models/gemini-3.1-pro-preview" and takes.tokens == 1048576 and takes.price_step == 200000)
  assert(assert(Gemini.provider.context("gemini-helium", function(_: string): string? return nil end)).tokens == nil)
  for name, model in pairs(Gemini.MODELS) do
    assert(Agent.cost(model, { input_tokens = 1000000 }) ~= nil, name)
  end
  assert(math.abs(Agent.cost("gemini-helium", { input_tokens = 1000000, output_tokens = 1000000, cache_read_input_tokens = 1000000 })! - 9.075) < 1e-9)
  assert(math.abs(Agent.cost("gemini-3.1-pro-preview", { input_tokens = 1000000 })! - 4) < 1e-9)
end

local function test_a_refusal_says_what_to_do()
  local explain = Gemini.provider.explain
  assert(has(explain(400, '{"error":{"code":400,"message":"API key not valid.","details":[{"reason":"API_KEY_INVALID"}]}}'),
    "check GEMINI_API_KEY. API key not valid."))
  assert(has(explain(429, '{"error":{"message":"quota"}}'), "limit for this key") and has(explain(404, "{}"), "check --model"))
  assert(explain(400, '{"error":{"message":"bad"}}') == "HTTP 400: bad" and explain(500, "x") == "HTTP 500: x")
  local said = "Corrupted thought signature."
  assert(has(said, assert(Gemini.provider.refuses_thinking)))
end
