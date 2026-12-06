--- The OpenRouter provider: the request it writes, the stream it reads, and what it says of a failure.

local Json = require("cosmic.json")
local OpenRouter = require("cosmic.agent.openrouter")
local Provider = require("cosmic.agent.provider")
local type Failure = require("cosmic.failure")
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
  local none, bad_why = OpenRouter.provider.message(reading(bad))
  assert(none == nil and has(bad_why, "call of run"), bad_why)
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
