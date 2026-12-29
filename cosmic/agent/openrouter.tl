--- @public
--- OpenRouter as a [`cosmic.agent.provider`]: models from many vendors behind one key, through OpenAI's chat
--- completions API with tool calls. Use it with
--- `cosmic agent --provider openrouter --model anthropic/claude-haiku-5.5`, or another `maker/model` that supports
--- tools (listed at https://openrouter.ai/models).
---
--- Requests authenticate with OPENROUTER_API_KEY as a bearer token; the key is never stored or shown. If
--- OPENROUTER_BASE_URL is set, it replaces https://openrouter.ai/api/v1.
---
--- The conversation stays in the Messages API format. Each request converts it to chat messages: the system prompt
--- first, tool results as role tool messages, and thinking blocks omitted. An image or sound in a tool result goes in
--- a user message after the tool results, because a role tool message holds only text.
---
--- Streamed chunks reassemble into one message: text, decoded tool calls, and `reasoning_details`. If a tool call's
--- arguments are not valid JSON (for example, cut off by max_tokens), the message lists it in `bad_calls` so the
--- model can send it again. The conversation keeps `reasoning_details` on the message and sends them back so a
--- reasoning model keeps its thinking across tool turns. Usage comes from OpenRouter, whose `cost` (USD) gives every
--- model a request cost. --effort sets the request's reasoning effort, with xhigh and max mapped to high.
---
--- A long conversation is summarized per [`cosmic.agent.compaction`], with the summary sent as a user message. Once
--- per run, the model's context size and the prompt size where token prices increase are read from OpenRouter's
--- endpoint list. When those are unavailable (a router such as openrouter/auto has no single context size), the
--- conversation is summarized at 100k tokens.
---
--- There is no cache warming; caching is the underlying provider's. OpenAI, DeepSeek, and similar providers cache
--- automatically. Anthropic models cache marked points: each request marks the system prompt and the end of the
--- conversation so the next request reads it from the cache. From Claude 4.6 on, summary requests read it from the
--- cache too. For Google's Gemini models, each request marks the system prompt, and the models cache the rest
--- automatically. Each request sends `session_id` so OpenRouter routes the conversation to the server holding its
--- cache.

local Auth = require("cosmic.agent.auth")
local Compaction = require("cosmic.agent.compaction")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Provider = require("cosmic.agent.provider")
local Stream = require("cosmic.agent.stream")

local record OpenRouter
  --- OpenRouter's chat completions API.
  provider: Provider
  --- The default model for `cosmic agent` when none is specified.
  MODEL: string
  --- Returns the API root URL from OPENROUTER_BASE_URL via `env`, or the default.
  base_url: function(env: function(string): string?): string
  --- Returns a request signer using the key from `env`, or nil and a failure if no key is set.
  sign: function(env: function(string): string?): (Auth.Sign) | (nil, Failure)
  --- Token threshold for summarizing the conversation when the model's context size is unknown (below the 128k limit
  --- common to many models).
  COMPACT_AT: integer
  --- Returns prompt limits for `model` ([`Provider.context`]) fetched via `get`: the largest endpoint context size,
  --- the lowest prompt size with higher pricing, and whether images are unsupported. Returns nil if unavailable.
  context: function(model: string, get: function(path: string): string?): Provider.Context?
  --- Returns tool-capable model names for `--model`, ordered by popularity, fetched from the API via `get`. Returns
  --- nil if none are found. Colon-suffixed variants are excluded, except free ones.
  models: function(get: function(path: string): string?): {string}?
end

OpenRouter.COMPACT_AT = 100000
OpenRouter.MODEL = "anthropic/claude-sonnet-5.6"

--- Minimum pricing-tier threshold worth compacting for. Below this (for example, Qwen's 32000 tier), the system
--- prompt, tools, and latest turn leave little to summarize, causing repeated compactions.
local LEAST_STEP <const> = 64000

--- Routing suffixes that follow a model name and do not identify a separate model.
local ROUTED <const>: {string: boolean} = { nitro = true, floor = true, online = true, exacto = true }

--- Returns prompt limits for `model`, or nil if unavailable.
function OpenRouter.context(model: string, get: function(path: string): string?): Provider.Context?
  local name = model
  local plain, variant = model:match("^(.*):([%w%-]+)$")
  if plain ~= nil and variant ~= nil and ROUTED[variant] == true then name = plain end
  -- A router's own context is not that of the model it picks.
  if name:sub(1, 11) == "openrouter/" then return nil end
  -- Allow only valid model-name characters because `name` goes into a URL path.
  if name:match("^[%w%-._~]+/[%w%-._~:]+$") == nil then return nil end
  local text = get("/models/" .. name .. "/endpoints")
  local decoded, _ = Json.decode_object(text or "")
  local data = Json.object_of(decoded and decoded["data"])
  local most: integer? = nil
  local step: integer? = nil
  for _, item in ipairs(Json.array_of(data and data["endpoints"]) or {}) do
    local endpoint = Json.object_of(item)
    local takes = Json.integer_of(endpoint and endpoint["context_length"])
    if takes ~= nil and takes > 0 and (most == nil or takes > most) then most = takes end
    -- Use the lowest threshold across all endpoints because the serving endpoint is unknown beforehand.
    -- `"pricing":{"prompt":"0.0000001","overrides":[{"min_prompt_tokens":100000,"prompt":"0.0000005"}]}`
    local pricing = Json.object_of(endpoint and endpoint["pricing"])
    for _, each in ipairs(Json.array_of(pricing and pricing["overrides"]) or {}) do
      local override = Json.object_of(each)
      local from = Json.integer_of(override and override["min_prompt_tokens"])
      if from ~= nil and from >= LEAST_STEP and (step == nil or from < step) then step = from end
    end
  end
  if most == nil then return nil end
  local built = Json.object_of(data and data["architecture"])
  local reads = Json.array_of(built and built["input_modalities"])
  local no_images = reads ~= nil and #reads > 0
  for _, kind in ipairs(reads or {}) do
    if kind == "image" then no_images = false end
  end
  return { tokens = most, price_step = step, no_images = no_images }
end

--- Returns tool-capable models fetched via `get`, or nil if none are found.
function OpenRouter.models(get: function(path: string): string?): {string}?
  local decoded, _ = Json.decode_object(get("/models?supported_parameters=tools&sort=most-popular") or "")
  local out: mut {string} = {}
  for _, item in ipairs(Json.array_of(decoded and decoded["data"]) or {}) do
    local each = Json.object_of(item)
    local name = each and each["id"]
    -- Allow only safe model-name characters because names are printed to a terminal and used on the command line.
    if name is string and (name:match("^%w[%w%-._~]*/[%w%-._~]+$") or name:match("^%w[%w%-._~]*/[%w%-._~]+:free$")) ~= nil then
      out[#out + 1] = name
    end
  end
  return if #out > 0 then out else nil end
end

local ROOT <const> = "https://openrouter.ai/api/v1"
local NO_INPUT <const>: {string: Json.Value} = {}

--- Returns the API root URL from OPENROUTER_BASE_URL via `env`, or the default.
function OpenRouter.base_url(env: function(string): string?): string
  return Auth.root(env, "OPENROUTER_BASE_URL", ROOT)
end

--- Returns a request signer using the key from `env`, or nil and a failure if no key is set.
function OpenRouter.sign(env: function(string): string?): (Auth.Sign) | (nil, Failure)
  return Auth.keyed(env, "OPENROUTER_API_KEY", "cosmic.agent.openrouter")
end

--- Returns message `content` as an array of blocks, wrapping a string in a text block.
local function blocks_of(content?: Json.Value): {Json.Value}
  if content is string then return { { type = "text", text = content } } end
  return Json.array_of(content) or {}
end

--- Returns the text of a tool result, either a string or the joined text of its blocks.
local function result_text(content?: Json.Value): string
  if content is string then return content end
  local parts: mut {string} = {}
  for _, item in ipairs(blocks_of(content)) do
    local block = Json.object_of(item)
    local text = block and block["text"]
    if text is string then parts[#parts + 1] = text end
  end
  return table.concat(parts, "\n")
end

--- Returns the URL for an image block's `source`: a data URL for base64 data, the given URL, or nil otherwise.
local function image_url(source?: Json.Value): string?
  local given = Json.object_of(source)
  local kind, media, data = given and given["type"], given and given["media_type"], given and given["data"]
  if kind == "base64" and media is string and data is string then
    return "data:" .. media .. ";base64," .. data
  end
  local url = given and given["url"]
  if kind == "url" and url is string then return url end
  return nil
end

--- Converts an image or audio block to a chat message part. Returns nil if `block` is neither or cannot be sent.
local function media_part(block: {string: Json.Value}): Json.Value?
  if block["type"] == "image" then
    local url = image_url(block["source"])
    if url ~= nil then return { type = "image_url", image_url = { url = url } } end
  elseif block["type"] == "input_audio" then
    local heard = Json.object_of(block["input_audio"])
    local data, format = heard and heard["data"], heard and heard["format"]
    if data is string and format is string then
      return { type = "input_audio", input_audio = { data = data, format = format } }
    end
  end
  return nil
end

--- Returns the image and audio blocks in a tool result as chat message parts.
local function result_media(content?: Json.Value): {Json.Value}
  local parts: mut {Json.Value} = {}
  for _, item in ipairs(Json.array_of(content) or {}) do
    local block = Json.object_of(item)
    local part = if block ~= nil then media_part(block) else nil end
    if part ~= nil then parts[#parts + 1] = part end
  end
  return parts
end

--- Converts the conversation in `input` to chat messages.
local function chat_messages(input: Provider.Input): {Json.Value}
  local out: mut {Json.Value} = {}
  if input.system ~= "" or input.where ~= "" then
    if input.model:sub(1, 10) == "anthropic/" or input.model:sub(1, 14) == "google/gemini-" then
      -- Anthropic and Google Gemini models respect cache markers through OpenRouter.
      local blocks: mut {Json.Value} = {}
      if input.system ~= "" then
        blocks[#blocks + 1] = { type = "text", text = input.system, cache_control = { type = "ephemeral" } }
      end
      if input.where ~= "" then blocks[#blocks + 1] = { type = "text", text = input.where } end
      out[#out + 1] = { role = "system", content = Json.array(blocks) }
    else
      local both = if input.system ~= "" and input.where ~= "" then input.system .. "\n\n" .. input.where
        else input.system .. input.where end
      out[#out + 1] = { role = "system", content = both }
    end
  end
  for _, item in ipairs(input.messages) do
    local message = Json.object_of(item)
    local role = message and message["role"]
    if message ~= nil and role == "user" then
      local words: mut {string} = {}
      local extras: mut {Json.Value} = {}
      for _, b in ipairs(blocks_of(message["content"])) do
        local block = Json.object_of(b)
        local kind = block and block["type"]
        if block ~= nil and (kind == "image" or kind == "input_audio") then
          local part = media_part(block)
          if part ~= nil then extras[#extras + 1] = part end
        elseif block ~= nil and kind == "tool_result" then
          local text = result_text(block["content"])
          if block["is_error"] == true then text = "Error: " .. text end
          local used = block["tool_use_id"]
          local call = if used is string then used else "" end
          -- Tool messages hold only text. Media from tool results go in a user message after the tool results,
          -- labeled with each call ID.
          local media = result_media(block["content"])
          if #media > 0 then
            text = text .. (if text ~= "" then "\n" else "" end) .. "[Its images and sounds are in the user message " ..
              "after the tool results.]"
            extras[#extras + 1] = { type = "text", text = "From the result of tool call " .. call .. ":" }
            for _, part in ipairs(media) do
              extras[#extras + 1] = part
            end
          end
          out[#out + 1] = { role = "tool", tool_call_id = call, content = text }
        elseif block ~= nil and kind == "text" then
          local said = block["text"]
          if said is string then words[#words + 1] = said end
        end
      end
      if #extras > 0 then
        -- Place text before media parts in a user message that contains images or audio.
        local parts: mut {Json.Value} = {}
        if #words > 0 then
          parts[#parts + 1] = { type = "text", text = table.concat(words, "\n") }
        end
        for _, extra in ipairs(extras) do
          parts[#parts + 1] = extra
        end
        out[#out + 1] = { role = "user", content = Json.array(parts) }
      elseif #words > 0 then
        out[#out + 1] = { role = "user", content = table.concat(words, "\n") }
      end
    elseif message ~= nil and role == "assistant" then
      local words: mut {string} = {}
      local calls: mut {Json.Value} = {}
      for _, b in ipairs(blocks_of(message["content"])) do
        local block = Json.object_of(b)
        local kind = block and block["type"]
        if block ~= nil and kind == "text" then
          local said = block["text"]
          if said is string then words[#words + 1] = said end
        elseif block ~= nil and kind == "compaction" then
          local summed = block["content"]
          if summed is string then
            out[#out + 1] = { role = "user", content = Compaction.SUMMED_UP .. summed }
          end
        elseif block ~= nil and kind == "tool_use" then
          local given = block["input"]
          local args, _ = Json.encode(if given == nil then NO_INPUT else given end)
          local used, name = block["id"], block["name"]
          calls[#calls + 1] = { id = if used is string then used else "" end, type = "function",
            ["function"] = { name = if name is string then name else "" end, arguments = args or "{}" } }
        end
        -- Thinking blocks are specific to the Messages API and are omitted.
      end
      if #words > 0 or #calls > 0 then
        local said: Json.Value = if #words > 0 then table.concat(words, "\n") else Json.null end
        local sent: mut {string: Json.Value} = { role = "assistant", content = said }
        if #calls > 0 then sent["tool_calls"] = Json.array(calls) end
        -- Send reasoning details back as received so reasoning models keep their thinking across tool turns. Only
        -- send them to the model that produced them, because other models reject foreign signatures.
        local thought = message["reasoning_details"]
        -- Skip `reasoning_details` from [`cosmic.agent.openai`], which reference blocks in a format this API does not
        -- accept.
        local first = Json.object_of((Json.array_of(thought) or {})[1])
        if thought ~= nil and message["reasoning_model"] == input.model and not (first ~= nil and
            (first["block"] ~= nil or first["type"] == "reasoning")) then
          sent["reasoning_details"] = thought
        end
        out[#out + 1] = sent
      end
    end
  end
  return out
end

--- Converts `tools` to chat completions function definitions.
local function functions(tools: Json.Value): {Json.Value}
  local out: mut {Json.Value} = {}
  local items, _ = Json.to_array(tools)
  for _, item in ipairs(items or {}) do
    local tool, _ = Json.to_object(item)
    if tool ~= nil then
      local name, about, schema = tool["name"], tool["description"], tool["input_schema"]
      out[#out + 1] = { type = "function", ["function"] = { name = if name is string then name else "" end,
        description = if about is string then about else "" end,
        parameters = if schema == nil then NO_INPUT else schema end } }
    end
  end
  return out
end

--- Returns `messages` with a cache marker on the last part of the last non-empty non-assistant message. The marker
--- goes on the part, not at the top of the request, because Amazon Bedrock (which OpenRouter may route to) ignores
--- top-level markers.
local function marked(messages: {Json.Value}): {Json.Value}
  local at = 0
  for i, m in ipairs(messages) do
    local message = Json.object_of(m)
    if message ~= nil and (message["role"] == "user" or message["role"] == "tool") and message["content"] ~= "" then
      at = i
    end
  end
  local out: mut {Json.Value} = {}
  for i, m in ipairs(messages) do
    local message = Json.object_of(m)
    if i ~= at or message == nil then
      out[#out + 1] = m
    else
      local given = blocks_of(message["content"])
      local parts: mut {Json.Value} = {}
      for n, block in ipairs(given) do
        local part: mut {string: Json.Value} = {}
        for k, v in pairs(Json.object_of(block) or NO_INPUT) do
          part[k] = v
        end
        if n == #given then part["cache_control"] = { type = "ephemeral" } end
        parts[#parts + 1] = part
      end
      local copy: mut {string: Json.Value} = {}
      for k, v in pairs(message) do
        copy[k] = v
      end
      copy["content"] = Json.array(parts)
      out[#out + 1] = copy
    end
  end
  return out
end

--- Returns whether `model` is an Anthropic model that keeps earlier thinking across user turns: Opus 4.5+ and other
--- models 4.6+ (platform.claude.com, prompt-caching). Older models drop it and invalidate the cache from that point
--- on.
local function keeps_thinking(model: string): boolean
  local family, version = model:match("^anthropic/claude%-(%a+)%-(%d+%.?%d*)")
  return (tonumber(version or "") or 0) >= (if family == "opus" then 4.5 else 4.6 end)
end

--- Returns the request body for `input`. If `ask` is given, appends it as a user message after the conversation.
local function body_of(input: Provider.Input, ask?: string): {string: Json.Value}
  local messages = chat_messages(input)
  -- Anthropic models cache up to a marker, so marking the end lets the next request read the conversation from the
  -- cache. Summary requests also read the cache on models that keep earlier thinking.
  local reads = ask == nil or keeps_thinking(input.model)
  if reads and input.model:sub(1, 10) == "anthropic/" then messages = marked(messages) end
  -- Anthropic models cache per effort level, so a summary that reads the cache uses the conversation's effort. Other
  -- summaries use low effort to leave most tokens for the summary text.
  local effort = if ask ~= nil and not reads then "low"
    elseif input.effort == "xhigh" or input.effort == "max" then "high"
    else input.effort end
  if ask ~= nil then
    -- Append `ask` after the cache marker so the marker stays at the same position as the previous request and the
    -- conversation reads from the cache.
    local with: mut {Json.Value} = {}
    for _, m in ipairs(messages) do
      with[#with + 1] = m
    end
    with[#with + 1] = { role = "user", content = ask }
    messages = with
  end
  local out: mut {string: Json.Value} = {
    model = input.model,
    messages = Json.array(messages),
    max_tokens = input.max_tokens,
    stream = input.stream,
    -- A model with no reasoning ignores it.
    reasoning = { effort = effort },
    -- The cost of each request is in its usage.
    usage = { include = true },
  }
  if input.stream then out["stream_options"] = { include_usage = true } end
  -- The same key for each request of a conversation keeps it on the server that holds its cache.
  local session = input.session
  if session ~= nil then out["session_id"] = session end
  local fns = functions(input.tools)
  if #fns > 0 then out["tools"] = Json.array(fns) end
  -- Measured with Haiku 5.5 on 2026-12-24: Anthropic, Bedrock, and Azure still read the conversation from the cache;
  -- Vertex did not.
  if #fns > 0 and ask ~= nil then out["tool_choice"] = "none" end
  return out
end

local function body(input: Provider.Input): {string: Json.Value}
  return body_of(input)
end

--- Returns the request body to summarize `input`: the conversation followed by the summary prompt, with tools
--- declared (since the conversation contains calls to them) but disabled.
local function summary(input: Provider.Input): {string: Json.Value}
  return body_of(input, Compaction.ASK)
end

--- A tool call as it streams in.
local record Call
  mut id: string
  mut name: string
  args: mut {string}
end

--- Chat completions stop reasons mapped to Messages API stop reasons.
local STOPS <const>: {string: string} = { stop = "end_turn", tool_calls = "tool_use", length = "max_tokens",
  content_filter = "refusal", function_call = "tool_use" }

local function message(read: Stream.Read, delta?: function(piece: Stream.Piece)): ({string: Json.Value}) | (nil, Failure)
  local id, model: string?, string? = nil, nil
  local words: mut {string} = {}
  local calls: mut {integer: Call} = {}
  local order: mut {integer} = {}
  local finish: string? = nil
  -- The provider's native stop reason.
  local native: string? = nil
  local usage: mut {string: Json.Value} = {}
  -- Streamed reasoning pieces by index, and the order their indices arrived.
  local reasoning: mut {integer: mut {string: Json.Value}} = {}
  local reasoning_order: mut {integer} = {}

  --- Returns the block index for the tool call at `at` (text is block 0).
  local function block_of(at: integer): integer
    for i, k in ipairs(order) do
      if k == at then return i end
    end
    return 0
  end

  local done, why = Stream.events(read, function(chunk: {string: Json.Value}): (boolean) | (nil, Failure)
    if chunk["error"] ~= nil then
      return nil, Failure.new("the stream failed: " .. Stream.said(chunk["error"]))
    end
    local got_id, got_model = chunk["id"], chunk["model"]
    if got_id is string then id = got_id end
    if got_model is string then model = got_model end
    local choices, _ = Json.to_array(chunk["choices"])
    local choice, _ = Json.to_object(choices and choices[1])
    if choice ~= nil then
      local piece, _ = Json.to_object(choice["delta"])
      local text = piece and piece["content"]
      if text is string and text ~= "" then
        words[#words + 1] = text
        if delta ~= nil then delta({ index = 0, kind = "text_delta", text = text }) end
      end
      for n, item in ipairs(Json.array_of(piece and piece["reasoning_details"]) or {}) do
        local detail = Json.object_of(item)
        if detail ~= nil then
          -- Give a piece its own entry if it has no index or its type differs from the existing entry at that index.
          local at = Json.integer_of(detail["index"]) or (-1000000 - n - #reasoning_order)
          local had_kept = reasoning[at]
          if had_kept ~= nil and detail["type"] ~= nil and had_kept["type"] ~= detail["type"] then
            at = -2000000 - #reasoning_order
          end
          local kept: mut {string: Json.Value} = reasoning[at] or {}
          if reasoning[at] == nil then
            reasoning[at] = kept
            reasoning_order[#reasoning_order + 1] = at
          end
          -- Text and summary fields append to earlier chunks at the same index. Any other field (such as encrypted
          -- `data`, which arrives whole) takes the last value given.
          for k, v in pairs(detail) do
            local had = kept[k]
            if (k == "text" or k == "summary") and v is string and had is string then
              kept[k] = had .. v
            elseif v ~= Json.null then
              kept[k] = v
            end
          end
        end
      end
      local list, _ = Json.to_array(piece and piece["tool_calls"])
      for n, item in ipairs(list or {}) do
        local tc, _ = Json.to_object(item)
        if tc ~= nil then
          local given = tc["index"]
          local at = Json.integer_of(given) or (n - 1)
          local call = calls[at]
          local c_id = tc["id"]
          -- Some providers send each parallel call whole, all at one index: a new id is a new call.
          if call ~= nil and c_id is string and c_id ~= "" and call.id ~= "" and c_id ~= call.id then
            call = nil
            for k, other in pairs(calls) do
              if other.id == c_id then at, call = k, other end
            end
            if call == nil then at = 1000000 + #order end
          end
          if call == nil then
            call = { id = "", name = "", args = {} }
            calls[at] = call
            order[#order + 1] = at
          end
          if c_id is string and c_id ~= "" and call.id == "" then call.id = c_id end
          local fn, _ = Json.to_object(tc["function"])
          local name, args = fn and fn["name"], fn and fn["arguments"]
          -- Some providers repeat the name in each chunk: the first is the name.
          if name is string and call.name == "" then call.name = name end
          if args is string then call.args[#call.args + 1] = args end
          if delta ~= nil then delta({ index = block_of(at), kind = "input_json_delta" }) end
        end
      end
      local why = choice["finish_reason"]
      if why is string then finish = why end
      local own = choice["native_finish_reason"]
      if own is string and own ~= "" then native = own end
    end
    local u, _ = Json.to_object(chunk["usage"])
    if u ~= nil then
      local details, _ = Json.to_object(u["prompt_tokens_details"])
      local cached = Stream.count(details and details["cached_tokens"])
      local written = Stream.count(details and details["cache_write_tokens"])
      local asked = Stream.count(u["prompt_tokens"])
      -- Google's Gemini models report a prefix that is cached and read in one request as both. Count it once, as
      -- read.
      local googles = (model or ""):sub(1, 7) == "google/"
      if (googles and written == cached) or cached + written > asked then written = 0 end
      usage["input_tokens"] = math.max(asked - cached - written, 0)
      usage["output_tokens"] = Stream.count(u["completion_tokens"])
      usage["cache_read_input_tokens"] = cached
      usage["cache_creation_input_tokens"] = written
      local cost = u["cost"]
      if cost is number then usage["cost"] = cost end
    end
    return false
  end)
  if done == nil then return nil, why end
  if not done and finish == nil then
    return nil, Failure.new("the stream ended before its message did")
  end
  local content: mut {Json.Value} = {}
  -- Calls whose arguments are malformed, keyed by id with the reason. Each goes to the model as not run, so the model
  -- can send it again.
  local bad: mut {string: Json.Value} = {}
  if finish == "error" then
    local reason = native
    local why_failed = "the stream failed: the model stopped with an error" ..
      (if reason ~= nil and reason ~= "error" then " (" .. reason .. ")" else "" end)
    -- Without usage data, return a plain failure. An empty usage table would be recorded as 0.
    if next(usage) == nil then return nil, Failure.new(why_failed) end
    return { failed = why_failed, usage = usage }
  end
  local text = table.concat(words)
  if text ~= "" then content[#content + 1] = { type = "text", text = text } end
  for _, at in ipairs(order) do
    local call = assert(calls[at])
    local input, wrong = Stream.input(table.concat(call.args))
    local call_id = if call.id ~= "" then call.id else "call_" .. tostring(at) end
    if call.name == "" then return nil, Failure.new("a tool call came with no name") end
    if input == nil then bad[call_id] = tostring(wrong) end
    content[#content + 1] = { type = "tool_use", id = call_id, name = call.name, input = input or NO_INPUT }
  end
  local reason: string? = nil
  local ended = finish
  if ended is string then reason = STOPS[ended] end
  local stop = if #order > 0 and (reason == nil or reason == "end_turn") then "tool_use" else (reason or "end_turn") end
  local out: mut {string: Json.Value} = { type = "message", role = "assistant", content = Json.array(content),
    stop_reason = stop, usage = usage }
  if next(bad) ~= nil then out["bad_calls"] = bad end
  if #reasoning_order > 0 then
    local details: mut {Json.Value} = {}
    for _, at in ipairs(reasoning_order) do
      details[#details + 1] = reasoning[at]!
    end
    out["reasoning_details"] = Json.array(details)
  end
  local made, used = id, model
  if made is string then out["id"] = made end
  if used is string then out["model"] = used end
  return out
end

local function explain(status: integer, text: string): string
  local decoded, _ = Json.decode_object(text)
  local told = Stream.said(decoded and decoded["error"])
  if decoded == nil or decoded["error"] == nil then told = text end
  local at = "HTTP " .. tostring(status)
  if status == 401 or status == 403 then
    return "OpenRouter refused the credential (" .. at .. "): check OPENROUTER_API_KEY. " .. told
  elseif status == 402 then
    return "OpenRouter has too little credit for this request (" .. at .. "), which it counts at the price of the longest " ..
      "reply asked for: add credit at https://openrouter.ai/credits or choose a cheaper model. " .. told
  elseif (status == 404 or status == 400) and (told:lower():find("support image", 1, true) ~= nil or told:lower():find("image input", 1, true) ~= nil) then
    return "OpenRouter has no endpoint that takes images for this model (" .. at .. "): pick a model that does " ..
      "(https://openrouter.ai/models?input_modalities=image), or send the prompt without --image, in a new session if this one holds images. " .. told
  elseif (status == 404 or status == 400) and told:lower():find("no endpoints found", 1, true) ~= nil and told:lower():find("audio", 1, true) ~= nil then
    return "OpenRouter has no endpoint that takes audio for this model (" .. at .. "): pick a model that does " ..
      "(https://openrouter.ai/models?input_modalities=audio), or send the prompt without --audio. " .. told
  elseif status == 404 then
    return "OpenRouter has no such model, or none that takes tools (" .. at .. "): check its name, as maker/model, " ..
      "against https://openrouter.ai/models. " .. told
  end
  return at .. ": " .. told
end

OpenRouter.provider = {
  name = "openrouter",
  base_url = ROOT,
  path = function(_: string): string return "/chat/completions" end,
  betas = "",
  warms = false,
  diagnoses = false,
  reports_cost = true,
  takes_audio = true,
  context = OpenRouter.context,
  compact_at = OpenRouter.COMPACT_AT,
  summary = summary,
  headers = function(signed: {string: string}): {string: string} return Auth.headers(signed) end,
  body = body,
  message = message,
  explain = explain,
}

return OpenRouter
