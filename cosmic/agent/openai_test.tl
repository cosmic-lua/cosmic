--- The OpenAI provider: the request it writes, the stream it reads, and what it says of a failure.

local Agent = require("cosmic.agent")
local agent_fixture = require("internal.build.agent_fixture")
local Json = require("cosmic.json")
local OpenAI = require("cosmic.agent.openai")
local OpenRouter = require("cosmic.agent.openrouter")
local Provider = require("cosmic.agent.provider")
local Streamed = require("cosmic.agent.stream")
local Test = require("cosmic.test")

Test.policy{}

local reading = agent_fixture.reading

local function has(text: string, part: string): boolean
  return text:find(part, 1, true) ~= nil
end

local function event(data: string): string
  return "data: " .. data .. "\n\n"
end

local TOOLS <const> = '[{"name":"run","description":"d","input_schema":{"type":"object"},"cache_control":{"type":"ephemeral"}}]'

local function asking(messages: {Json.Value}): Provider.Input
  return { model = "gpt-6-luna", effort = "medium", system = "sys", where = "here", tools = assert(Json.decode_array(TOOLS)),
    messages = messages, max_tokens = 9, stream = true, session = "s1" }
end

local function sent(messages: {Json.Value}, model?: string): string
  return (assert(Json.encode(OpenAI.provider.body({ ...asking(messages), model = model or "gpt-6-luna" }))))
end

local function test_the_key_and_the_base_url_come_from_the_environment()
  local none = function(_: string): string? return nil end
  local sign, why = OpenAI.sign(none)
  assert(sign == nil and has(tostring(why), "OPENAI_API_KEY"), why)
  local signed = assert(OpenAI.sign(function(name: string): string?
    return if name == "OPENAI_API_KEY" then "k" else nil end
  end))
  local headers = OpenAI.provider.headers(assert(signed()), false)
  assert(headers["authorization"] == "Bearer k" and headers["content-type"] == "application/json")
  assert(OpenAI.base_url(none) == "https://api.openai.com/v1")
  assert(OpenAI.base_url(function(_: string): string? return "http://localhost:1/v1/" end) == "http://localhost:1/v1")
end

local function test_a_conversation_is_written_as_items()
  local out = sent(assert(Json.decode_array('[{"role":"assistant","content":[{"type":"compaction","content":"before"}]},' ..
      '{"role":"user","content":"hi"},' ..
      '{"role":"assistant","content":[{"type":"thinking","thinking":"t"},{"type":"text","text":"ok"},' ..
      '{"type":"tool_use","id":"c1","name":"run","input":{"code":"x"}}]},' ..
      '{"role":"user","content":[{"type":"tool_result","tool_use_id":"c1","is_error":true,"content":"no"},' ..
      '{"type":"tool_result","tool_use_id":"c2","content":[{"type":"text","text":"see"},' ..
      '{"type":"image","source":{"type":"base64","media_type":"image/png","data":"QQ=="}}]},' ..
      '{"type":"text","text":"and"}]}]')))
  local whole = assert(Json.decode_object(out))
  assert(Json.encode(whole["input"]!) == assert(Json.encode(assert(Json.decode_array(
    '[{"type":"message","role":"user","content":"The conversation before this point was replaced by this summary of it:\\n\\nbefore"},' ..
      '{"type":"message","role":"user","content":[{"type":"input_text","text":"hi"}]},' ..
      '{"type":"message","role":"assistant","content":"ok"},' ..
      '{"type":"function_call","call_id":"c1","name":"run","arguments":"{\\"code\\":\\"x\\"}"},' ..
      '{"type":"function_call_output","call_id":"c1","output":"Error: no"},' ..
      '{"type":"function_call_output","call_id":"c2","output":[{"type":"input_text","text":"see"},' ..
      '{"type":"input_image","detail":"auto","image_url":"data:image/png;base64,QQ=="}]},' ..
      '{"type":"message","role":"user","content":[{"type":"input_text","text":"and"}]}]')))), out)
  assert(whole["instructions"] == "sys\n\nhere" and whole["store"] == false and whole["prompt_cache_key"] == "s1" and
      whole["max_output_tokens"] == 9 and whole["tool_choice"] == nil, out)
  assert(has(out, '"reasoning":{"effort":"medium"}') and has(out, '"include":["reasoning.encrypted_content"]'), out)
  assert(has(out, '"tools":[{"description":"d","name":"run","parameters":{"type":"object"},"strict":false,"type":"function"}]'), out)
  local summary = assert(Json.encode(OpenAI.provider.summary(asking({ { role = "user", content = "hi" } }))))
  assert(has(summary, '"tool_choice":"none"') and has(summary, '"effort":"low"') and has(summary, "Write that summary now"), summary)
end

--- A reply that thinks, says something, thinks again and calls a tool.
local REPLY <const> = event('{"type":"response.created","response":{"id":"r1"}}') ..
  event('{"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"rs1","summary":[],"encrypted_content":"AA"}}') ..
  event('{"type":"response.output_text.delta","output_index":1,"delta":"I "}') ..
  event('{"type":"response.output_text.delta","output_index":1,"delta":"look."}') ..
  event('{"type":"response.output_item.done","output_index":1,"item":{"type":"message","id":"m1","role":"assistant","phase":"commentary",' ..
      '"content":[{"type":"output_text","text":"I look.","annotations":[]}]}}') ..
  event('{"type":"response.output_item.done","output_index":2,"item":{"type":"reasoning","id":"rs2","summary":[],"encrypted_content":"BB"}}') ..
  event('{"type":"response.function_call_arguments.delta","output_index":3,"delta":"{"}') ..
  event('{"type":"response.output_item.done","output_index":3,"item":{"type":"function_call","id":"f1","call_id":"c1","name":"run",' ..
      '"arguments":"{\\"code\\":\\"x\\"}"}}')

local USAGE <const> = '"usage":{"input_tokens":100,"input_tokens_details":{"cached_tokens":60,"cache_write_tokens":30},"output_tokens":7}'

local function test_a_streamed_reply_is_one_message_and_goes_back_in_its_order()
  local pieces: mut {string} = {}
  local m = assert(OpenAI.provider.message(reading(REPLY .. event('{"type":"response.completed","response":{"id":"r1",' ..
      '"model":"gpt-6-luna-2026-09-22","status":"completed",' .. USAGE .. '}}')), function(piece: Streamed.Piece)
        pieces[#pieces + 1] = piece.text or piece.kind
      end))
  assert(table.concat(pieces, "|") == "I |look.|input_json_delta")
  assert(m["id"] == "r1" and m["stop_reason"] == "tool_use" and m["bad_calls"] == nil)
  assert(assert(Json.encode(m["content"]!)) == '[{"text":"I look.","type":"text"},' ..
      '{"id":"c1","input":{"code":"x"},"name":"run","type":"tool_use"}]')
  local usage = assert(Json.object_of(m["usage"]))
  assert(usage["input_tokens"] == 10 and usage["cache_read_input_tokens"] == 60 and usage["cache_creation_input_tokens"] == 30 and
      usage["output_tokens"] == 7)
  assert(assert(Agent.cost("gpt-6-luna-2026-09-22", usage)) == (10 * 0.1 + 7 * 0.5 + 60 * 0.01 + 30 * 0.125) / 1e6)

  -- The reply goes back whole to the model that wrote it, and to another without the reasoning.
  local kept: mut {string: Json.Value} = { role = "assistant", content = m["content"]!, reasoning_details = m["reasoning_details"]!,
    reasoning_model = "gpt-6-luna" }
  local back = sent({ kept })
  assert(has(back, '"input":[{"encrypted_content":"AA","id":"rs1","summary":[],"type":"reasoning"},' ..
      '{"content":"I look.","phase":"commentary","role":"assistant","type":"message"},' ..
      '{"encrypted_content":"BB","id":"rs2","summary":[],"type":"reasoning"},' ..
      '{"arguments":"{\\"code\\":\\"x\\"}","call_id":"c1","name":"run","type":"function_call"}]'), back)
  -- Reasoning that the API could not read is left out, the words' phase is not.
  local dropped = assert(Json.encode(OpenAI.provider.body({ ...asking({ kept }), model = "gpt-6-luna", drops_thinking = true })))
  assert(not has(dropped, "encrypted_content\":") and has(dropped, '"phase":"commentary"'), dropped)
  kept["reasoning_model"] = "gpt-6.2-sol"
  local other = sent({ kept })
  assert(not has(other, "encrypted_content\":") and has(other, '"I look."') and has(other, '"function_call"'), other)

  -- Neither this API nor OpenRouter's chat is sent the reasoning that the other gave of a model by the same name.
  local chat = assert(Json.encode(OpenRouter.provider.body({ ...asking({ kept }), model = "gpt-6.2-sol" })))
  assert(has(chat, "I look.") and not has(chat, "reasoning_details"), chat)
  kept["reasoning_details"] = Json.array({ { type = "reasoning.encrypted", data = "AA", index = 0 } })
  local moved = sent({ kept }, "gpt-6.2-sol")
  assert(not has(moved, "reasoning.encrypted\"") and has(moved, '"I look."') and has(moved, '"function_call"'), moved)
end

local function test_a_reply_that_is_cut_off_or_broken_says_so()
  local cut = assert(OpenAI.provider.message(reading(event('{"type":"response.output_item.done","output_index":0,"item":' ..
      '{"type":"function_call","call_id":"c9","name":"run","arguments":"{\\"code\\":\\"pri"}}') ..
      event('{"type":"response.output_item.done","output_index":1,"item":{"type":"reasoning","id":"rs","summary":[],' ..
          '"encrypted_content":"AA"}}') ..
      event('{"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},' ..
          USAGE .. '}}'))))
  assert(cut["stop_reason"] == "max_tokens" and has(tostring(assert(Json.object_of(cut["bad_calls"]))["c9"]), "not a JSON object"))
  -- Reasoning that nothing follows is not sent back.
  assert(assert(Json.encode(cut["reasoning_details"]!)) == '[{"block":1}]')
  local unsaid = assert(OpenAI.provider.message(reading(event('{"type":"response.incomplete","response":{"status":"incomplete"}}'))))
  assert(unsaid["stop_reason"] == "max_tokens")

  local refused = assert(OpenAI.provider.message(reading(event('{"type":"response.output_item.done","output_index":0,"item":' ..
      '{"type":"message","content":[{"type":"refusal","refusal":"I will not."}]}}') ..
      event('{"type":"response.completed","response":{"status":"completed"}}'))))
  assert(refused["stop_reason"] == "refusal" and refused["reasoning_details"] == nil)

  local failed = assert(OpenAI.provider.message(reading(event('{"type":"response.failed","response":{"status":"failed",' ..
      '"error":{"code":"server_error","message":"broke"},' .. USAGE .. '}}'))))
  assert(failed["failed"] == "the stream failed: server_error: broke" and assert(Json.object_of(failed["usage"]))["output_tokens"] == 7)
  for wire, says in pairs({ [event('{"type":"error","code":"rate_limit_exceeded","message":"slow"}')] = "rate_limit_exceeded: slow",
      [event('{"type":"error","code":null,"message":"slow"}')] = "the stream failed: slow",
      [REPLY] = "ended before its message did", [""] = "ended before its message began", [event("{")] = "is not JSON" }) do
    local none, why = OpenAI.provider.message(reading(wire))
    assert(none == nil and has(tostring(why), says), tostring(why))
  end
end

local function test_a_failed_request_says_what_to_do()
  local explain = OpenAI.provider.explain
  assert(has(explain(401, '{"error":{"message":"bad key","code":"invalid_api_key"}}'), "check OPENAI_API_KEY. invalid_api_key: bad key"))
  assert(has(explain(429, '{"error":{"message":"m","code":"insufficient_quota"}}'), "no credit left"))
  assert(explain(429, '{"error":{"message":"m","code":"rate_limit_exceeded"}}') == "HTTP 429: rate_limit_exceeded: m")
  assert(has(explain(404, "x"), "no such model") and explain(500, "x") == "HTTP 500: x")
end
