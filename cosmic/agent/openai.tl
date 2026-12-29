--- @public
--- OpenAI as a [`cosmic.agent.provider`], serving OpenAI and Codex models through the Responses API. Use
--- `cosmic agent --model sol`, `astra`, `terra` or `luna` (the latest of each, [`OpenAI.MODELS`]), or any OpenAI
--- model name (`--model gpt-6.2-sol`, listed at https://developers.openai.com/api/docs/models). The model must
--- support function tools and reasoning effort (gpt-5 or later).
---
--- Requests authenticate with OPENAI_API_KEY (from https://platform.openai.com/api-keys), sent as a bearer token and
--- never stored or shown. When set, OPENAI_BASE_URL replaces https://api.openai.com/v1.
---
--- The conversation stays local in Messages API form (`store` is false, so OpenAI stores nothing). Each request
--- translates it into Responses API items: the system prompt becomes instructions, and each message, tool call and
--- tool output becomes an item. Encrypted reasoning stays on the reply in its original position and is sent back to
--- the model that wrote it, preserving thinking across tool turns. --effort sets the request's reasoning effort. A
--- tool call whose arguments are not valid JSON is recorded in the message's `bad_calls`, so the model is told and
--- sends it again.
---
--- Long conversations are summarized as [`cosmic.agent.compaction`] describes, at 150k tokens at the latest, and the
--- summary is sent as a user message. OpenAI manages prompt caching automatically with no markers or warming. Each
--- request names its session with a key (`prompt_cache_key`) so the conversation routes to the server holding its
--- cache. Replies do not include cost, so cost is calculated from list prices ([`Agent.cost`]), which a project's
--- faster service tier exceeds.

local Auth = require("cosmic.agent.auth")
local Compaction = require("cosmic.agent.compaction")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Provider = require("cosmic.agent.provider")
local Stream = require("cosmic.agent.stream")

local record OpenAI
  --- OpenAI's Responses API.
  provider: Provider
  --- The latest model in each family, keyed by the name `--model` takes.
  MODELS: {string: string}
  --- Maximum prompt tokens before the model's higher pricing tier applies to the entire prompt.
  SHORT_PROMPT: integer
  --- Returns https://api.openai.com/v1, or the value of OPENAI_BASE_URL when set.
  base_url: function(env: function(string): string?): string
  --- Signs with OPENAI_API_KEY.
  sign: function(env: function(string): string?): (Auth.Sign) | (nil, Failure)
end

OpenAI.MODELS = { astra = "gpt-6.3-astra", sol = "gpt-6.2-sol", terra = "gpt-6.1-terra", luna = "gpt-6-luna" }
OpenAI.SHORT_PROMPT = 272000

local ROOT <const> = "https://api.openai.com/v1"
local NO_INPUT <const>: {string: Json.Value} = {}

--- Returns https://api.openai.com/v1, or the value of OPENAI_BASE_URL when set.
function OpenAI.base_url(env: function(string): string?): string
  return Auth.root(env, "OPENAI_BASE_URL", ROOT)
end

--- Signs with OPENAI_API_KEY.
function OpenAI.sign(env: function(string): string?): (Auth.Sign) | (nil, Failure)
  return Auth.keyed(env, "OPENAI_API_KEY", "cosmic.agent.openai")
end

--- Returns `content` as an array of blocks, wrapping a string as a text block.
local function blocks_of(content?: Json.Value): {Json.Value}
  if content is string then return { { type = "text", text = content } } end
  return Json.array_of(content) or {}
end

--- Converts a user or tool-result content block to a Responses API item part, or returns nil if the API does not
--- accept it.
local function part_of(block: {string: Json.Value}): Json.Value?
  local text = block["text"]
  if block["type"] == "text" and text is string then return { type = "input_text", text = text } end
  if block["type"] ~= "image" then return nil end
  local source = Json.object_of(block["source"])
  local media, data, url = source and source["media_type"], source and source["data"], source and source["url"]
  local at = if media is string and data is string then "data:" .. media .. ";base64," .. data
    elseif url is string then url else nil end
  return if at ~= nil then { type = "input_image", image_url = at, detail = "auto" } else nil end
end

--- Converts a tool result block to a Responses API item output, using a plain string when it contains only text.
local function output_of(block: {string: Json.Value}): Json.Value
  local failed = block["is_error"] == true
  local words: mut {string} = {}
  local parts: mut {Json.Value} = {}
  local only_words = true
  for _, item in ipairs(blocks_of(block["content"])) do
    local given = Json.object_of(item) or NO_INPUT
    local part, text = part_of(given), given["text"]
    if part ~= nil then parts[#parts + 1] = part end
    if text is string then words[#words + 1] = text else only_words = false end
  end
  if only_words then return (if failed then "Error: " else "" end) .. table.concat(words, "\n") end
  if failed then table.insert(parts, 1, { type = "input_text", text = "Error:" }) end
  return Json.array(parts)
end

--- Converts a reply block to a Responses API item, or returns nil for blocks not used here (such as another
--- provider's thinking).
local function item_of(block: {string: Json.Value}, phase?: Json.Value): {string: Json.Value}?
  local kind, text, summed = block["type"], block["text"], block["content"]
  if kind == "text" and text is string then
    local said: mut {string: Json.Value} = { type = "message", role = "assistant", content = text }
    if phase is string then said["phase"] = phase end
    return said
  elseif kind == "tool_use" then
    local id, name, input = block["id"], block["name"], block["input"]
    local args, _ = Json.encode(if input == nil then NO_INPUT else input end)
    return { type = "function_call", call_id = if id is string then id else "" end, name = if name is string then name else "" end,
      arguments = args or "{}" }
  elseif kind == "compaction" and summed is string then
    return { type = "message", role = "user", content = Compaction.SUMMED_UP .. summed }
  end
  return nil
end

--- Returns true if `details` (a message's `reasoning_details`) came from this provider ([`message`]): at least one
--- entry specifies a block. OpenRouter's entries for a model with the same name specify none.
local function ours(details: {Json.Value}): boolean
  for _, it in ipairs(details) do
    if Json.integer_of((Json.object_of(it) or NO_INPUT)["block"]) ~= nil then return true end
  end
  return false
end

--- Returns `messages` as request items for `model`, omitting reasoning when `drops_thinking` is true.
local function items_of(messages: {Json.Value}, model: string, drops_thinking: boolean): mut {Json.Value}
  local out: mut {Json.Value} = {}
  for _, each in ipairs(messages) do
    local message = Json.object_of(each) or NO_INPUT
    local blocks = blocks_of(message["content"])
    if message["role"] == "assistant" then
      -- Messages from `model` go back in their original order, including their reasoning ([`message`]).
      local details = if message["reasoning_model"] == model then Json.array_of(message["reasoning_details"]) else nil end
      local order = if details ~= nil and ours(details) then details else nil end
      for _, it in ipairs(order or {}) do
        local detail = Json.object_of(it) or NO_INPUT
        local at = Json.integer_of(detail["block"])
        local item: Json.Value? = if at == nil then (if drops_thinking then nil else it end) else item_of(Json.object_of(blocks[at]) or NO_INPUT, detail["phase"]) end
        if item ~= nil then out[#out + 1] = item end
      end
      if order == nil then
        for _, it in ipairs(blocks) do
          local item = item_of(Json.object_of(it) or NO_INPUT)
          if item ~= nil then out[#out + 1] = item end
        end
      end
    else
      local parts: mut {Json.Value} = {}
      for _, it in ipairs(blocks) do
        local block = Json.object_of(it) or NO_INPUT
        local id = block["tool_use_id"]
        if block["type"] == "tool_result" and id is string then
          out[#out + 1] = { type = "function_call_output", call_id = id, output = output_of(block) }
        else
          local part = part_of(block)
          if part ~= nil then parts[#parts + 1] = part end
        end
      end
      if #parts > 0 then
        out[#out + 1] = { type = "message", role = "user", content = Json.array(parts) }
      end
    end
  end
  return out
end

--- Returns `tools` as API function definitions.
local function functions(tools: Json.Value): {Json.Value}
  local out: mut {Json.Value} = {}
  for _, item in ipairs(Json.array_of(tools) or {}) do
    local tool = Json.object_of(item) or NO_INPUT
    local name, about, schema = tool["name"], tool["description"], tool["input_schema"]
    -- Strict mode is the API default and rejects schemas with optional fields.
    out[#out + 1] = { type = "function", name = if name is string then name else "" end, strict = false,
      description = if about is string then about else "" end, parameters = if schema == nil then NO_INPUT else schema end }
  end
  return out
end

--- Returns the request body for `input`. If `ask` is given, appends it as a user message after the conversation.
local function body_of(input: Provider.Input, ask?: string): {string: Json.Value}
  local items = items_of(input.messages, input.model, input.drops_thinking == true)
  if ask ~= nil then items[#items + 1] = { type = "message", role = "user", content = ask } end
  local between = if input.system ~= "" and input.where ~= "" then "\n\n" else "" end
  local out: mut {string: Json.Value} = {
    model = input.model,
    input = Json.array(items),
    max_output_tokens = input.max_tokens,
    stream = input.stream,
    store = false,
    include = Json.array({ "reasoning.encrypted_content" }),
    -- A summary leaves most of its tokens for text.
    reasoning = { effort = if ask ~= nil then "low" else input.effort end },
  }
  if input.system .. input.where ~= "" then
    out["instructions"] = input.system .. between .. input.where
  end
  local session = input.session
  if session ~= nil then out["prompt_cache_key"] = session end
  local fns = functions(input.tools)
  if #fns > 0 then out["tools"] = Json.array(fns) end
  if #fns > 0 and ask ~= nil then out["tool_choice"] = "none" end
  return out
end

--- Returns response `usage` counts in the Messages API format.
local function usage_of(usage: {string: Json.Value}): {string: Json.Value}
  local details = Json.object_of(usage["input_tokens_details"]) or NO_INPUT
  local asked, cached = Stream.count(usage["input_tokens"]), Stream.count(details["cached_tokens"])
  local written = Stream.count(details["cache_write_tokens"])
  if cached + written > asked then written = 0 end
  return { input_tokens = math.max(asked - cached - written, 0), output_tokens = Stream.count(usage["output_tokens"]),
    cache_read_input_tokens = cached, cache_creation_input_tokens = written }
end

--- Returns the text of a message item and whether it is a refusal.
local function words_of(item: {string: Json.Value}): string, boolean
  local words: mut {string} = {}
  local refused = false
  for _, it in ipairs(Json.array_of(item["content"]) or {}) do
    local part = Json.object_of(it) or NO_INPUT
    local text, refusal = part["text"], part["refusal"]
    if text is string then words[#words + 1] = text end
    if refusal is string then
      words[#words + 1] = refusal
      refused = true
    end
  end
  return table.concat(words), refused
end

--- Reads a streamed reply into a message. Its `reasoning_details` record the item order: reasoning items as received,
--- and other items by block index and phase.
local function message(read: Stream.Read, delta?: function(piece: Stream.Piece)): ({string: Json.Value}) | (nil, Failure)
  local items: mut {integer: {string: Json.Value}} = {}
  local last = -1
  local ended: {string: Json.Value}? = nil

  local whole, why = Stream.events(read, function(event: {string: Json.Value}): (boolean) | (nil, Failure)
    local kind, piece, at = event["type"], event["delta"], Json.integer_of(event["output_index"]) or 0
    if kind == "response.output_text.delta" or kind == "response.refusal.delta" then
      if delta ~= nil and piece is string and piece ~= "" then
        delta({ index = at, kind = "text_delta", text = piece })
      end
    elseif kind == "response.function_call_arguments.delta" then
      if delta ~= nil then delta({ index = at, kind = "input_json_delta" }) end
    elseif kind == "response.output_item.done" then
      items[at] = Json.object_of(event["item"]) or NO_INPUT
      last = math.max(last, at)
    elseif kind == "response.completed" or kind == "response.incomplete" or kind == "response.failed" then
      ended = Json.object_of(event["response"]) or NO_INPUT
    elseif kind == "error" then
      return nil, Failure.new("the stream failed: " .. Stream.said(if event["error"] == nil then event else event["error"] end))
    end
    return ended ~= nil
  end)
  if whole == nil then return nil, why end
  local response = ended
  if response == nil then return nil, Failure.new("the stream ended before its message did") end
  local used = Json.object_of(response["usage"])
  local usage: {string: Json.Value} = if used ~= nil then usage_of(used) else NO_INPUT end
  if response["status"] == "failed" then
    local why_failed = "the stream failed: " .. Stream.said(response["error"])
    if used == nil then return nil, Failure.new(why_failed) end
    return { failed = why_failed, usage = usage }
  end

  local content: mut {Json.Value} = {}
  local bad: mut {string: Json.Value} = {}
  local order: mut {Json.Value} = {}
  -- Number of `order` entries before the last content block: trailing reasoning is rejected if sent back.
  local followed = 0
  -- `told`: whether `order` holds information not in the content blocks.
  local calls, refused, told = false, false, false
  for at = 0, last do
    local item = items[at] or NO_INPUT
    local kind = item["type"]
    local before = #content
    if kind == "reasoning" and item["encrypted_content"] is string then
      order[#order + 1] = item
      told = true
    elseif kind == "message" then
      local text, refusal = words_of(item)
      refused = refused or refusal
      if text ~= "" then content[#content + 1] = { type = "text", text = text } end
    elseif kind == "function_call" then
      local id, name, raw = item["call_id"], item["name"], item["arguments"]
      if not (name is string) or name == "" then
        return nil, Failure.new("a tool call came with no name")
      end
      local call_id = if id is string and id ~= "" then id else "call_" .. tostring(at) end
      local input, wrong = Stream.input(if raw is string then raw else "" end)
      if input == nil then bad[call_id] = tostring(wrong) end
      calls = true
      content[#content + 1] = { type = "tool_use", id = call_id, name = name, input = input or NO_INPUT }
    end
    if #content > before then
      local place: mut {string: Json.Value} = { block = #content }
      local phase = item["phase"]
      if phase is string then
        place["phase"] = phase
        told = true
      end
      order[#order + 1] = place
      followed = #order
    end
  end
  local details = Json.object_of(response["incomplete_details"]) or NO_INPUT
  local cut = if response["status"] ~= "incomplete" then nil elseif details["reason"] == "content_filter" then "refusal"
    else "max_tokens" end
  local stop = if refused then "refusal" elseif cut ~= nil then cut
    elseif calls then "tool_use" else "end_turn" end
  local out: mut {string: Json.Value} = { type = "message", role = "assistant", content = Json.array(content),
    stop_reason = stop, usage = usage }
  if next(bad) ~= nil then out["bad_calls"] = bad end
  if told and followed > 0 then
    for at = #order, followed + 1, -1 do
      table.remove(order, at)
    end
    out["reasoning_details"] = Json.array(order)
  end
  local id, model = response["id"], response["model"]
  if id is string then out["id"] = id end
  if model is string then out["model"] = model end
  return out
end

local function explain(status: integer, text: string): string
  local decoded, _ = Json.decode_object(text)
  local err = decoded and decoded["error"]
  local told = if err ~= nil then Stream.said(err) else text end
  local at = "HTTP " .. tostring(status)
  if status == 401 then
    return "OpenAI refused the credential (" .. at .. "): check OPENAI_API_KEY. " .. told
  elseif status == 429 and told:find("insufficient_quota", 1, true) ~= nil then
    return "OpenAI has no credit left for this key (" .. at .. "): add some at https://platform.openai.com/settings/organization/billing. " ..
      "A ChatGPT plan pays for no API use. " .. told
  elseif status == 404 then
    return "OpenAI has no such model, or not for this key (" .. at .. "): check its name against " ..
      "https://developers.openai.com/api/docs/models. " .. told
  end
  return at .. ": " .. told
end

OpenAI.provider = {
  name = "openai",
  base_url = ROOT,
  path = function(_: string): string return "/responses" end,
  betas = "",
  warms = false,
  diagnoses = false,
  refuses_thinking = "invalid_encrypted_content",
  reports_cost = false,
  takes_audio = false,
  -- The API does not report model context sizes. The smallest reasoning model supports over twice the compaction
  -- threshold.
  context = function(_: string, _: function(path: string): string?): Provider.Context?
    return nil
  end,
  compact_at = 150000,
  summary = function(input: Provider.Input): {string: Json.Value}
    return body_of(input, Compaction.ASK)
  end,
  headers = function(signed: {string: string}): {string: string} return Auth.headers(signed) end,
  body = function(input: Provider.Input): {string: Json.Value} return body_of(input) end,
  message = message,
  explain = explain,
}

return OpenAI
