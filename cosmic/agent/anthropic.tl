--- @public
--- The Messages API as a [`cosmic.agent.provider`]. `cosmic agent` uses it unless `--provider` names another.
---
--- Each request sends beta headers asking the API to:
---
--- - fall back to another model when one refuses
--- - report why the cache missed
--- - accept a conversation summary ([`cosmic.agent.compaction`]) that the API wrote and signed, so thinking after the
---   summary still holds

local Auth = require("cosmic.agent.auth")
local Compaction = require("cosmic.agent.compaction")
local type Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Provider = require("cosmic.agent.provider")
local Stream = require("cosmic.agent.stream")
local Wasm = require("internal.cosmic.wasm")

local record Anthropic
  --- The Messages API.
  provider: Provider
  --- Maximum prompt tokens before higher pricing applies to the whole prompt, keyed by API model name. Models with a
  --- single price have no entry ([`cosmic.agent.Price`]).
  SHORT_PROMPT: {string: integer}
  --- Returns ANTHROPIC_BASE_URL, or https://api.anthropic.com if unset.
  base_url: function(env: function(string): string?): string
  --- Signs with the first credential that `env` has ([`Auth.from`]).
  sign: function(env: function(string): string?): (Auth.Sign) | (nil, Failure)
end

Anthropic.SHORT_PROMPT = { ["claude-haiku-5-5"] = 100000 }

local ROOT <const> = "https://api.anthropic.com"

--- Returns ANTHROPIC_BASE_URL, or https://api.anthropic.com if unset.
function Anthropic.base_url(env: function(string): string?): string
  return Auth.root(env, "ANTHROPIC_BASE_URL", ROOT)
end

--- Signs with the first credential that `env` has ([`Auth.from`]).
function Anthropic.sign(env: function(string): string?): (Auth.Sign) | (nil, Failure)
  return Auth.from(env, Anthropic.base_url(env))
end

local VERSION <const> = "2026-10-21"
local BETAS <const> = "server-side-fallback-2026-07-01,cache-diagnosis-2026-04-07,compact-2026-09-04"
--- Extra beta header that tells the API to drop thinking bound to different instructions, tools or messages. Without
--- it, Claude 5.6 refuses such a request (platform.claude.com, preserved-thinking/prefix-checks).
local BINDING <const> = "thinking-binding-controls-2026-08-01"

--- Returns `messages` in Messages API form, keeping only role and content on each message so extra provider fields
--- (such as OpenRouter's `reasoning_details`) are dropped. An unsigned summary block (written by another provider or
--- an older cosmic) goes as user text. A failed summary block is omitted.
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
    -- The server falls back to another model when a model refuses and a fallback exists.
    fallbacks = "default",
  }
  -- The system prompt has its own cache mark, like the tools. Sessions with the same project instructions share both
  -- cache entries regardless of working directory or messages. The working directory comes after the mark. The API
  -- rejects empty blocks.
  local system: mut {Json.Value} = {}
  if input.system ~= "" then
    system[#system + 1] = { type = "text", text = input.system, cache_control = { type = "ephemeral" } }
  end
  if input.where ~= "" then system[#system + 1] = { type = "text", text = input.where } end
  if #system > 0 then out["system"] = Json.array(system) end
  -- Requests cache-miss diagnostics against the last reply. Sending null still opts in so the API keeps this reply
  -- for the next request.
  local last = input.last_reply
  out["diagnostics"] = { previous_message_id = if last ~= nil and last ~= "" then last else Json.null end }
  return out
end

--- Token budget for a summary at xhigh or max effort, including thinking. The API requires at least this many tokens
--- at those effort levels (platform.claude.com, compaction-on-demand).
local LONG_SUMMARY <const> = 64000

--- Returns the request body to summarize the conversation in `input`. It reuses the reply body so the conversation
--- hits the cache, and adds the compaction instructions.
local function summary(input: Provider.Input): {string: Json.Value}
  local thinks_long = input.effort == "xhigh" or input.effort == "max"
  local out = body(if thinks_long then { ...input, max_tokens = LONG_SUMMARY } else input end)
  out["compaction"] = { type = "summarize", instructions = Compaction.ASK }
  return out
end

--- Returns the prompt context limits for `model`. Only the higher-price threshold is known here.
local function context(model: string): Provider.Context?
  return { price_step = Anthropic.SHORT_PROMPT[model] }
end

local function headers(signed: {string: string}, drops_thinking: boolean): {string: string}
  local h = Auth.headers(signed)
  h["anthropic-version"] = h["anthropic-version"] or VERSION
  local more = signed["anthropic-beta"]
  local betas = if drops_thinking then BETAS .. "," .. BINDING else BETAS end
  h["anthropic-beta"] = if more ~= nil then betas .. "," .. more else betas end
  -- Without this header, the API blocks web pages from reading the response.
  if Wasm.here then h["anthropic-dangerous-direct-browser-access"] = "true" end
  return h
end

Anthropic.provider = {
  name = "anthropic",
  base_url = ROOT,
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
