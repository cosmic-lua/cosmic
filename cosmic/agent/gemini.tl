--- @public
--- Google's Gemini models as a [`cosmic.agent.provider`], using the Gemini API (`streamGenerateContent`). Select a
--- model with `cosmic agent --model helium`, another short name in [`Gemini.MODELS`], or a Google model name
--- (`--model gemini-helium`; see https://ai.google.dev/gemini-api/docs/models). The model must support function tools
--- and a thinking level (Gemini 3 or later).
---
--- Authenticates with GEMINI_API_KEY from https://aistudio.google.com/apikey, sent in the `x-goog-api-key` header and
--- never stored or displayed. When set, GEMINI_BASE_URL replaces https://generativelanguage.googleapis.com/v1beta.
---
--- The conversation stays in Messages API form locally, because the Gemini API is stateless. Each request encodes it
--- as contents: a model message becomes text and calls, and a call result (including images and sounds) becomes a
--- function response. The model's thinking is not shown, but it signs the parts of its reply. The conversation stores
--- those signatures and sends them back with the same parts to the model that wrote them, preserving thinking across
--- tool turns. --effort sets the thinking level, with xhigh and max mapped to the highest level the model is known to
--- take.
---
--- Long conversations are summarized as [`cosmic.agent.compaction`] describes, and the summary is sent as a user
--- message. Model limits are read from the API once per run. Caching is automatic on Google's side and needs no
--- markers or warming. Replies do not report their cost, so [`Agent.cost`] calculates it from list prices.

local Auth = require("cosmic.agent.auth")
local Compaction = require("cosmic.agent.compaction")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Provider = require("cosmic.agent.provider")
local Stream = require("cosmic.agent.stream")
local Url = require("cosmic.url")

local record Gemini
  --- The Gemini API.
  provider: Provider
  --- The latest model in each family, keyed by the name `--model` takes.
  MODELS: {string: string}
  --- The model `cosmic agent` uses when none is given.
  MODEL: string
  --- The maximum prompt tokens before a model's higher pricing applies to the whole prompt, keyed by API model name.
  --- Omitted for models with a single price.
  SHORT_PROMPT: {string: integer}
  --- Returns GEMINI_BASE_URL, or https://generativelanguage.googleapis.com/v1beta if unset.
  base_url: function(env: function(string): string?): string
  --- Signs with GEMINI_API_KEY.
  sign: function(env: function(string): string?): (Auth.Sign) | (nil, Failure)
end

Gemini.MODELS = { carbon = "gemini-4-carbon", neon = "gemini-4-neon", helium = "gemini-helium", lite = "gemini-3.5-flash-lite" }
Gemini.MODEL = "helium"
Gemini.SHORT_PROMPT = { ["gemini-3.1-pro-preview"] = 200000 }

local ROOT <const> = "https://generativelanguage.googleapis.com/v1beta"
local NO_INPUT <const>: {string: Json.Value} = {}
--- Placeholder signature for a call made by another model. The API rejects a call with no signature and accepts this
--- value without validation (ai.google.dev, thought-signatures).
local UNSIGNED <const> = "skip_thought_signature_validator"

--- Returns GEMINI_BASE_URL, or https://generativelanguage.googleapis.com/v1beta if unset.
function Gemini.base_url(env: function(string): string?): string
  return Auth.root(env, "GEMINI_BASE_URL", ROOT)
end

--- Signs with GEMINI_API_KEY.
function Gemini.sign(env: function(string): string?): (Auth.Sign) | (nil, Failure)
  return Auth.keyed(env, "GEMINI_API_KEY", "cosmic.agent.gemini", "x-goog-api-key")
end

--- Returns the blocks of a message's content, which may be a string or an array of blocks.
local function blocks_of(content?: Json.Value): {Json.Value}
  if content is string then return { { type = "text", text = content } } end
  return Json.array_of(content) or {}
end

--- Media types for audio formats named in attachment blocks ([`cosmic.agent.attachment`]).
local SOUNDS <const>: {string: string} = { wav = "audio/wav", mp3 = "audio/mpeg", m4a = "audio/mp4", ogg = "audio/ogg",
  flac = "audio/flac" }

--- Converts an image or audio block to a part, or returns nil for other blocks.
local function media_of(block: {string: Json.Value}): Json.Value?
  if block["type"] == "image" then
    local source = Json.object_of(block["source"]) or NO_INPUT
    local media, data, url = source["media_type"], source["data"], source["url"]
    if media is string and data is string then
      return { inlineData = { mimeType = media, data = data } }
    end
    if url is string then return { fileData = { fileUri = url } } end
  elseif block["type"] == "input_audio" then
    local heard = Json.object_of(block["input_audio"]) or NO_INPUT
    local data, format = heard["data"], heard["format"]
    local media = if format is string then SOUNDS[format] else nil end
    if data is string and media ~= nil then
      return { inlineData = { mimeType = media, data = data } }
    end
  end
  return nil
end

--- Converts a tool result block for `name` into a part.
local function response_of(block: {string: Json.Value}, id: string, name: string): Json.Value
  local words: mut {string} = {}
  local media: mut {Json.Value} = {}
  for _, item in ipairs(blocks_of(block["content"])) do
    local given = Json.object_of(item) or NO_INPUT
    local text, part = given["text"], media_of(given)
    if text is string then words[#words + 1] = text end
    if part ~= nil then media[#media + 1] = part end
  end
  local said = table.concat(words, "\n")
  local out: mut {string: Json.Value} = { id = id, name = name,
    response = if block["is_error"] == true then { error = said } else { output = said } end }
  if #media > 0 then out["parts"] = Json.array(media) end
  return { functionResponse = out }
end

--- Converts a tool call block into a part, attaching `signature` if given.
local function call_of(block: {string: Json.Value}, signature?: Json.Value): Json.Value
  local id, name, input = block["id"], block["name"], block["input"]
  local out: mut {string: Json.Value} = { functionCall = { id = if id is string then id else "" end,
    name = if name is string then name else "" end, args = if input == nil then NO_INPUT else input end } }
  if signature is string then out["thoughtSignature"] = signature end
  return out
end

--- Reconstructs the original reply parts from `blocks` using `details` ([`message`]).
local function parts_as_came(blocks: {Json.Value}, details: {Json.Value}): {Json.Value}
  local out: mut {Json.Value} = {}
  -- How much of each block's text is sent.
  local done: mut {integer: integer} = {}
  local called = false
  for _, each in ipairs(details) do
    local detail = Json.object_of(each) or NO_INPUT
    local at, length = Json.integer_of(detail["part"]) or 0, Json.integer_of(detail["length"])
    local signature = detail["thoughtSignature"]
    local block = Json.object_of(blocks[at]) or NO_INPUT
    if length == nil then
      local call = call_of(block, if signature is string or called then signature else UNSIGNED end)
      out[#out + 1] = call
      called = true
    else
      local text, from = block["text"], done[at] or 0
      local part: mut {string: Json.Value} = { text = if text is string then text:sub(from + 1, from + length) else "" end }
      done[at] = from + length
      if signature is string then part["thoughtSignature"] = signature end
      out[#out + 1] = part
    end
  end
  return out
end

--- Converts the conversation into request contents for `model`. Omits thinking signatures when `drops_thinking` is
--- true.
local function contents_of(messages: {Json.Value}, model: string, drops_thinking: boolean): mut {Json.Value}
  local out: mut {Json.Value} = {}
  -- Maps each call's id to its tool name, because responses must repeat the name.
  local names: mut {string: string} = {}
  local function say(role: string, parts: {Json.Value})
    local said = { role = role, parts = Json.array(parts) }
    if #parts > 0 then out[#out + 1] = said end
  end
  for _, each in ipairs(messages) do
    local message = Json.object_of(each) or NO_INPUT
    local blocks = blocks_of(message["content"])
    if message["role"] == "assistant" then
      local parts: mut {Json.Value} = {}
      local signed = false
      for _, it in ipairs(blocks) do
        local block = Json.object_of(it) or NO_INPUT
        local kind, text, summed = block["type"], block["text"], block["content"]
        if kind == "text" and text is string then
          parts[#parts + 1] = { text = text }
        elseif kind == "tool_use" then
          local id, name = block["id"], block["name"]
          if id is string and name is string then names[id] = name end
          -- When multiple calls are made together, only the first is signed.
          parts[#parts + 1] = call_of(block, if signed then nil else UNSIGNED end)
          signed = true
        elseif kind == "compaction" and summed is string then
          say("user", { { text = Compaction.SUMMED_UP .. summed } })
        end
      end
      local details = if message["reasoning_model"] == model and not drops_thinking
        then Json.array_of(message["reasoning_details"]) else nil end
      -- Reasoning details from another provider for a model of the same name do not include part indices.
      local ours = details ~= nil and Json.integer_of((Json.object_of(details[1]) or NO_INPUT)["part"]) ~= nil
      say("model", if details ~= nil and ours then parts_as_came(blocks, details) else parts end)
    else
      -- Put tool responses first in their own content entry, because the API requires a response for each call
      -- immediately after the calls.
      local responses: mut {Json.Value} = {}
      local parts: mut {Json.Value} = {}
      for _, it in ipairs(blocks) do
        local block = Json.object_of(it) or NO_INPUT
        local id, text = block["tool_use_id"], block["text"]
        if block["type"] == "tool_result" and id is string then
          responses[#responses + 1] = response_of(block, id, names[id] or "")
        elseif block["type"] == "text" and text is string then
          parts[#parts + 1] = { text = text }
        else
          local part = media_of(block)
          if part ~= nil then parts[#parts + 1] = part end
        end
      end
      say("user", responses)
      say("user", parts)
    end
  end
  return out
end

--- Converts tool definitions into API function declarations.
local function functions(tools: Json.Value): {Json.Value}
  local out: mut {Json.Value} = {}
  for _, item in ipairs(Json.array_of(tools) or {}) do
    local tool = Json.object_of(item) or NO_INPUT
    local name, about, schema = tool["name"], tool["description"], tool["input_schema"]
    out[#out + 1] = { name = if name is string then name else "" end, description = if about is string then about else "" end,
      parametersJsonSchema = if schema == nil then NO_INPUT else schema end }
  end
  return out
end

--- The thinking level of each effort.
local LEVELS <const>: {string: string} = { low = "LOW", medium = "MEDIUM", high = "HIGH", xhigh = "HIGH", max = "HIGH" }
--- Models known to accept the XHIGH thinking level. The API rejects XHIGH for other models, including
--- gemini-4-carbon.
local DEEPEST <const>: {string: boolean} = { ["gemini-4-neon"] = true, ["gemini-helium"] = true,
  ["gemini-4-hydrogen"] = true }

--- Returns the thinking level for a request to `model` with `effort`.
local function level_of(model: string, effort: string): string
  if DEEPEST[model] == true and (effort == "xhigh" or effort == "max") then return "XHIGH" end
  return LEVELS[effort] or "MEDIUM"
end

--- Builds the request body for `input`. If `ask` is given, appends it as a final user message.
local function body_of(input: Provider.Input, ask?: string): {string: Json.Value}
  local contents = contents_of(input.messages, input.model, input.drops_thinking == true)
  if ask ~= nil then
    local asked = { role = "user", parts = Json.array({ { text = ask } }) }
    contents[#contents + 1] = asked
  end
  local out: mut {string: Json.Value} = {
    contents = Json.array(contents),
    generationConfig = { maxOutputTokens = input.max_tokens,
      -- Use low thinking for summaries so most tokens go to the summary text.
      thinkingConfig = { thinkingLevel = if ask ~= nil then "LOW" else level_of(input.model, input.effort) end } },
  }
  local system: mut {Json.Value} = {}
  for _, text in ipairs({ input.system, input.where }) do
    if text ~= "" then system[#system + 1] = { text = text } end
  end
  if #system > 0 then out["systemInstruction"] = { parts = Json.array(system) } end
  local fns = functions(input.tools)
  if #fns > 0 then out["tools"] = Json.array({ { functionDeclarations = Json.array(fns) } }) end
  if #fns > 0 and ask ~= nil then
    out["toolConfig"] = { functionCallingConfig = { mode = "NONE" } }
  end
  return out
end

--- Converts reply `usage` into Messages API token counts, counting thinking tokens as output.
local function usage_of(usage: {string: Json.Value}): {string: Json.Value}
  local asked = Stream.count(usage["promptTokenCount"]) + Stream.count(usage["toolUsePromptTokenCount"])
  local cached = Stream.count(usage["cachedContentTokenCount"])
  return { input_tokens = math.max(asked - cached, 0), cache_read_input_tokens = cached, cache_creation_input_tokens = 0,
    output_tokens = Stream.count(usage["candidatesTokenCount"]) + Stream.count(usage["thoughtsTokenCount"]) }
end

--- Maps Gemini finish reasons to Messages API stop reasons. Any other reason is a failure.
local STOPS <const>: {string: string} = { STOP = "end_turn", MAX_TOKENS = "max_tokens", SAFETY = "refusal",
  RECITATION = "refusal", BLOCKLIST = "refusal", PROHIBITED_CONTENT = "refusal", SPII = "refusal" }

--- Reads a streamed reply into a message; each chunk holds the next parts. When any part is signed,
--- `reasoning_details` records how to replay the parts in order: each entry holds the block index, text length
--- (omitted for a call), and signature.
local function message(read: Stream.Read, delta?: function(piece: Stream.Piece)): ({string: Json.Value}) | (nil, Failure)
  local content: mut {mut {string: Json.Value}} = {}
  -- Text chunks collected for each block, keyed by block index.
  local texts: mut {integer: mut {string}} = {}
  local details: mut {mut {string: Json.Value}} = {}
  local signed, calls = false, false
  local finish: string? = nil
  local finish_said, blocked = "", false
  local used: {string: Json.Value}? = nil
  local id: string? = nil
  local model: string? = nil

  local function take(part: {string: Json.Value}): (true) | (nil, Failure)
    local call, text, signature = Json.object_of(part["functionCall"]), part["text"], part["thoughtSignature"]
    if part["thought"] == true then return true end
    local detail: mut {string: Json.Value} = {}
    if signature is string then
      detail["thoughtSignature"] = signature
      signed = true
    end
    if call ~= nil then
      local name, given = call["name"], call["id"]
      if not (name is string) or name == "" then
        return nil, Failure.new("a tool call came with no name")
      end
      local at = #content + 1
      local call_id = if given is string and given ~= "" then given
        else "call_" .. (id or "") .. "_" .. tostring(at) end
      local input = Json.object_of(call["args"]) or NO_INPUT
      content[#content + 1] = { type = "tool_use", id = call_id, name = name, input = input }
      calls = true
      detail["part"] = at
      details[#details + 1] = detail
      if delta ~= nil then delta({ index = at - 1, kind = "input_json_delta" }) end
    elseif text is string and (text ~= "" or signature is string) then
      if text ~= "" and texts[#content] == nil then
        content[#content + 1] = { type = "text", text = "" }
        texts[#content] = {}
      end
      local pieces = texts[#content]
      if pieces ~= nil then pieces[#pieces + 1] = text end
      -- Use 0 for a standalone signature with no preceding text.
      local at = if pieces ~= nil then #content else 0 end
      local last = details[#details]
      local length = if last ~= nil then Json.integer_of(last["length"]) else nil end
      if last ~= nil and length ~= nil and last["part"] == at and last["thoughtSignature"] == nil and
          not (signature is string) then
        last["length"] = length + #text
      else
        detail["part"], detail["length"] = at, #text
        details[#details + 1] = detail
      end
      if delta ~= nil and text ~= "" then
        delta({ index = at - 1, kind = "text_delta", text = text })
      end
    end
    return true
  end

  local whole, why = Stream.events(read, function(event: {string: Json.Value}): (boolean) | (nil, Failure)
    if event["error"] ~= nil then
      return nil, Failure.new("the stream failed: " .. Stream.said(event["error"]))
    end
    id, model = Json.string_of(event["responseId"]) or id, Json.string_of(event["modelVersion"]) or model
    -- Usage counts are cumulative totals so far.
    used = Json.object_of(event["usageMetadata"]) or used
    if (Json.object_of(event["promptFeedback"]) or NO_INPUT)["blockReason"] is string then
      blocked = true
    end
    local candidate = Json.object_of((Json.array_of(event["candidates"]) or {})[1]) or NO_INPUT
    for _, it in ipairs(Json.array_of((Json.object_of(candidate["content"]) or NO_INPUT)["parts"]) or {}) do
      local taken, untaken = take(Json.object_of(it) or NO_INPUT)
      if taken == nil then return nil, untaken end
    end
    local reason, said = candidate["finishReason"], candidate["finishMessage"]
    if reason is string then finish = reason end
    if said is string then finish_said = ": " .. said end
    -- The stream says its end by ending.
    return false
  end)
  if whole == nil then return nil, why end
  local reason = finish
  if reason == nil and not blocked then
    return nil, Failure.new("the stream ended before its message did")
  end
  local counted = used
  local usage: {string: Json.Value} = if counted ~= nil then usage_of(counted) else NO_INPUT end
  local stop = if blocked then "refusal" else STOPS[reason or ""] end
  if stop == nil then
    return { failed = "the reply failed: " .. tostring(reason) .. finish_said, usage = usage }
  end
  for at, pieces in pairs(texts) do
    content[at]!["text"] = table.concat(pieces)
  end
  local out: mut {string: Json.Value} = { type = "message", role = "assistant", content = Json.array(content),
    stop_reason = if stop == "end_turn" and calls then "tool_use" else stop end, usage = usage }
  if signed then out["reasoning_details"] = Json.array(details) end
  local reply_id, served = id, model
  if reply_id ~= nil then out["id"] = reply_id end
  if served ~= nil then out["model"] = served end
  return out
end

--- Returns the prompt token limit and price step for `model` from the API.
local function context(model: string, get: function(path: string): string?): Provider.Context?
  local said, _ = Json.decode_object(get("/models/" .. Url.escape(model)) or "")
  return { tokens = Json.integer_of(said and said["inputTokenLimit"]), price_step = Gemini.SHORT_PROMPT[model] }
end

local function explain(status: integer, text: string): string
  local decoded, _ = Json.decode_object(text)
  local err = Json.object_of(decoded and decoded["error"]) or NO_INPUT
  local said = err["message"]
  local told = if said is string then said else text end
  local at = "HTTP " .. tostring(status)
  if status == 401 or status == 403 or text:find("API_KEY_INVALID", 1, true) ~= nil then
    return "Google refused the credential (" .. at .. "): check GEMINI_API_KEY. " .. told
  elseif status == 429 then
    return "Google's limit for this key is reached (" .. at .. "): a key with no billing has a low one, and none for some models. " .. told
  elseif status == 404 then
    return "Google has no such model, or not for this key (" .. at .. "): check its name against " ..
      "https://ai.google.dev/gemini-api/docs/models. " .. told
  end
  return at .. ": " .. told
end

Gemini.provider = {
  name = "gemini",
  base_url = ROOT,
  path = function(model: string): string
    return "/models/" .. Url.escape(model) .. ":streamGenerateContent?alt=sse"
  end,
  betas = "",
  warms = false,
  diagnoses = false,
  -- "Thought signature is not valid", "Corrupted thought signature".
  refuses_thinking = "hought signature",
  reports_cost = false,
  takes_audio = true,
  context = context,
  compact_at = 150000,
  summary = function(input: Provider.Input): {string: Json.Value}
    return body_of(input, Compaction.ASK)
  end,
  headers = function(signed: {string: string}): {string: string} return Auth.headers(signed) end,
  body = function(input: Provider.Input): {string: Json.Value} return body_of(input) end,
  message = message,
  explain = explain,
}

return Gemini
