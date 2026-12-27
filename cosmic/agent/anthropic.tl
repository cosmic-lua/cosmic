--- @public
--- The Messages API as a [`cosmic.agent.provider`]: the provider `cosmic
--- agent` uses unless `--provider` says another. A request asks the API
--- (beta headers) to fall back to another model where one refuses, to
--- say why the cache missed, and to take a summary of the conversation
--- ([`cosmic.agent.compaction`]) that the API itself wrote and signed, so
--- that the thinking in what comes after it still holds.

local Auth = require("cosmic.agent.auth")
local Compaction = require("cosmic.agent.compaction")
local Json = require("cosmic.json")
local Provider = require("cosmic.agent.provider")
local Stream = require("cosmic.agent.stream")
local Wasm = require("internal.cosmic.wasm")

local record Anthropic
  --- The Messages API.
  provider: Provider
  --- The most tokens a prompt may hold before a model's higher prices apply to all of it, by the model as the API names
  --- it; none where one price holds ([`cosmic.agent.Price`]).
  SHORT_PROMPT: {string: integer}
end

Anthropic.SHORT_PROMPT = { ["claude-haiku-5-5"] = 100000 }

local VERSION <const> = "2026-10-21"
local BETAS <const> = "server-side-fallback-2026-07-01,cache-diagnosis-2026-04-07,compact-2026-09-04"
--- What a request asks for besides, where the API is to drop thinking bound to other instructions, tools or messages than
--- it is sent with. Claude 5.6 refuses such a request otherwise (platform.claude.com, preserved-thinking/prefix-checks).
local BINDING <const> = "thinking-binding-controls-2026-08-01"

--- The conversation as the Messages API takes it: each message's role and content alone, so what another provider
--- keeps on a message (OpenRouter's `reasoning_details`) is left out. A summary that the API did not write on demand (its
--- block has no signature: another provider's model wrote it, or the server of an older cosmic) goes as the user's
--- words, and the block of one that failed is left out.
local function messages_of(messages: {Json.Value}): {Json.Value}
  local out: mut {Json.Value} = {}
  for _, item in ipairs(messages) do
    local message = Json.object_of(item) or {}
    local blocks = Json.array_of(message["content"])
    local left: mut {Json.Value} = {}
    for _, each in ipairs(blocks or {}) do
      local block = Json.object_of(each)
      if block == nil or block["type"] ~= "compaction" or block["signature"] is string then
        left[#left + 1] = each
      else
        local summed = block["content"]
        if summed is string then
          out[#out + 1] = { role = "user", content = Compaction.SUMMED_UP .. summed }
        end
      end
    end
    local whole = blocks == nil or #left == #blocks
    local said: mut {string: Json.Value} = {}
    local extra = false
    for k, v in pairs(message) do
      if k == "role" then
        said[k] = v
      elseif k == "content" then
        said[k] = if whole then v else Json.array(left) end
      else
        extra = true
      end
    end
    if whole or #left > 0 then out[#out + 1] = if whole and not extra then item else said end end
  end
  return out
end

local function body(input: Provider.Input): mut {string: Json.Value}
  local out: mut {string: Json.Value} = {
    model = input.model,
    max_tokens = input.max_tokens,
    tools = input.tools,
    messages = Json.array(messages_of(input.messages)),
    stream = input.stream,
    thinking = if input.drops_thinking == true
      then { type = "adaptive", block_binding = { prefix_mismatch_behavior = "drop_block" } }
      else { type = "adaptive" } end,
    output_config = { effort = input.effort },
    cache_control = { type = "ephemeral" },
    -- Each model falls back to another on the server where it refuses
    -- and the server has one for it.
    fallbacks = "default",
  }
  -- The system prompt has a cache mark of its own, as the tools have:
  -- both are read by each session whose project has the same
  -- instructions, whatever its directory and messages. The working
  -- directory comes after the mark. The API takes no empty block.
  local system: mut {Json.Value} = {}
  if input.system ~= "" then
    system[#system + 1] = { type = "text", text = input.system, cache_control = { type = "ephemeral" } }
  end
  if input.where ~= "" then system[#system + 1] = { type = "text", text = input.where } end
  if #system > 0 then out["system"] = Json.array(system) end
  -- The reply says why the cache missed, against the last reply; naming
  -- none still asks, so that the API keeps this one to name next.
  local last = input.last_reply
  out["diagnostics"] = { previous_message_id = if last ~= nil and last ~= "" then last else Json.null end }
  return out
end

--- The most tokens a summary is asked for at an effort of xhigh or max, its thinking included: the API asks for as many
--- at the least there (platform.claude.com, compaction-on-demand).
local LONG_SUMMARY <const> = 64000

--- The body of a request that asks the model to sum up the conversation of `input`: that of a reply, so that the
--- conversation is read from the cache, and what to sum up.
local function summary(input: Provider.Input): {string: Json.Value}
  local thinks_long = input.effort == "xhigh" or input.effort == "max"
  local out = body(if thinks_long then { ...input, max_tokens = LONG_SUMMARY } else input end)
  out["compaction"] = { type = "summarize", instructions = Compaction.ASK }
  return out
end

--- What prompts `model` takes: only from where they cost more is known here.
local function context(model: string): Provider.Context?
  return { price_step = Anthropic.SHORT_PROMPT[model] }
end

local function headers(signed: {string: string}, drops_thinking: boolean): {string: string}
  local h = Auth.headers(signed)
  h["anthropic-version"] = h["anthropic-version"] or VERSION
  local more = signed["anthropic-beta"]
  local betas = if drops_thinking then BETAS .. "," .. BINDING else BETAS end
  h["anthropic-beta"] = if more ~= nil then betas .. "," .. more else betas end
  -- Without it the API lets no web page read its answer.
  if Wasm.here then h["anthropic-dangerous-direct-browser-access"] = "true" end
  return h
end

Anthropic.provider = {
  name = "anthropic",
  base_url = "https://api.anthropic.com",
  path = function(_: string): string return "/v1/messages" end,
  betas = BETAS,
  warms = true,
  diagnoses = true,
  refuses_thinking = "bound to a different conversation",
  reports_cost = false,
  takes_audio = false,
  context = context,
  compact_at = 150000,
  summary = summary,
  headers = headers,
  body = body,
  message = Stream.message,
  explain = function(status: integer, said: string): string
    return "HTTP " .. tostring(status) .. ": " .. said
  end,
}

return Anthropic
