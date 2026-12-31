--- A streamed reply put back together into the message it streams.

local Json = require("cosmic.json")
local type Failure = require("cosmic.failure")
local Stream = require("cosmic.stream")
local Streamed = require("cosmic.agent.stream")
local Test = require("cosmic.test")

Test.policy{}

local function test_a_streamed_reply_is_put_back_together()
  local function reading(text: string): Streamed.Read
    local whole = Stream.from_string(text)
    return function(): (string | false) | (nil, Failure) return whole:read() end
  end
  local wire = "event: message_start\r\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m\"," ..
    "\"usage\":{\"input_tokens\":5}}}\r\n\r\n" ..
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ..
    "event: ping\ndata: {\"type\":\"ping\"}\n\n" ..
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"citations_delta\"," ..
    "\"citation\":{\"cited_text\":\"c\"}}}\n\n" ..
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hé\"}}\n\n" ..
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ..
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ..
    "data: {\"type\":\"message_stop\"}\n\n"
  local deltas = 0
  local words: mut {string} = {}
  local m = assert(Streamed.message(reading(wire), function(piece: Streamed.Piece)
    deltas = deltas + 1
    local w = piece.text
    if w ~= nil then words[#words + 1] = w end
  end))
  -- Only a text delta carries words; a citation's delta carries none.
  assert(#words == 1 and words[1] == "hé", table.concat(words, "|"))
  local text = assert(Json.encode(m))
  assert(deltas == 2 and text == '{"content":[{"citations":[{"cited_text":"c"}],"text":"hé","type":"text"}],' ..
      '"id":"m","stop_reason":"end_turn","usage":{"input_tokens":5,"output_tokens":2}}', text)
  local failed, why = Streamed.message(reading(wire:sub(1, 200) .. "\n\ndata: {\"type\":\"error\",\"error\":" ..
      "{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n"))
  assert(failed == nil and tostring(why) == "the stream failed: overloaded_error: Overloaded", why)
  -- An error with no message is told whole.
  for given, says in pairs({ ['{"detail":"why","type":"api_error"}'] = '{"detail":"why","type":"api_error"}',
      ['"upstream reset"'] = "upstream reset", ["null"] = '{"error":null,"type":"error"}' }) do
    local none, none_why = Streamed.message(reading('data: {"type":"error","error":' .. given .. "}\n\n"))
    assert(none == nil and tostring(none_why) == "the stream failed: " .. says, none_why)
  end
  -- A `[DONE]` ends no message of this API that its own last event did not.
  local undone, undone_why = Streamed.message(reading(wire:sub(1, assert(wire:find("event: ping", 1, true)) - 1) ..
      "data: [DONE]\n\n"))
  assert(undone == nil and tostring(undone_why):find("ended before its message did", 1, true) ~= nil, undone_why)
  -- CRLF split across reads; a last event with no blank line after; a call with no input.
  local crlf = wire:gsub("\n\n", "\r\n\r\n")
  local cr = assert(crlf:find("\r\n\r\n", 100, true))
  local split = { crlf:sub(1, cr), crlf:sub(cr + 1, -3) }
  local at = 0
  local again = assert(Streamed.message(function(): (string | false) | (nil, Failure)
    at = at + 1
    local piece = split[at]
    if piece == nil then return false end
    return piece
  end))
  assert(assert(Json.encode(again)) == text, assert(Json.encode(again)))
  local empty = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":1}}}\n\n" ..
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\"," ..
    "\"id\":\"t\",\"name\":\"jobs\",\"input\":{}}}\n\n" ..
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\"}}\n\n" ..
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ..
    "data: {\"type\":\"message_delta\",\"delta\":{},\"usage\":{\"input_tokens\":null,\"output_tokens\":3}}\n\n" ..
    "data: {\"type\":\"message_stop\"}\n\n"
  local called = assert(Json.encode((assert(Streamed.message(reading(empty))))))
  assert(called:find('"input":{}', 1, true) ~= nil and called:find('"input_tokens":1', 1, true) ~= nil, called)
  -- A call whose input is not a JSON object keeps an empty one, and bad_calls names it.
  local broken = (empty:gsub('"partial_json":""', '"partial_json":"{\\"a"'))
  assert(broken ~= empty, broken)
  local told = assert(Json.encode((assert(Streamed.message(reading(broken))))))
  assert(told:find('"bad_calls":{"t":"its input is not a JSON object', 1, true) ~= nil and
      told:find('"input":{}', 1, true) ~= nil, told)
  local cut, cut_why = Streamed.message(reading(wire:sub(1, 300)))
  assert(cut == nil and tostring(cut_why):find("ended before its message did", 1, true) ~= nil, cut_why)
end

--- A block that the model's server ran is given whole at its end; the agent's own calls and results are not.
local function test_a_block_the_server_ran_is_given_whole()
  assert(Streamed.remote("mcp_tool_use") and Streamed.remote("server_tool_use"))
  assert(Streamed.remote("mcp_tool_result") and Streamed.remote("web_search_tool_result"))
  assert(not Streamed.remote("tool_use") and not Streamed.remote("tool_result") and not Streamed.remote("text"))
  local wire = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\"}}\n\n" ..
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"mcp_tool_use\"," ..
    "\"id\":\"c\",\"name\":\"n\",\"server_name\":\"s\",\"input\":{\"a\":1}}}\n\n" ..
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ..
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\"," ..
    "\"id\":\"t\",\"name\":\"x\",\"input\":{}}}\n\n" ..
    "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ..
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n" ..
    "data: {\"type\":\"message_stop\"}\n\n"
  local whole = Stream.from_string(wire)
  local given: mut {string} = {}
  local m = assert(Streamed.message(function(): (string | false) | (nil, Failure)
    return whole:read()
  end,
    function(piece: Streamed.Piece)
      local block = piece.block
      if block ~= nil then
        local line = piece.kind .. " " .. tostring(block["name"])
        given[#given + 1] = line
      end
    end))
  assert(table.concat(given, "|") == "mcp_tool_use n", table.concat(given, "|"))
  local text = assert(Json.encode(m["content"]!))
  assert(text:find('"type":"mcp_tool_use"', 1, true) ~= nil, text)
end
