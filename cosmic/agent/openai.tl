--- @public
--- OpenAI as a [`cosmic.agent.provider`]: its models, those of Codex too, through its Responses API. Use it with
--- `cosmic agent --model sol`, or `astra`, `terra` or `luna` (the latest of each, [`OpenAI.MODELS`]), or with a model as
--- OpenAI names it (`--model gpt-6.2-sol`; https://developers.openai.com/api/docs/models lists them). A model must take
--- function tools and a reasoning effort: gpt-5 or later.
---
--- It signs with OPENAI_API_KEY, a key of https://platform.openai.com/api-keys, sent as a bearer token and never kept or
--- shown. OPENAI_BASE_URL, where set, replaces https://api.openai.com/v1.
---
--- The conversation stays in the Messages API's form, and here (`store` is false: OpenAI is asked to keep none). A request
--- shows it as the Responses API's items: the system prompt as its instructions, a message, a call of a tool and its
--- output each an item. The model's reasoning comes encrypted; the conversation keeps it on the reply, in
--- its place among the reply's items, and sends it back to the model that wrote it, so the model keeps its thinking across
--- tool turns. --effort goes as the request's reasoning effort. A call whose arguments are not JSON is
--- named in the message's `bad_calls`, so the model is told and sends it again.
---
--- A long conversation is summed up as [`cosmic.agent.compaction`] says, at 150k tokens at most, the summary sent as a
--- user message. The cache is OpenAI's own, which needs no mark and no warming: each request names its session
--- (`prompt_cache_key`), so that a conversation goes to the server that holds its cache. A reply does not say what it
--- cost: that is counted at the list prices ([`Agent.cost`]), which a project's faster service tier exceeds.

local Auth = require("cosmic.agent.auth")
local Compaction = require("cosmic.agent.compaction")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Provider = require("cosmic.agent.provider")
local Stream = require("cosmic.agent.stream")
local Sse = require("cosmic.http.sse")

local record OpenAI
  --- OpenAI's Responses API.
  provider: Provider
  --- The latest of each of its families, by the name `--model` takes.
  MODELS: {string: string}
  --- The most tokens a prompt may hold before the higher prices of a model apply to all of it.
  SHORT_PROMPT: integer
  --- https://api.openai.com/v1, or what OPENAI_BASE_URL says in its place.
  base_url: function(env: function(string): string?): string
  --- Signs with OPENAI_API_KEY.
  sign: function(env: function(string): string?): (Auth.Sign) | (nil, Failure)
end

OpenAI.MODELS = { astra = "gpt-6.3-astra", sol = "gpt-6.2-sol", terra = "gpt-6.1-terra", luna = "gpt-6-luna" }
OpenAI.SHORT_PROMPT = 272000

local ROOT <const> = "https://api.openai.com/v1"
local NO_INPUT <const>: {string: Json.Value} = {}

--- https://api.openai.com/v1, or what OPENAI_BASE_URL says in its place.
function OpenAI.base_url(env: function(string): string?): string
  return Auth.root(env, "OPENAI_BASE_URL", ROOT)
end

--- Signs with OPENAI_API_KEY.
function OpenAI.sign(env: function(string): string?): (Auth.Sign) | (nil, Failure)
  return Auth.bearer(env, "OPENAI_API_KEY", "cosmic.agent.openai")
end

--- The blocks of a message's content, which is a string or blocks.
local function blocks_of(content?: Json.Value): {Json.Value}
  if content is string then return { { type = "text", text = content } } end
  return Json.array_of(content) or {}
end

--- A block of the user's or of a tool's result as a part of an item; nil for one that the API takes no part of.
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

--- What a call of a tool gave, as its item's output: a string where it is words alone.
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

--- A block of a reply as an item; nil for one that is none here (another provider's thinking).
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

--- Whether `details`, a message's `reasoning_details`, are of this provider ([`message`]): one of them names a block.
--- OpenRouter's, of a model by the same name, name none.
local function ours(details: {Json.Value}): boolean
  for _, it in ipairs(details) do
    if Json.integer_of((Json.object_of(it) or NO_INPUT)["block"]) ~= nil then return true end
  end
  return false
end

--- The conversation as the items of a request to `model`; its reasoning left out where `drops_thinking`.
local function items_of(messages: {Json.Value}, model: string, drops_thinking: boolean): mut {Json.Value}
  local out: mut {Json.Value} = {}
  for _, each in ipairs(messages) do
    local message = Json.object_of(each) or NO_INPUT
    local blocks = blocks_of(message["content"])
    if message["role"] == "assistant" then
      -- What the model that is asked wrote goes back in the order it came, its reasoning among it ([`message`]).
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

--- The tools as the API's functions.
local function functions(tools: Json.Value): {Json.Value}
  local out: mut {Json.Value} = {}
  for _, item in ipairs(Json.array_of(tools) or {}) do
    local tool = Json.object_of(item) or NO_INPUT
    local name, about, schema = tool["name"], tool["description"], tool["input_schema"]
    -- Not strict, which is the default there and refuses a schema with an optional field.
    out[#out + 1] = { type = "function", name = if name is string then name else "" end, strict = false,
      description = if about is string then about else "" end, parameters = if schema == nil then NO_INPUT else schema end }
  end
  return out
end

--- The body of a request for `input`, with `ask`, where one is given, as the user's words after the conversation.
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
    -- A summary leaves the most of its tokens for its words.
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

--- A count of tokens a reply gives, held to 0 to 2^53, so that counts add up to an integer.
local function count(v?: Json.Value): integer
  return math.max(0, math.min(Json.integer_of(v) or 0, 1 << 53))
end

--- What an error object says, as the API wrote it.
local function said(e?: Json.Value): string
  local err = Json.object_of(e) or NO_INPUT
  local message, code = err["message"], err["code"]
  return (if code is string then code .. ": " else "" end) .. (if message is string then message else "an error" end)
end

--- What `usage`, a response's, counts, as the Messages API counts it.
local function usage_of(usage: {string: Json.Value}): {string: Json.Value}
  local details = Json.object_of(usage["input_tokens_details"]) or NO_INPUT
  local asked, cached = count(usage["input_tokens"]), count(details["cached_tokens"])
  local written = count(details["cache_write_tokens"])
  if cached + written > asked then written = 0 end
  return { input_tokens = math.max(asked - cached - written, 0), output_tokens = count(usage["output_tokens"]),
    cache_read_input_tokens = cached, cache_creation_input_tokens = written }
end

--- The words of a message item, and whether it is a refusal.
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

--- The message of a streamed reply. Its `reasoning_details` say the order its items came in: a reasoning item as it came,
--- any other as the number of its block, and its phase.
local function message(read: Stream.Read, delta?: function(piece: Stream.Piece)): ({string: Json.Value}) | (nil, Failure)
  local items: mut {integer: {string: Json.Value}} = {}
  local last = -1
  local ended: {string: Json.Value}? = nil
  local started = false

  local function act(data: string): (true) | (nil, Failure)
    -- OpenRouter's Responses API, which this can be pointed at, ends as its chat completions do.
    if data:match("^%s*%[DONE%]%s*$") then return true end
    local event, bad = Json.decode_object(data, { null_value = Json.null })
    if event == nil then return nil, Failure.within(bad, "a streamed event is not JSON") end
    started = true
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
      return nil, Failure.new("the stream failed: " .. said(if event["error"] == nil then event else event["error"] end))
    end
    return true
  end

  local ok, why = Sse.read(read, function(event: Sse.Received): (boolean) | (nil, Failure)
    local fine, act_why = act(event.data)
    if not fine then return nil, act_why end
    return ended == nil
  end, { partial = true, max_bytes = 64 * 1024 * 1024 })
  if ok == nil then return nil, why end
  if not started then return nil, Failure.new("the stream ended before its message began") end
  local response = ended
  if response == nil then return nil, Failure.new("the stream ended before its message did") end
  local used = Json.object_of(response["usage"])
  local usage: {string: Json.Value} = if used ~= nil then usage_of(used) else NO_INPUT end
  if response["status"] == "failed" then
    local why_failed = "the stream failed: " .. said(response["error"])
    if used == nil then return nil, Failure.new(why_failed) end
    return { failed = why_failed, usage = usage }
  end

  local content: mut {Json.Value} = {}
  local bad: mut {string: Json.Value} = {}
  local order: mut {Json.Value} = {}
  -- How many of `order` stand before the last block: reasoning that nothing follows is refused when it is sent back.
  local followed = 0
  -- `told`: whether `order` says more than the blocks do.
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
      local input: Json.Value = NO_INPUT
      if raw is string and not raw:match("^%s*$") then
        local decoded, input_bad = Json.decode_object(raw, { null_value = Json.null })
        if decoded == nil then
          bad[call_id] = "its arguments are not a JSON object (" .. tostring(input_bad) .. "): " .. raw:sub(1, 200)
        else
          input = decoded
        end
      end
      calls = true
      content[#content + 1] = { type = "tool_use", id = call_id, name = name, input = input }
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
  local told = if err ~= nil then said(err) else text end
  local at = "HTTP " .. tostring(status)
  if status == 401 then
    return "OpenAI refused the credential (" .. at .. "): check OPENAI_API_KEY. " .. told
  elseif status == 429 and told:find("insufficient_quota", 1, true) ~= nil then
    return "OpenAI has no credit left for this key (" .. at .. "): add some at https://platform.openai.com/settings/organization/billing. " ..
      "A ChatGPT plan pays for no API use. " .. told
  elseif status == 404 then
    return "OpenAI has no such model, or not for this key (" .. at .. "): check --model against " ..
      "https://developers.openai.com/api/docs/models. " .. told
  end
  return at .. ": " .. told
end

OpenAI.provider = {
  name = "openai",
  base_url = ROOT,
  path = "/responses",
  betas = "",
  warms = false,
  diagnoses = false,
  refuses_thinking = "invalid_encrypted_content",
  reports_cost = false,
  takes_audio = false,
  -- The API does not say what a model takes. The least of those that reason takes over twice what a summary waits for.
  context = function(_: string, _: function(path: string): string?): Provider.Context?
    return nil
  end,
  compact_at = 150000,
  summary = function(input: Provider.Input): {string: Json.Value}
    return body_of(input, Compaction.ASK)
  end,
  headers = function(signed: {string: string}): {string: string}
    local out: mut {string: string} = { ["content-type"] = "application/json" }
    for name, value in pairs(signed) do
      out[name] = value
    end
    return out
  end,
  body = function(input: Provider.Input): {string: Json.Value} return body_of(input) end,
  message = message,
  explain = explain,
}

return OpenAI
