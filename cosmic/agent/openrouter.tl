--- @public
--- OpenRouter as a [`cosmic.agent.provider`]: many vendors' models behind
--- one key, through OpenAI's chat completions API with tool calls. Use
--- it with `cosmic agent --provider openrouter --model anthropic/claude-haiku-4.5`, or
--- another model of the form `maker/model` (the models are listed at
--- https://openrouter.ai/models; a model must support tools).
---
--- It signs with OPENROUTER_API_KEY, sent as a bearer token and never
--- kept or shown. OPENROUTER_BASE_URL, where set, replaces
--- https://openrouter.ai/api/v1.
---
--- The conversation stays in the Messages API's form. A request shows
--- it as chat messages: the system prompt first, a tool's result as a
--- message of role tool, a thinking block left out. A reply's chunks are
--- put back together as one message: its text, then each tool call with
--- its input decoded (a call whose arguments are not JSON, cut off by
--- max_tokens say, is named in the message's `bad_calls`, so the model
--- is told and sends it again), and its `reasoning_details`, which the
--- conversation keeps on the message and sends back, so a reasoning
--- model keeps its thinking across tool turns. The usage is OpenRouter's own: its `cost` (USD) is
--- the request's cost, so any model has one. --effort goes as the
--- request's reasoning effort (xhigh and max as high). An image or a
--- sound in a tool's result goes in a user message after the results,
--- since a message of role tool holds words.
---
--- There is no server-side compaction. Before a request that would
--- read more than three fifths of the model's context, at most 150k
--- tokens, or come near a size from which each token costs more
--- ([`OpenRouter.compact_at`]), the model sums up the
--- conversation by a request of its own (no tool called). The summary
--- is kept as a message of its own, a compaction block, as the
--- Messages API's server makes them, and each request after it sends
--- it, as a user message, in place of all but the newest step (the
--- last prompt, or the last calls and their results) and what came
--- since. Where the conversation leaves no room in the context for a
--- summary of 16000 tokens (8000 of a small one), or a summary was refused or cut off, it
--- covers fewer of the oldest steps, and the next request sends the
--- rest whole. Where that does not fit either, by the count here or
--- as the provider says, further summaries each cover the one before
--- and the steps after it. The context is read once a run from
--- OpenRouter's list of the model's endpoints; where it cannot be (a
--- router such as openrouter/auto has no one context), the limit is
--- 100k tokens. A refusal as too long that names a smaller context is
--- taken at its word while the session keeps its model, and one that
--- names none lowers what is taken for the context for that turn, so
--- the next request asks for a shorter reply. A step that leaves no
--- room for a summary of it in the context still fails, with the
--- provider's own words.
---
--- There is no cache warming. The cache is the provider's: OpenAI's,
--- DeepSeek's and the like cache on their own. Anthropic's models cache
--- what is marked: the system prompt is, and so is the end of the
--- conversation in each request, so the next one, and (from Claude
--- 4.6 on) a request for a summary, read it from the cache. Google's Gemini models have the
--- system prompt marked, and cache the rest on their own. Each request
--- names its session (`session_id`), so OpenRouter sends a conversation
--- to the server that holds its cache.

local Auth = require("cosmic.agent.auth")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Provider = require("cosmic.agent.provider")
local Stream = require("cosmic.agent.stream")
local Sse = require("cosmic.http.sse")

local record OpenRouter
  --- OpenRouter's chat completions API.
  provider: Provider
  --- The API's root, from OPENROUTER_BASE_URL in the environment `env` reads, else the default.
  base_url: function(env: function(string): string?): string
  --- What signs requests, from the environment `env` reads: nil and why where it has no key.
  sign: function(env: function(string): string?): (Auth.Sign) | (nil, Failure)
  --- How many tokens a request may read before the model sums up the conversation, where the model's context is not
  --- known: under the 128k many models have.
  COMPACT_AT: integer
  --- How many tokens a request may read before the model sums up the conversation, where it takes `context` tokens:
  --- three fifths of them, which leaves room for a large tool result and the reply, and at most 150k, where the
  --- Messages API compacts too; [`OpenRouter.COMPACT_AT`] where `context` is nil. Fewer where a request of `step` tokens
  --- is one of higher prices: nine tenths of it.
  compact_at: function(context?: integer, step?: integer): integer
  --- What prompts `model` takes ([`Provider.context`]): as many tokens as the largest of its endpoints that `get` reads
  --- says, and the least prompt that one of them has higher prices for; nil where that cannot be told.
  context: function(model: string, get: function(path: string): string?): Provider.Context?
  --- What a request for a summary asks the model, after the conversation.
  SUMMARY_ASK: string
  --- What comes before a summary, where a request sends it in place of what came before.
  SUMMED_UP: string
end

OpenRouter.COMPACT_AT = 100000
OpenRouter.SUMMARY_ASK = "The conversation so far is about to be replaced by your summary of it, so that it can go " ..
  "on past the model's context. Write that summary now, for yourself, with no tool calls: the task and what the " ..
  "user asked for, in their words where they matter; what is done and how; the files, names, commands and " ..
  "results that the rest of the work needs; what failed and why; and what is left to do next. What comes after this " ..
  "point is kept whole beside your summary. Leave out what no longer matters."
OpenRouter.SUMMED_UP = "The conversation before this point was replaced by this summary of it:\n\n"

--- The most tokens a request reads before the conversation is summed up, however many the model takes.
local COMPACT_MOST <const> = 150000

--- How many tokens a request may read before the model sums up the conversation, where it takes `context` tokens and a
--- prompt of `step` has higher prices.
function OpenRouter.compact_at(context?: integer, step?: integer): integer
  local most = if context ~= nil then math.min((context * 3) // 5, COMPACT_MOST) else OpenRouter.COMPACT_AT end
  -- Nine tenths: what the next request reads is known only about.
  return if step ~= nil then math.min(most, (step * 9) // 10) else most end
end

--- The least step in prices worth a summary: before a lower one (Qwen has some at 32000), what the system prompt, the
--- tools and the newest step read leaves little to sum up, and a summary would be asked for over and over.
local LEAST_STEP <const> = 64000

--- What follows a model's name to say how it is routed, and names no model of its own.
local ROUTED <const>: {string: boolean} = { nitro = true, floor = true, online = true, exacto = true }

--- What prompts `model` takes; nil where that cannot be told.
function OpenRouter.context(model: string, get: function(path: string): string?): Provider.Context?
  local name = model
  local plain, variant = model:match("^(.*):([%w%-]+)$")
  if plain ~= nil and variant ~= nil and ROUTED[variant] == true then name = plain end
  -- A router's own context is not that of the model it picks.
  if name:sub(1, 11) == "openrouter/" then return nil end
  -- It goes in a path: only what a model's name is made of.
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
    -- The least of any endpoint: which one serves a request is not known before it.
    -- `"pricing":{"prompt":"0.0000001","overrides":[{"min_prompt_tokens":100000,"prompt":"0.0000005"}]}`
    local pricing = Json.object_of(endpoint and endpoint["pricing"])
    for _, each in ipairs(Json.array_of(pricing and pricing["overrides"]) or {}) do
      local override = Json.object_of(each)
      local from = Json.integer_of(override and override["min_prompt_tokens"])
      if from ~= nil and from >= LEAST_STEP and (step == nil or from < step) then step = from end
    end
  end
  if most == nil then return nil end
  return { tokens = most, price_step = step }
end

local ROOT <const> = "https://openrouter.ai/api/v1"
local NO_INPUT <const>: {string: Json.Value} = {}

--- The API's root, from OPENROUTER_BASE_URL in the environment `env` reads, else the default.
function OpenRouter.base_url(env: function(string): string?): string
  local set = env("OPENROUTER_BASE_URL")
  if set ~= nil and set ~= "" then return (set:gsub("/+$", "")) end
  return ROOT
end

--- What signs every request with `headers`.
local function fixed(headers: {string: string}): Auth.Sign
  return function(): ({string: string}) | (nil, Failure)
    return headers
  end
end

--- What signs requests, from the environment `env` reads: nil and why where it has no key.
function OpenRouter.sign(env: function(string): string?): (Auth.Sign) | (nil, Failure)
  local key = env("OPENROUTER_API_KEY")
  if key == nil or key == "" then
    return nil, Failure.new("no credential: set OPENROUTER_API_KEY (cosmic docs cosmic.agent.openrouter)")
  end
  return fixed({ authorization = "Bearer " .. key })
end

--- The text of a message's content, which is a string or blocks.
local function blocks_of(content?: Json.Value): {Json.Value}
  if content is string then return { { type = "text", text = content } } end
  return Json.array_of(content) or {}
end

--- The text a tool result holds: a string, or the text of its blocks.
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

--- The URL of an image block's `source`: a data URL of its base64 bytes, or the URL it names; nil for any other.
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

--- An image or a sound as a part of a chat message; nil for a block that is neither, or that cannot be sent.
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

--- The images and sounds a tool result holds, as parts of a chat message.
local function result_media(content?: Json.Value): {Json.Value}
  local parts: mut {Json.Value} = {}
  for _, item in ipairs(Json.array_of(content) or {}) do
    local block = Json.object_of(item)
    local part = if block ~= nil then media_part(block) else nil end
    if part ~= nil then parts[#parts + 1] = part end
  end
  return parts
end

--- The conversation as chat messages.
local function chat_messages(input: Provider.Input): {Json.Value}
  local out: mut {Json.Value} = {}
  if input.system ~= "" or input.where ~= "" then
    if input.model:sub(1, 10) == "anthropic/" or input.model:sub(1, 14) == "google/gemini-" then
      -- Anthropic's and Google's Gemini models cache what is marked, through OpenRouter too.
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
  -- A conversation summed up (by a compaction block) is sent from there on: the summary, then what came since.
  local from = 1
  for i, item in ipairs(input.messages) do
    local message = Json.object_of(item)
    if message ~= nil and message["role"] == "assistant" then
      for _, b in ipairs(blocks_of(message["content"])) do
        local block = Json.object_of(b)
        if block ~= nil and block["type"] == "compaction" and block["content"] is string then
          from = i
        end
      end
    end
  end
  for i = from, #input.messages do
    local message = Json.object_of(input.messages[i])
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
          -- A message of role tool holds words: what else the result holds goes in the user message after the
          -- results, each result's under the id of its call.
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
        -- Parts, the words first: the text of a message that holds images or audio.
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
        elseif block ~= nil and kind == "compaction" and i == from then
          local summed = block["content"]
          if summed is string then
            out[#out + 1] = { role = "user", content = OpenRouter.SUMMED_UP .. summed }
          end
        elseif block ~= nil and kind == "tool_use" then
          local given = block["input"]
          local args, _ = Json.encode(if given == nil then NO_INPUT else given end)
          local used, name = block["id"], block["name"]
          calls[#calls + 1] = { id = if used is string then used else "" end, type = "function",
            ["function"] = { name = if name is string then name else "" end, arguments = args or "{}" } }
        end
        -- Thinking blocks are the Messages API's own: left out.
      end
      if #words > 0 or #calls > 0 then
        local said: Json.Value = if #words > 0 then table.concat(words, "\n") else Json.null end
        local sent: mut {string: Json.Value} = { role = "assistant", content = said }
        if #calls > 0 then sent["tool_calls"] = Json.array(calls) end
        -- The model's reasoning goes back as it came, so a reasoning model keeps its thinking across tool turns.
        -- Only to the model that wrote it: another reads its signatures as none of its own.
        local thought = message["reasoning_details"]
        if thought ~= nil and message["reasoning_model"] == input.model then
          sent["reasoning_details"] = thought
        end
        out[#out + 1] = sent
      end
    end
  end
  return out
end

--- The tools as chat completions' functions.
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

--- `messages` with a cache mark on the last part of the last of them that is not empty and that the model did not write.
--- The mark is on the part, not at the top of the request: Amazon Bedrock, which OpenRouter may send a conversation to,
--- passes over that one.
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

--- Whether `model` is one of Anthropic's that keeps its earlier thinking when the user speaks: Opus from 4.5 on, the rest
--- from 4.6 on (platform.claude.com, prompt-caching). An older one drops it, and with it the cache from there on.
local function keeps_thinking(model: string): boolean
  local family, version = model:match("^anthropic/claude%-(%a+)%-(%d+%.?%d*)")
  return (tonumber(version or "") or 0) >= (if family == "opus" then 4.5 else 4.6 end)
end

--- The body of a request for `input`, with `ask`, where one is given, as the user's words after the conversation.
local function body_of(input: Provider.Input, ask?: string): {string: Json.Value}
  local messages = chat_messages(input)
  -- Anthropic's models cache up to a mark: with one at the end, the next request reads the conversation so far from
  -- the cache.
  -- A request for a summary reads it too, of a model that keeps its earlier thinking.
  local reads = ask == nil or keeps_thinking(input.model)
  if reads and input.model:sub(1, 10) == "anthropic/" then messages = marked(messages) end
  -- Anthropic's models keep a cache for each effort, so a summary that reads it has the conversation's. The rest are
  -- written at a low one, which leaves the most of their tokens for the summary.
  local effort = if ask ~= nil and not reads then "low"
    elseif input.effort == "xhigh" or input.effort == "max" then "high"
    else input.effort end
  if ask ~= nil then
    -- After the mark, which is then where the last request's was: the conversation is read from the cache.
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
  -- Measured with Haiku 5.5, 2026-12-24: the conversation is read from the cache all the same, from Anthropic, Bedrock and
  -- Azure; from Vertex nothing was.
  if #fns > 0 and ask ~= nil then out["tool_choice"] = "none" end
  return out
end

local function body(input: Provider.Input): {string: Json.Value}
  return body_of(input)
end

--- The body of a request that asks the model to sum up the conversation of `input`: its messages, then the ask, with
--- the tools named (the conversation holds calls of them) but none to be called.
local function summary(input: Provider.Input): {string: Json.Value}
  return body_of(input, OpenRouter.SUMMARY_ASK)
end

local function headers(signed: {string: string}): {string: string}
  local h: mut {string: string} = { ["content-type"] = "application/json" }
  for k, v in pairs(signed) do
    h[k] = v
  end
  return h
end

--- A tool call as it streams in.
local record Call
  mut id: string
  mut name: string
  args: mut {string}
end

--- The stop reasons of chat completions, as the Messages API says them.
local STOPS <const>: {string: string} = { stop = "end_turn", tool_calls = "tool_use", length = "max_tokens",
  content_filter = "refusal", function_call = "tool_use" }

--- A count of tokens a reply gives, held to 0 to 2^53, so that counts add up to an integer.
local function count(v?: Json.Value): integer
  return math.max(0, math.min(Json.integer_of(v) or 0, 1 << 53))
end

--- What an error object says, as the provider wrote it.
local function said(e?: Json.Value): string
  local err, _ = Json.to_object(e)
  if err == nil then return "an error" end
  local message, code = err["message"], err["code"]
  local text = if message is string then message else "an error" end
  if code is string or code is number then text = tostring(code) .. ": " .. text end
  return text
end

local function message(read: Stream.Read, delta?: function(piece: Stream.Piece)): ({string: Json.Value}) | (nil, Failure)
  local id, model: string?, string? = nil, nil
  local words: mut {string} = {}
  local calls: mut {integer: Call} = {}
  local order: mut {integer} = {}
  local finish: string? = nil
  -- Why it ended, in the provider's own word.
  local native: string? = nil
  local usage: mut {string: Json.Value} = {}
  -- The reasoning's pieces as they stream in, by their index, and the order of those.
  local reasoning: mut {integer: mut {string: Json.Value}} = {}
  local reasoning_order: mut {integer} = {}
  local started, done = false, false

  --- The block index of the call at `at`: the text is block 0.
  local function block_of(at: integer): integer
    for i, k in ipairs(order) do
      if k == at then return i end
    end
    return 0
  end

  local function act(data: string): (true) | (nil, Failure)
    if data:match("^%s*%[DONE%]%s*$") then
      done = true
      return true
    end
    local chunk, bad = Json.decode_object(data, { null_value = Json.null })
    if chunk == nil then return nil, Failure.within(bad, "a streamed chunk is not JSON") end
    started = true
    if chunk["error"] ~= nil then
      return nil, Failure.new("the stream failed: " .. said(chunk["error"]))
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
          -- A piece with no index, or of another type than the one before at its index, is one of its own.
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
          -- The words of a piece follow those before at its index; any other field (the encrypted `data`, whole) is
          -- the last one given.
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
      local cached = count(details and details["cached_tokens"])
      local written = count(details and details["cache_write_tokens"])
      local asked = count(u["prompt_tokens"])
      -- Google's Gemini models tell a prefix they cache and read in one request as both: count it once, as read.
      local googles = (model or ""):sub(1, 7) == "google/"
      if (googles and written == cached) or cached + written > asked then written = 0 end
      usage["input_tokens"] = math.max(asked - cached - written, 0)
      usage["output_tokens"] = count(u["completion_tokens"])
      usage["cache_read_input_tokens"] = cached
      usage["cache_creation_input_tokens"] = written
      local cost = u["cost"]
      if cost is number then usage["cost"] = cost end
    end
    return true
  end

  local ok, why = Sse.read(read, function(event: Sse.Received): (boolean) | (nil, Failure)
    local fine, act_why = act(event.data)
    if not fine then return nil, act_why end
    return not done
  end, { partial = true, max_bytes = 64 * 1024 * 1024 })
  if ok == nil then return nil, why end
  if not started then return nil, Failure.new("the stream ended before its message began") end
  if not done and finish == nil then
    return nil, Failure.new("the stream ended before its message did")
  end
  local content: mut {Json.Value} = {}
  -- The calls whose arguments came broken, by id: why. Each goes to the model as one not run, so it can send it again.
  local bad: mut {string: Json.Value} = {}
  if finish == "error" then
    local reason = native
    local why_failed = "the stream failed: the model stopped with an error" ..
      (if reason ~= nil and reason ~= "error" then " (" .. reason .. ")" else "" end)
    -- With no word of what it used, it is a plain failure: a usage of nothing would be kept as a count of 0.
    if next(usage) == nil then return nil, Failure.new(why_failed) end
    return { failed = why_failed, usage = usage }
  end
  local text = table.concat(words)
  if text ~= "" then content[#content + 1] = { type = "text", text = text } end
  for _, at in ipairs(order) do
    local call = assert(calls[at])
    local raw = table.concat(call.args)
    local input: Json.Value = NO_INPUT
    local call_id = if call.id ~= "" then call.id else "call_" .. tostring(at) end
    if call.name == "" then return nil, Failure.new("a tool call came with no name") end
    if not raw:match("^%s*$") then
      local decoded, input_bad = Json.decode_object(raw, { null_value = Json.null })
      if decoded == nil then
        bad[call_id] = "its arguments are not a JSON object (" .. tostring(input_bad) .. "): " .. raw:sub(1, 200)
      else
        input = decoded
      end
    end
    content[#content + 1] = { type = "tool_use", id = call_id, name = call.name, input = input }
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
  local told = said(decoded and decoded["error"])
  if decoded == nil or decoded["error"] == nil then told = text end
  local at = "HTTP " .. tostring(status)
  if status == 401 or status == 403 then
    return "OpenRouter refused the credential (" .. at .. "): check OPENROUTER_API_KEY. " .. told
  elseif status == 402 then
    return "OpenRouter has too little credit for this request (" .. at .. "), which it counts at the price of the longest " ..
      "reply asked for: add credit at https://openrouter.ai/credits or pick a cheaper --model. " .. told
  elseif (status == 404 or status == 400) and (told:lower():find("support image", 1, true) ~= nil or told:lower():find("image input", 1, true) ~= nil) then
    return "OpenRouter has no endpoint that takes images for this model (" .. at .. "): pick a model that does " ..
      "(https://openrouter.ai/models?input_modalities=image), or send the prompt without --image. " .. told
  elseif (status == 404 or status == 400) and told:lower():find("no endpoints found", 1, true) ~= nil and told:lower():find("audio", 1, true) ~= nil then
    return "OpenRouter has no endpoint that takes audio for this model (" .. at .. "): pick a model that does " ..
      "(https://openrouter.ai/models?input_modalities=audio), or send the prompt without --audio. " .. told
  elseif status == 404 then
    return "OpenRouter has no such model, or none that takes tools (" .. at .. "): check --model, as maker/model, " ..
      "against https://openrouter.ai/models. " .. told
  end
  return at .. ": " .. told
end

OpenRouter.provider = {
  name = "openrouter",
  base_url = ROOT,
  path = "/chat/completions",
  betas = "",
  warms = false,
  diagnoses = false,
  reports_cost = true,
  takes_audio = true,
  context = OpenRouter.context,
  compact_at = OpenRouter.compact_at,
  summary = summary,
  headers = headers,
  body = body,
  message = message,
  explain = explain,
}

return OpenRouter
